import AVFoundation
import Foundation
import whisper

final class CancellationState: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private let deadline: TimeInterval
    init(timeout: TimeInterval = 600) {
        deadline = ProcessInfo.processInfo.systemUptime + timeout
    }
    func cancel() { lock.withLock { cancelled = true } }
    var shouldAbort: Bool { lock.withLock { cancelled || ProcessInfo.processInfo.systemUptime >= deadline } }
    func check() throws {
        try lock.withLock {
            if cancelled { throw CancellationError() }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                throw NSError(domain: "OpenMac.Whisper", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "Whisper 识别超时"])
            }
        }
    }
}

/// 仅在原生 segment 回调中取快照；突发切句最多每 250ms 复制一次完整字幕。
final class SubtitleSegmentSnapshots {
    private let duration: Double
    private let onPartial: @Sendable (WhisperTranscript) -> Void
    private var lastCount = 0
    private var lastSnapshot = -TimeInterval.infinity

    init(duration: Double, onPartial: @escaping @Sendable (WhisperTranscript) -> Void) {
        self.duration = duration
        self.onPartial = onPartial
    }

    func accept(segmentCount: Int, now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                segments: () -> [TranscribedSegment]) {
        guard segmentCount > 0, segmentCount != lastCount, now - lastSnapshot >= 0.25 else { return }
        lastCount = segmentCount
        lastSnapshot = now
        var snapshot = segments()
        // 早期 token 可能尚无有效边界；最终归一化仍会照常报告时间戳错误。
        guard (try? WhisperEngine.normalizeSubtitleSegments(&snapshot, duration: duration)) != nil,
              !snapshot.isEmpty else { return }
        onPartial(WhisperTranscript(segments: snapshot))
    }
}

/// 进程内运行官方 whisper.cpp；actor 串行复用模型，避免重复加载和并发访问 C context。
public actor WhisperEngine {
    public static let shared = WhisperEngine()
    private var context: OpaquePointer?
    private var modelPath = ""

    deinit { if let context { whisper_free(context) } }

    public func releaseModel() {
        if let context { whisper_free(context); self.context = nil }
        modelPath = ""
    }

    /// 字幕增量是相对本音频的完整临时快照；回调运行于推理线程，耗时工作应另行调度。
    public nonisolated func transcribe(file: URL, model: URL, prompt: String, vadModel: URL? = nil,
                                      subtitleMode: Bool = false,
                                      onPartial: (@Sendable (WhisperTranscript) -> Void)? = nil) async throws -> WhisperTranscript {
        let cancellation = CancellationState()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await run(file: file, model: model, prompt: prompt, vadModel: vadModel,
                                 subtitleMode: subtitleMode, onPartial: onPartial, cancellation: cancellation)
        } onCancel: { cancellation.cancel() }
    }

    private func run(file: URL, model: URL, prompt: String, vadModel: URL?, subtitleMode: Bool,
                     onPartial: (@Sendable (WhisperTranscript) -> Void)?,
                     cancellation: CancellationState) throws -> WhisperTranscript {
        try cancellation.check()
        if context == nil || modelPath != model.path {
            if let context { whisper_free(context); self.context = nil }
            var options = whisper_context_default_params()
            options.use_gpu = true
            options.flash_attn = true
            context = model.path.withCString { whisper_init_from_file_with_params($0, options) }
            guard context != nil else { throw failure("无法加载本地 Whisper 模型") }
            modelPath = model.path
        }
        guard let context else { throw failure("Whisper 未初始化") }
        // 留出 whisper_token_prev；后续窗口使用滚动转写上下文，不把整份术语永久钉在窗口里。
        let promptLimit = Int(whisper_n_text_ctx(context)) / 2 - 1
        let tokenCount: (String) -> Int = { text in
            text.withCString { max(0, -Int(whisper_tokenize(context, $0, nil, 0))) }
        }
        let fittedPrompt = try WhisperPrompt.fit(prompt, limit: promptLimit, tokenCount: tokenCount)
        NSLog("[OpenMac.Whisper] 识别提示 token：%ld/%ld（原始 %ld）", tokenCount(fittedPrompt), promptLimit, tokenCount(prompt))
        let samples = try pcmSamples(file: file, cancellation: cancellation)
        guard !samples.isEmpty else { throw failure("音频没有有效采样") }
        var options = whisper_full_default_params(WHISPER_SAMPLING_BEAM_SEARCH)
        options.n_threads = Int32(min(8, max(1, ProcessInfo.processInfo.activeProcessorCount - 2)))
        options.beam_search.beam_size = 5
        options.translate = false
        options.no_context = true
        options.carry_initial_prompt = false
        options.print_progress = false
        options.print_realtime = false
        options.print_timestamps = false
        options.print_special = false
        if subtitleMode {
            options.token_timestamps = true
            // whisper.cpp 按 UTF-8 字符计长度；中文无空格，不能只在单词空格边界切分。
            options.max_len = 28
            options.split_on_word = false
        }
        options.vad = vadModel != nil
        options.vad_params.threshold = 0.4
        options.vad_params.min_speech_duration_ms = 150
        options.vad_params.min_silence_duration_ms = 700
        options.vad_params.speech_pad_ms = 250
        options.abort_callback_user_data = Unmanaged.passUnretained(cancellation).toOpaque()
        options.abort_callback = { pointer in
            guard let pointer else { return false }
            return Unmanaged<CancellationState>.fromOpaque(pointer).takeUnretainedValue().shouldAbort
        }
        let snapshots = subtitleMode ? onPartial.map {
            SubtitleSegmentSnapshots(duration: Double(samples.count) / 16000, onPartial: $0)
        } : nil
        if let snapshots {
            options.new_segment_callback_user_data = Unmanaged.passUnretained(snapshots).toOpaque()
            options.new_segment_callback = { context, _, newCount, pointer in
                guard newCount > 0, let context, let pointer else { return }
                let snapshots = Unmanaged<SubtitleSegmentSnapshots>.fromOpaque(pointer).takeUnretainedValue()
                snapshots.accept(segmentCount: Int(whisper_full_n_segments(context))) {
                    WhisperEngine.readSegments(context: context)
                }
            }
        }
        // C 只持有裸指针，确保状态直到 whisper_full 返回后仍然存活。
        defer { withExtendedLifetime(snapshots) {} }
        // C 参数中的字符串指针在整个推理期间保持有效，不使用临时 NSString 指针。
        let status = "zh".withCString { language in
            fittedPrompt.withCString { initialPrompt in
                options.language = language
                options.initial_prompt = initialPrompt
                return (vadModel?.path ?? "").withCString { vadPath in
                    options.vad_model_path = vadModel == nil ? nil : vadPath
                    return samples.withUnsafeBufferPointer { buffer in
                        whisper_full(context, options, buffer.baseAddress, Int32(buffer.count))
                    }
                }
            }
        }
        try cancellation.check()
        guard status == 0 else { throw failure("Whisper 识别失败（\(status)）") }
        var segments = Self.readSegments(context: context)
        guard subtitleMode || !segments.isEmpty else { throw failure("Whisper 未识别到有效文字") }
        if subtitleMode {
            try Self.normalizeSubtitleSegments(&segments, duration: Double(samples.count) / 16000)
        }
        return WhisperTranscript(segments: segments)
    }

    private static func readSegments(context: OpaquePointer) -> [TranscribedSegment] {
        let count = whisper_full_n_segments(context)
        let endToken = whisper_token_eot(context)
        var segments = [TranscribedSegment]()
        segments.reserveCapacity(Int(count))
        for index in 0..<count {
            guard let pointer = whisper_full_get_segment_text(context, index) else { continue }
            let text = String(cString: pointer)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            var logProbability = 0.0
            var tokenCount = 0
            for tokenIndex in 0..<whisper_full_n_tokens(context, index) {
                let token = whisper_full_get_token_data(context, index, tokenIndex)
                guard token.id < endToken, token.p.isFinite else { continue }
                logProbability += log(max(Double(token.p), 1e-9))
                tokenCount += 1
            }
            segments.append(TranscribedSegment(
                start: Double(whisper_full_get_segment_t0(context, index)) / 100,
                end: Double(whisper_full_get_segment_t1(context, index)) / 100,
                text: text,
                meanLogProbability: tokenCount == 0 ? -10 : logProbability / Double(tokenCount),
                noSpeechProbability: Double(whisper_full_get_segment_no_speech_prob(context, index))))
        }
        return segments
    }

    /// token 对齐可能给多个文字相同的边界；合并到相邻有效区间，不能靠丢字获得合法字幕。
    static func normalizeSubtitleSegments(_ segments: inout [TranscribedSegment], duration: Double) throws {
        var count = 0
        var leadingText = ""
        var leadingLogProbability = 0.0
        var leadingNoSpeechProbability = 0.0
        for index in segments.indices {
            let segment = segments[index]
            guard !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let clippedStart = max(0, min(duration, segment.start))
            let clippedEnd = max(0, min(duration, segment.end))
            guard segment.start.isFinite, segment.end.isFinite, clippedEnd > clippedStart else {
                if count == 0 {
                    leadingText += segment.text
                    leadingLogProbability = min(leadingLogProbability, segment.meanLogProbability)
                    leadingNoSpeechProbability = max(leadingNoSpeechProbability, segment.noSpeechProbability)
                } else {
                    let previous = segments[count - 1]
                    segments[count - 1] = TranscribedSegment(start: previous.start, end: previous.end,
                        text: previous.text + segment.text,
                        meanLogProbability: min(previous.meanLogProbability, segment.meanLogProbability),
                        noSpeechProbability: max(previous.noSpeechProbability, segment.noSpeechProbability))
                }
                continue
            }
            // 向外取整至毫秒，避免裁剪后的极短尾句在 SRT 中起止相同。
            var start = (clippedStart * 1000).rounded(.down) / 1000
            var end = (clippedEnd * 1000).rounded(.up) / 1000
            var text = leadingText + segment.text
            var logProbability = min(leadingLogProbability, segment.meanLogProbability)
            var noSpeechProbability = max(leadingNoSpeechProbability, segment.noSpeechProbability)
            leadingText = ""
            leadingLogProbability = 0
            leadingNoSpeechProbability = 0
            // VAD 映射或 token 对齐产生重叠/回退时，合并时间范围并保持解码文本顺序。
            while count > 0, start < segments[count - 1].end {
                count -= 1
                let previous = segments[count]
                start = min(start, previous.start)
                end = max(end, previous.end)
                text = previous.text + text
                logProbability = min(logProbability, previous.meanLogProbability)
                noSpeechProbability = max(noSpeechProbability, previous.noSpeechProbability)
            }
            segments[count] = TranscribedSegment(start: start, end: end, text: text,
                meanLogProbability: logProbability, noSpeechProbability: noSpeechProbability)
            count += 1
        }
        guard leadingText.isEmpty else {
            throw NSError(domain: "OpenMac.Whisper", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "Whisper 已识别文字，但未返回有效字幕时间戳，请重试"])
        }
        segments.removeSubrange(count...)
    }

    func pcmSamples(file url: URL, cancellation: CancellationState) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: file.processingFormat, to: format),
              let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
            throw failure("无法转换音频为 16kHz 单声道")
        }
        var samples = [Float]()
        var ended = false
        while !ended {
            try cancellation.check()
            output.frameLength = 0
            var readError: Error?
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { requested, state in
                do {
                    let remaining = file.length - file.framePosition
                    guard remaining > 0 else { state.pointee = .endOfStream; return nil }
                    let count = min(requested, input.frameCapacity, AVAudioFrameCount(min(remaining, Int64(UInt32.max))))
                    try file.read(into: input, frameCount: count)
                    state.pointee = input.frameLength == 0 ? .endOfStream : .haveData
                    return input.frameLength == 0 ? nil : input
                } catch {
                    readError = error
                    state.pointee = .endOfStream
                    return nil
                }
            }
            if let readError { throw readError }
            if let conversionError { throw conversionError }
            if let channel = output.floatChannelData?[0] {
                samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
            }
            guard samples.count <= 16000 * 1800 else { throw failure("音频超过 30 分钟") }
            switch status {
            case .endOfStream: ended = true
            case .error: throw failure("音频解码失败")
            case .inputRanDry, .haveData: break
            @unknown default: throw failure("未知音频转换状态")
            }
        }
        return samples
    }

    private func failure(_ message: String) -> NSError {
        NSError(domain: "OpenMac.Whisper", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

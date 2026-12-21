#if os(macOS)
import AVFoundation
import Darwin
import Foundation

/// 本地媒体只解码一次；缓存中的 CAF 和时间边界均以 16 kHz PCM 帧为准。
enum SubtitleMedia {
    static let version = "subtitle-media-v2-" + SpeechChunks.version
    private static let sampleRate = 16_000.0
    private static let bufferFrames: AVAudioFrameCount = 16_384

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// 同一媒体跨窗口/进程串行准备；进程退出会释放锁，下一次可安全清理遗留临时目录。
    final class CacheLease: Sendable {
        private let descriptor: Int32

        init(directory: URL) throws {
            descriptor = open(directory.appendingPathComponent(".prepare.lock").path,
                              O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw Failure(message: "无法锁定媒体准备缓存（\(errno)）") }
        }

        func acquireForMaintenance() throws {
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                throw Failure(message: "媒体正在使用中，请稍后重试")
            }
        }

        func acquire() async throws {
            while true {
                try Task.checkCancellation()
                if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return }
                guard errno == EWOULDBLOCK || errno == EINTR else {
                    throw Failure(message: "无法锁定媒体准备缓存（\(errno)）")
                }
                try await Task.sleep(for: .milliseconds(50))
            }
        }

        deinit {
            flock(descriptor, LOCK_UN)
            close(descriptor)
        }
    }

    /// 取消处理器可在解码线程之外立即停止 reader；锁只保护 reader 的交接。
    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var reader: AVAssetReader?
        private var cancelled = false

        func install(_ reader: AVAssetReader) {
            lock.lock()
            self.reader = reader
            let stop = cancelled
            lock.unlock()
            if stop { reader.cancelReading() }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let active = reader
            lock.unlock()
            active?.cancelReading()
        }

        func clear() {
            lock.lock()
            reader = nil
            lock.unlock()
        }
    }

    static func prepare(
        file: URL,
        root: URL = LiveConfiguration.directory.appendingPathComponent("local-subtitles"),
        onProgress: @escaping @Sendable (String) async -> Void = { _ in }
    ) async throws -> SpeechChunks.Plan {
        try await prepareForRecognition(file: file, root: root, onProgress: onProgress).0
    }

    /// 识别方必须持有租约直至最后一个分段写入，防止其他窗口清理正在读取的音频。
    static func prepareForRecognition(
        file: URL,
        root: URL = LiveConfiguration.directory.appendingPathComponent("local-subtitles"),
        onProgress: @escaping @Sendable (String) async -> Void = { _ in }
    ) async throws -> (SpeechChunks.Plan, CacheLease) {
        let cancellation = Cancellation()
        // 摘要、PCM 扫描和磁盘读写均不继承调用方的 MainActor。
        let worker = Task.detached(priority: .userInitiated) {
            do {
                return try await prepareInBackground(file: file, root: root,
                                                     cancellation: cancellation, onProgress: onProgress)
            } catch {
                try Task.checkCancellation()
                throw error
            }
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
            cancellation.cancel()
        }
    }

    private static func prepareInBackground(
        file: URL, root: URL, cancellation: Cancellation,
        onProgress: @Sendable (String) async -> Void
    ) async throws -> (SpeechChunks.Plan, CacheLease) {
        try Task.checkCancellation()
        await onProgress("正在计算媒体内容摘要…")
        let key = version + "-" + (try SpeechChunks.fileDigest(file))
        let directory = root.appendingPathComponent(key, isDirectory: true).standardizedFileURL
        try privateDirectory(root)
        try privateDirectory(directory)
        let lease = try CacheLease(directory: directory)
        try await lease.acquire()
        defer { withExtendedLifetime(lease) {} }
        // 所有准备任务均持有该媒体的锁；这里只删除从未发布的临时工作目录。
        for entry in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where entry.lastPathComponent.hasPrefix(".prepare-") {
            try Task.checkCancellation()
            try FileManager.default.removeItem(at: entry)
        }
        if let saved = try cachedPlan(key: key, directory: directory) {
            await onProgress("已复用音频准备缓存（\(saved.parts.count) 段）")
            try Task.checkCancellation()
            return (saved, lease)
        }

        let generation = UUID().uuidString
        let temporary = directory.appendingPathComponent(".prepare-" + generation, isDirectory: true)
        let completed = directory.appendingPathComponent("audio-" + generation, isDirectory: true)
        try privateDirectory(temporary)
        defer {
            // 只清理本次尚未发布的文件，绝不破坏已完成的缓存或其他任务。
            try? FileManager.default.removeItem(at: temporary)
        }

        let pcm = temporary.appendingPathComponent("source.caf")
        await onProgress("正在流式解码音轨（16 kHz 单声道）…")
        try Task.checkCancellation()
        let decoded = try await decode(file: file, destination: pcm, cancellation: cancellation,
                                       onProgress: onProgress)
        let duration = Double(decoded.frames) / sampleRate
        let cuts = SpeechChunks.boundaries(energy: decoded.energy, duration: duration)
        let parts = try await split(pcm: pcm, cuts: cuts, temporary: temporary, completed: completed,
                                    onProgress: onProgress)
        // 所有分段已关闭后删除整轨中间文件，缓存不保留重复 PCM。
        try FileManager.default.removeItem(at: pcm)
        try Task.checkCancellation()
        let proposed = SpeechChunks.Plan(key: key, directory: directory, parts: parts)
        let plan = try publish(proposed, temporary: temporary, completed: completed)
        await onProgress("音频准备完成（\(plan.parts.count) 段）")
        try Task.checkCancellation()
        return (plan, lease)
    }

    private static func padTimeline(
        to target: AVAudioFramePosition, writer: PCMWriter, silence: inout AVAudioPCMBuffer?
    ) throws {
        // 先在原始采样率下补齐时间轴，再连续重采样；不能把转换器的缓冲延迟当成媒体间隙。
        guard target >= writer.inputFrames - 1 else {
            throw Failure(message: "媒体音轨时间戳重叠，无法在不丢帧的情况下生成准确字幕")
        }
        guard target > writer.inputFrames else { return }
        if silence == nil {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: writer.inputFormat, frameCapacity: bufferFrames),
                  let samples = buffer.floatChannelData?[0] else {
                throw Failure(message: "无法创建音轨时间间隙缓冲区")
            }
            samples.initialize(repeating: 0, count: Int(bufferFrames))
            silence = buffer
        }
        guard let silence else { throw Failure(message: "音轨时间间隙缓冲区不可用") }
        while writer.inputFrames < target {
            try Task.checkCancellation()
            silence.frameLength = AVAudioFrameCount(min(Int64(bufferFrames), target - writer.inputFrames))
            try writer.append(silence)
        }
    }

    private static func publish(
        _ plan: SpeechChunks.Plan, temporary: URL, completed: URL
    ) throws -> SpeechChunks.Plan {
        let manifest = plan.directory.appendingPathComponent("plan.json")
        if let previous = readPlan(manifest, directory: plan.directory), previous.key == plan.key,
           let audio = previous.parts.first?.file.deletingLastPathComponent() {
            // 旧缓存只有一份根清单。切换代次之前先给旧字幕保留独立的原始时间轴。
            try JSONEncoder().encode(previous).write(to: audio.appendingPathComponent("timeline.json"), options: .atomic)
            let marker = audio.appendingPathComponent(".audio-cleared")
            if regularFile(marker), previous.parts.count == plan.parts.count,
               zip(previous.parts, plan.parts).allSatisfy({ old, new in
                   old.start == new.start && old.duration == new.duration && old.silent == new.silent
               }) {
                // 仅恢复主动清理且切点完全一致的音频。中途退出时保留标记，下次可重试。
                for (old, new) in zip(previous.parts, plan.parts) {
                    try Task.checkCancellation()
                    let source = temporary.appendingPathComponent(new.file.lastPathComponent)
                    guard rename(source.path, old.file.path) == 0 else {
                        throw Failure(message: "无法恢复分段音频（\(errno)）")
                    }
                }
                try FileManager.default.removeItem(at: marker)
                return previous
            }
        }
        try Task.checkCancellation()
        let data = try JSONEncoder().encode(plan)
        try data.write(to: temporary.appendingPathComponent("timeline.json"), options: .atomic)
        try FileManager.default.moveItem(at: temporary, to: completed)
        try data.write(to: manifest, options: .atomic)
        return plan
    }

    private static func privateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard realDirectory(url) else { throw Failure(message: "缓存路径不是有效目录") }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    static func realDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])).map {
            $0.isDirectory == true && $0.isSymbolicLink == false
        } ?? false
    }

    static func regularFile(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])).map {
            $0.isRegularFile == true && $0.isSymbolicLink == false
        } ?? false
    }

    // 清单中的 URL 来自磁盘，只允许本媒体下同一个真实代次中的标准分段文件。
    static func readPlan(_ url: URL, directory: URL) -> SpeechChunks.Plan? {
        guard regularFile(url), let data = try? Data(contentsOf: url),
              let plan = try? JSONDecoder().decode(SpeechChunks.Plan.self, from: data),
              plan.directory.isFileURL, plan.directory.standardizedFileURL.path == directory.standardizedFileURL.path,
              let audio = plan.parts.first?.file.deletingLastPathComponent(),
              audio.isFileURL, audio.lastPathComponent.hasPrefix("audio-"),
              audio.deletingLastPathComponent().path == plan.directory.path, realDirectory(audio),
              plan.directory.resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path
        else { return nil }
        for (index, part) in plan.parts.enumerated() {
            guard part.index == index, part.file.isFileURL, part.file.deletingLastPathComponent().path == audio.path,
                  ["part-\(index).caf", "\(index).caf"].contains(part.file.lastPathComponent),
                  part.start >= 0, part.duration > 0, part.start + part.duration < 1e12 else { return nil }
        }
        return plan
    }

    private static func cachedPlan(key: String, directory: URL) throws -> SpeechChunks.Plan? {
        do {
            guard let plan = readPlan(directory.appendingPathComponent("plan.json"), directory: directory),
                  plan.key == key else { return nil }
            var nextFrame: AVAudioFramePosition = 0
            for (index, part) in plan.parts.enumerated() {
                try Task.checkCancellation()
                guard part.index == index, part.start.isFinite, part.duration.isFinite,
                      part.start >= 0, part.duration > 0,
                      part.file.standardizedFileURL.path.hasPrefix(directory.path + "/"),
                      regularFile(part.file) else { return nil }
                let audio = try AVAudioFile(forReading: part.file, commonFormat: .pcmFormatFloat32,
                                            interleaved: false)
                guard audio.processingFormat.sampleRate == sampleRate,
                      audio.processingFormat.channelCount == 1, audio.length > 0,
                      abs(part.start * sampleRate - Double(nextFrame)) < 0.01,
                      abs(part.duration * sampleRate - Double(audio.length)) < 0.01,
                      let probe = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 1)
                else { return nil }
                // 同时验证头尾可解码，不能仅以文件存在判断截断的 CAF 已完成。
                try audio.read(into: probe, frameCount: 1)
                guard probe.frameLength == 1 else { return nil }
                audio.framePosition = audio.length - 1
                try audio.read(into: probe, frameCount: 1)
                guard probe.frameLength == 1 else { return nil }
                nextFrame += audio.length
            }
            return plan
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    private struct Decoded {
        var frames: AVAudioFramePosition = 0
        var energy = [Double]()
        var windowFrames = 0
        var windowSum = 0.0

        mutating func append(_ buffer: AVAudioPCMBuffer) throws {
            guard let samples = buffer.floatChannelData?[0] else {
                throw Failure(message: "无法读取解码后的 PCM 音频")
            }
            let window = Int(sampleRate * SpeechChunks.windowSeconds)
            for index in 0..<Int(buffer.frameLength) {
                let value = Double(samples[index])
                guard value.isFinite else { throw Failure(message: "媒体音轨包含损坏的音频采样") }
                windowSum += value * value
                windowFrames += 1
                if windowFrames == window {
                    energy.append(sqrt(windowSum / Double(window)))
                    windowFrames = 0
                    windowSum = 0
                }
            }
            frames += AVAudioFramePosition(buffer.frameLength)
        }

        mutating func finish() {
            if windowFrames > 0 { energy.append(sqrt(windowSum / Double(windowFrames))) }
        }
    }

    private final class PCMWriter {
        let inputFormat: AVAudioFormat
        private let audio: AVAudioFile
        private let converter: AVAudioConverter?
        private let output: AVAudioPCMBuffer?
        private(set) var inputFrames: AVAudioFramePosition = 0
        private(set) var decoded = Decoded()

        init(inputFormat: AVAudioFormat, destination: URL) throws {
            self.inputFormat = inputFormat
            guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                            channels: 1, interleaved: false) else {
                throw Failure(message: "无法创建 16 kHz 单声道音频格式")
            }
            audio = try AVAudioFile(forWriting: destination, settings: format.settings,
                                    commonFormat: .pcmFormatFloat32, interleaved: false)
            if inputFormat.sampleRate == sampleRate {
                converter = nil
                output = nil
            } else {
                guard let converter = AVAudioConverter(from: inputFormat, to: format),
                      let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: bufferFrames) else {
                    throw Failure(message: "无法创建媒体音轨重采样器")
                }
                self.converter = converter
                self.output = output
            }
        }

        func append(_ buffer: AVAudioPCMBuffer) throws {
            if converter != nil {
                try convert(buffer)
            } else {
                try decoded.append(buffer)
                try audio.write(from: buffer)
            }
            inputFrames += AVAudioFramePosition(buffer.frameLength)
        }

        private func convert(_ input: AVAudioPCMBuffer?) throws {
            guard let converter, let output else { return }
            var supplied = false
            while true {
                try Task.checkCancellation()
                var error: NSError?
                output.frameLength = 0
                let status = converter.convert(to: output, error: &error) { _, state in
                    guard let input else { state.pointee = .endOfStream; return nil }
                    guard !supplied else { state.pointee = .noDataNow; return nil }
                    supplied = true
                    state.pointee = .haveData
                    return input
                }
                if let error { throw error }
                if output.frameLength > 0 {
                    try decoded.append(output)
                    try audio.write(from: output)
                }
                switch status {
                case .inputRanDry, .endOfStream: return
                case .haveData:
                    guard output.frameLength > 0 else { throw Failure(message: "媒体音轨重采样没有取得进展") }
                case .error: throw Failure(message: "媒体音轨重采样失败")
                @unknown default: throw Failure(message: "媒体音轨重采样状态无效")
                }
            }
        }

        func finish() throws -> Decoded {
            try convert(nil)
            decoded.finish()
            return decoded
        }
    }

    private static func decode(
        file: URL, destination: URL, cancellation: Cancellation,
        onProgress: @Sendable (String) async -> Void
    ) async throws -> Decoded {
        let asset = AVURLAsset(url: file)
        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset.loadTracks(withMediaType: .audio)
        } catch {
            throw Failure(message: "无法读取媒体文件，文件可能损坏或格式不受支持：\(error.localizedDescription)")
        }
        try Task.checkCancellation()
        guard let track = tracks.first else { throw Failure(message: "所选媒体没有可提取的音轨") }
        let totalSeconds = (try? await asset.load(.duration))?.seconds
        let descriptions = try await track.load(.formatDescriptions)
        guard let description = descriptions.first,
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              stream.pointee.mSampleRate.isFinite, stream.pointee.mSampleRate > 0,
              stream.pointee.mSampleRate <= Double(Int32.max),
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: stream.pointee.mSampleRate,
                                        channels: 1, interleaved: false) else {
            throw Failure(message: "无法读取媒体音轨采样率")
        }
        let reader = try AVAssetReader(asset: asset)
        // reader 保留原采样率，只混成单声道；PTS 与帧数在同一时基内对齐后再流式转为 16 kHz。
        let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: format.settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure(message: "媒体音轨无法转换为 PCM 音频") }
        reader.add(output)
        cancellation.install(reader)
        defer {
            reader.cancelReading()
            cancellation.clear()
        }
        try Task.checkCancellation()
        guard reader.startReading() else {
            throw Failure(message: "无法解码媒体音轨：\(reader.error?.localizedDescription ?? "音轨不可读")")
        }
        let writer = try PCMWriter(inputFormat: format, destination: destination)
        var silence: AVAudioPCMBuffer?
        var lastProgress = ContinuousClock.now
        while true {
            try Task.checkCancellation()
            let consumed = try autoreleasepool { () throws -> Bool in
                guard let sample = output.copyNextSampleBuffer() else { return false }
                let count = CMSampleBufferGetNumSamples(sample)
                if count == 0,
                   (CMGetAttachment(sample, key: kCMSampleBufferAttachmentKey_EmptyMedia,
                                    attachmentModeOut: nil) as? NSNumber)?.boolValue == true {
                    return true // 空 edit 的时间范围由下一块的 PTS 补零。
                }
                guard count > 0, count <= Int(UInt32.max),
                      let description = CMSampleBufferGetFormatDescription(sample),
                      let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description),
                      stream.pointee.mFormatID == kAudioFormatLinearPCM,
                      stream.pointee.mSampleRate == format.sampleRate,
                      stream.pointee.mChannelsPerFrame == 1,
                      stream.pointee.mBitsPerChannel == 32,
                      stream.pointee.mFormatFlags & kAudioFormatFlagIsFloat != 0 else {
                    throw Failure(message: "媒体解码器返回了无效的 PCM 音频格式")
                }
                let position = CMTimeConvertScale(CMSampleBufferGetOutputPresentationTimeStamp(sample),
                                                  timescale: Int32(format.sampleRate), method: .roundHalfAwayFromZero)
                guard position.isNumeric else { throw Failure(message: "媒体音轨时间戳无效") }
                try padTimeline(to: position.value, writer: writer, silence: &silence)
                var list = AudioBufferList()
                var retained: CMBlockBuffer?
                let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                    sample, bufferListSizeNeededOut: nil, bufferListOut: &list,
                    bufferListSize: MemoryLayout<AudioBufferList>.size,
                    blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                    flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
                    blockBufferOut: &retained)
                guard status == noErr else { throw Failure(message: "无法读取媒体 PCM 数据（\(status)）") }
                try withExtendedLifetime(retained) {
                    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: &list,
                                                        deallocator: nil), buffer.frameCapacity >= count else {
                        throw Failure(message: "媒体 PCM 数据不完整")
                    }
                    buffer.frameLength = AVAudioFrameCount(count)
                    try writer.append(buffer)
                }
                return true
            }
            if !consumed { break }
            if lastProgress.duration(to: .now) >= .seconds(1) {
                let seconds = Double(writer.inputFrames) / format.sampleRate
                if let total = totalSeconds, total.isFinite, total > 0 {
                    let percent = Int(min(100, seconds / total * 100))
                    await onProgress("正在解码音轨：\(percent)%（\(Int(seconds))/\(Int(total)) 秒）…")
                } else {
                    await onProgress("正在解码音轨：已处理 \(Int(seconds)) 秒…")
                }
                lastProgress = .now
            }
        }
        try Task.checkCancellation()
        guard reader.status == .completed else {
            throw Failure(message: "媒体音轨解码中断，文件可能损坏：\(reader.error?.localizedDescription ?? "音频读取未完成")")
        }
        guard writer.inputFrames > 0 else { throw Failure(message: "媒体音轨为空或无法解码") }
        return try writer.finish()
    }

    private static func split(
        pcm: URL, cuts: [Double], temporary: URL, completed: URL,
        onProgress: @Sendable (String) async -> Void
    ) async throws -> [SpeechChunks.Part] {
        let source = try AVAudioFile(forReading: pcm, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: bufferFrames) else {
            throw Failure(message: "无法创建音频分段缓冲区")
        }
        var parts = [SpeechChunks.Part]()
        parts.reserveCapacity(cuts.count - 1)
        // 顺序读取完整 PCM；切点只取整一次，相邻段直接共享同一帧边界。
        var first: AVAudioFramePosition = 0
        for index in 0..<(cuts.count - 1) {
            try Task.checkCancellation()
            await onProgress("正在保存音频分段 \(index + 1)/\(cuts.count - 1)…")
            let last = index == cuts.count - 2 ? source.length
                : AVAudioFramePosition((cuts[index + 1] * sampleRate).rounded())
            guard last > first, last <= source.length else { throw Failure(message: "音频分段边界无效") }
            let name = "part-\(index).caf"
            var silent = true
            do {
                let destination = try AVAudioFile(forWriting: temporary.appendingPathComponent(name),
                                                  settings: source.processingFormat.settings,
                                                  commonFormat: .pcmFormatFloat32, interleaved: false)
                while source.framePosition < last {
                    try Task.checkCancellation()
                    try source.read(into: buffer,
                                    frameCount: AVAudioFrameCount(min(Int64(bufferFrames), last - source.framePosition)))
                    guard buffer.frameLength > 0, let samples = buffer.floatChannelData?[0] else {
                        throw Failure(message: "PCM 音频分段读取提前结束")
                    }
                    if silent {
                        for frame in 0..<Int(buffer.frameLength) where samples[frame] != 0 {
                            silent = false
                            break
                        }
                    }
                    try destination.write(from: buffer)
                }
            }
            parts.append(SpeechChunks.Part(index: index, file: completed.appendingPathComponent(name),
                                            start: Double(first) / sampleRate,
                                            duration: Double(last - first) / sampleRate, silent: silent))
            first = last
        }
        return parts
    }
}
#endif

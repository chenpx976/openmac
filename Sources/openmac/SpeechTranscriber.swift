#if os(macOS)
import Foundation
import AVFoundation
import Darwin
import Speech
#if canImport(WhisperRuntime)
import WhisperRuntime
#endif

/// 本地识别可能在停顿后另起一句，最终回调甚至是空串；按音频时间保留已定稿的句子。
struct SpeechTranscript {
    struct Phrase {
        let start: Double
        let end: Double
        let text: String
    }
    private var phrases = [Phrase]()
    private var draft = ""

    mutating func accept(_ text: String, start: Double? = nil, end: Double? = nil) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard let start, let end, end > start else {
            draft = text
            return
        }
        // 累积结果或同一句的修订覆盖相同时间段，不能把每次 partial 都拼接一遍。
        phrases.removeAll { $0.start < end && $0.end > start }
        phrases.append(Phrase(start: start, end: end, text: text))
        phrases.sort { $0.start < $1.start }
        draft = ""
    }

    func finish() throws -> String {
        var texts = phrases.map(\.text)
        if !draft.isEmpty && draft != texts.last {
            let accumulated = texts.joined()
            if !accumulated.isEmpty && draft.hasPrefix(accumulated) { texts = [draft] }
            else { texts.append(draft) }
        }
        guard !texts.isEmpty else { throw APIRequestError.internalError("语音识别返回空文本，请重试识别") }
        return texts.joined(separator: "\n")
    }
}

/// 一次识别对应一个对象，保证结果、错误与超时只恢复一次 continuation。
@MainActor
private final class SpeechOperation {
    private var continuation: CheckedContinuation<String, Error>?
    private var task: SFSpeechRecognitionTask?
    private var timeout: Task<Void, Never>?
    private var recognizer: SFSpeechRecognizer?
    private var transcript = SpeechTranscript()

    func run(file: URL) async throws -> String {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            throw APIRequestError.badRequest("请先在消息转发设置中授权语音识别")
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")),
              recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
            throw APIRequestError.internalError("当前 Mac 不支持中文本地语音识别，请检查系统语言与语音模型")
        }
        self.recognizer = recognizer
        let request = SFSpeechURLRecognitionRequest(url: file)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                task = recognizer.recognitionTask(with: request) { result, error in
                    Task { @MainActor in
                        guard self.continuation != nil else { return }
                        if let result {
                            let segments = result.bestTranscription.segments.filter { $0.duration > 0 }
                            self.transcript.accept(result.bestTranscription.formattedString,
                                start: segments.first?.timestamp,
                                end: segments.last.map { $0.timestamp + $0.duration })
                        }
                        if let result, result.isFinal {
                            do { self.finish(.success(try self.transcript.finish())) }
                            catch { self.finish(.failure(error)) }
                        } else if let error {
                            self.finish(.failure(error))
                        }
                    }
                }
                timeout = Task { @MainActor in
                    do { try await Task.sleep(nanoseconds: 120_000_000_000) } catch { return }
                    self.finish(.failure(APIRequestError.internalError("语音识别超时")))
                }
            }
        } onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
    }

    private func finish(_ result: Result<String, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timeout?.cancel()
        task?.cancel()
        task = nil
        recognizer = nil
        continuation.resume(with: result)
    }
}

/// 只整理空白与段落，不替换术语、数字或推测原话。
enum SpeechTextLayout {
    static func paragraphs(_ text: String) -> String {
        let cleaned = text
            .replacingOccurrences(of: "[ \\t]+([，。！？；：、])", with: "$1", options: .regularExpression)
            .replacingOccurrences(of: "([，。！？；：、])[ \\t]+", with: "$1", options: .regularExpression)
        var paragraphs = [String]()
        var paragraph = ""
        func flush() {
            let value = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty {
                if value.count < 24, let previous = paragraphs.last,
                   let last = previous.last, "，,、".contains(last), previous.count + value.count <= 180 {
                    paragraphs[paragraphs.count - 1] += value
                } else { paragraphs.append(value) }
            }
            paragraph = ""
        }
        let characters = Array(cleaned)
        for (index, character) in characters.enumerated() {
            if character == "\n" { flush(); continue }
            paragraph.append(character)
            if ("。！？；!?".contains(character) && paragraph.count >= 45)
                || ("，、, ".contains(character) && paragraph.count >= 100) { flush() }
            // 无标点时兜底分段；不在英文词、金额或小数内部插入换行。
            if paragraph.count >= 150, index + 1 < characters.count,
               isHan(character), isHan(characters[index + 1]) { flush() }
        }
        flush()
        return paragraphs.joined(separator: "\n\n")
    }

    private static func isHan(_ character: Character) -> Bool {
        guard !"零〇一二三四五六七八九十百千万亿点".contains(character),
              let scalar = character.unicodeScalars.first else { return false }
        return (0x3400...0x9FFF).contains(scalar.value)
    }
}

enum SpeechTranscriber {
    static let whisperModel = LiveConfiguration.directory.appendingPathComponent("models/ggml-large-v3-turbo-q5_0.bin")
    static let vadModel = LiveConfiguration.directory.appendingPathComponent("models/ggml-silero-v6.2.0.bin")
    static let qwenDirectory = LiveConfiguration.directory.appendingPathComponent("models/Qwen3-ASR-1.7B-4bit")
    static var qwenExecutable: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/openmac-qwen-worker") }
    static var usesQwen: Bool {
        #if arch(arm64)
        guard #available(macOS 14.0, *) else { return false }
        return FileManager.default.isExecutableFile(atPath: qwenExecutable.path)
            && FileManager.default.fileExists(atPath: qwenDirectory.appendingPathComponent("model.safetensors").path)
            && FileManager.default.fileExists(atPath: qwenDirectory.appendingPathComponent("config.json").path)
        #else
        return false
        #endif
    }
    static var usesWhisper: Bool {
        #if canImport(WhisperRuntime)
        return FileManager.default.fileExists(atPath: whisperModel.path)
        #else
        return false
        #endif
    }
    private static let qwenName = "Qwen3-ASR 1.7B · MLX"

    static func engineName(magpie: Bool) -> String {
        var engines = [String]()
        if magpie { engines.append("Magpie") }
        if usesQwen { engines.append(qwenName) }
        engines.append("Apple")
        return engines.joined(separator: " → ")
    }

    static func profile(magpie: Bool) -> String {
        // 保留关闭 Magpie 时已有的 Qwen 缓存。瞬时网络失败不改变策略键。
        let local = usesQwen ? qwenName : "Apple Speech"
        return magpie ? MagpieSpeech.model + ":" + local : local
    }

    static func shutdown() async {
        await SpeechWorker.shared.shutdown()
        await SpeechWorker.qwen.shutdown()
        #if canImport(WhisperRuntime)
        await WhisperEngine.shared.releaseModel()
        #endif
    }

    static func authorize() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
        }
    }

    /// macOS 26 的长音频模型直接分析整段文件，保留上下文并输出标点。
    @available(macOS 26.0, *)
    private static func transcribeModern(file: URL, duration: Double) async throws -> String {
        guard let locale = await Speech.SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "zh-CN")) else {
            throw APIRequestError.internalError("新语音引擎不支持中文")
        }
        let module = Speech.SpeechTranscriber(locale: locale, preset: .transcription)
        if let installation = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await installation.downloadAndInstall()
        }
        let analyzer = SpeechAnalyzer(modules: [module])
        let results = Task { () throws -> String in
            var pieces = [String]()
            for try await result in module.results {
                try Task.checkCancellation()
                pieces.append(String(result.text.characters))
            }
            // 模型的结果边界不一定是句子边界，不能人为在每个结果之间插入换行。
            let text = pieces.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw APIRequestError.internalError("语音识别返回空文本，请重试识别") }
            return text
        }
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    try await analyzer.start(inputAudioFile: AVAudioFile(forReading: file), finishAfterFile: true)
                    return try await results.value
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(max(120, min(duration * 2, 600))) * 1_000_000_000)
                    throw APIRequestError.internalError("语音识别超时")
                }
                do {
                    let text = try await group.next()!
                    group.cancelAll()
                    return text
                } catch {
                    group.cancelAll()
                    results.cancel()
                    await analyzer.cancelAndFinishNow()
                    throw error
                }
            }
        } onCancel: {
            results.cancel()
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    static func transcribe(file: URL, prompt: String = "", magpie: Bool = false,
                           onProgress: @Sendable (String) async -> Void = { _ in }) async throws -> String {
        try await SpeechWorker.shared.transcribe(file: file, prompt: prompt, magpie: magpie, onProgress: onProgress)
    }

    static func transcribeLive(file: URL, prompt: String = "", magpie: Bool) async throws -> String {
        let asset = AVURLAsset(url: file)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0, duration <= 1800 else {
            throw APIRequestError.badRequest("语音时长必须在 0 至 1800 秒之间")
        }
        #if canImport(WhisperRuntime)
        await WhisperEngine.shared.releaseModel()
        #endif
        return try await LiveSpeechRoute.run(
            magpie: magpie ? { try await MagpieSpeech.transcribe(file: file) } : nil,
            qwen: usesQwen ? { try await SpeechWorker.qwen.recognizeOnly(file: file, prompt: prompt) } : nil,
            apple: { try await transcribeApple(file: file, duration: duration) })
    }

    static func exportAudio(_ asset: AVURLAsset, to destination: URL, range: CMTimeRange? = nil) async throws {
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw APIRequestError.internalError("无法解码语音")
        }
        export.metadata = []
        if let range { export.timeRange = range }
        if #available(macOS 15.0, *) {
            try await export.export(to: destination, as: .m4a)
        } else {
            export.outputURL = destination
            export.outputFileType = .m4a
            await withCheckedContinuation { continuation in
                export.exportAsynchronously { continuation.resume() }
            }
            guard export.status == .completed else {
                throw export.error ?? APIRequestError.internalError("语音分段失败")
            }
        }
        try Task.checkCancellation()
    }

    /// 旧系统分成最多 50 秒的小段；新系统使用完整音频上下文。
    private static func transcribeApple(file: URL, duration: Double) async throws -> String {
        if #available(macOS 26.0, *), Speech.SpeechTranscriber.isAvailable {
            return try await transcribeModern(file: file, duration: duration)
        }
        let asset = AVURLAsset(url: file)
        var texts = [String]()
        for start in stride(from: 0.0, to: duration, by: 50.0) {
            try Task.checkCancellation()
            let chunk = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
            defer { try? FileManager.default.removeItem(at: chunk) }
            let range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                    duration: CMTime(seconds: min(50, duration - start), preferredTimescale: 600))
            try await exportAudio(asset, to: chunk, range: range)
            let text = try await SpeechOperation().run(file: chunk)
            texts.append(text)
        }
        return texts.joined(separator: "\n")
    }
}

/// 时间戳来自识别引擎，始终相对于本次送入的音频文件。
struct SpeechSubtitleCue: Codable, Sendable {
    let start: Double
    let end: Double
    let text: String
}

#if canImport(WhisperRuntime)
/// 推理回调只交接最新快照；JSON 编码和原子写盘在独立串行队列完成。
private final class SubtitleProgressWriter: @unchecked Sendable {
    private let url: URL
    private let requestID: String
    private let queue = DispatchQueue(label: "OpenMac.subtitle-progress")
    private let lock = NSLock()
    private var pending: WhisperTranscript?
    private var scheduled = false
    private var revision: UInt64 = 0

    init?(request: SpeechWorker.Input) {
        guard let url = request.progress, let requestID = request.requestID else { return nil }
        self.url = url
        self.requestID = requestID
    }

    func submit(_ transcript: WhisperTranscript) {
        let schedule = lock.withLock {
            pending = transcript
            guard !scheduled else { return false }
            scheduled = true
            return true
        }
        if schedule { queue.async { self.flush() } }
    }

    private func flush() {
        while let transcript = lock.withLock({ () -> WhisperTranscript? in
            guard let transcript = pending else { scheduled = false; return nil }
            pending = nil
            return transcript
        }) {
            revision &+= 1
            let cues = transcript.segments.map {
                SpeechSubtitleCue(start: $0.start, end: $0.end, text: $0.text)
            }
            let partial = SpeechWorker.Partial(requestID: requestID, revision: revision, cues: cues)
            // 临时预览写入失败不能替代最终识别结果或吞掉最终错误。
            try? JSONEncoder().encode(partial).write(to: url, options: .atomic)
        }
    }

    // handle 返回前排空写入，保证最终响应发布后没有旧请求继续写进度。
    func finish() { queue.sync {} }
}
#endif

/// 子进程串行识别并复用模型，空闲超时或出现内存压力时在队列清空后回收。
/// 私有目录中的原子文件用于请求/响应，不让正文经过命令行或阻塞日志管道。
actor SpeechWorker {
    static let shared = SpeechWorker()
    static let qwen = SpeechWorker(executable: SpeechTranscriber.qwenExecutable, timeout: 300)
    struct Input: Codable {
        enum Operation: String, Codable { case prepare, recognize, subtitles }
        let file: URL
        let prompt: String
        var operation: Operation = .recognize
        var startOffset: Double = 0
        var magpie: Bool? = nil
        var progress: URL? = nil
        var requestID: String? = nil
    }
    struct Output: Codable {
        var text: String? = nil
        var error: String? = nil
        var plan: SpeechChunks.Plan? = nil
        var cues: [SpeechSubtitleCue]? = nil
    }
    struct Partial: Codable {
        let requestID: String
        let revision: UInt64
        let cues: [SpeechSubtitleCue]
    }
    private struct Session {
        let process: Process
        let directory: URL
        var input: URL { directory.appendingPathComponent("input.json") }
        var output: URL { directory.appendingPathComponent("output.json") }
    }
    private let executable: URL?
    private let timeout: TimeInterval
    private let idleTimeout: Duration
    private let beforeIdleTermination: (@Sendable () async -> Void)?
    private var idleTask: Task<Void, Never>?
    private var pressureSource: DispatchSourceMemoryPressure?
    private var pressurePending = false
    private var requests = 0
    private var session: Session?
    private var busy = false
    private var generation: UInt64 = 0
    private var shutdowns = 0

    init(executable: URL? = Bundle.main.executableURL, timeout: TimeInterval = 600,
         idleTimeout: Duration = .seconds(60),
         beforeIdleTermination: (@Sendable () async -> Void)? = nil) {
        self.executable = executable
        self.timeout = timeout
        self.idleTimeout = idleTimeout
        self.beforeIdleTermination = beforeIdleTermination
    }

    var waitingRequestCount: Int { requests - (busy ? 1 : 0) }

    func transcribe(file: URL, prompt: String, magpie: Bool = false,
                    onProgress: @Sendable (String) async -> Void = { _ in }) async throws -> String {
        beginRequest()
        defer { endRequest() }
        let generation = try await acquire()
        defer { busy = false }
        await onProgress("分析音频与规划分段")
        let prepared = try await request(Input(file: file, prompt: prompt, operation: .prepare), generation: generation)
        guard let plan = prepared.plan, !plan.parts.isEmpty, plan.parts.count <= 12 else {
            throw APIRequestError.internalError("识别工作进程未返回有效的音频分段")
        }
        var texts = [String]()
        for part in plan.parts {
            try checkGeneration(generation)
            let label = "第 \(part.index + 1)/\(plan.parts.count) 段（\(Int(part.start))–\(Int(part.start + part.duration)) 秒）"
            let cache = SpeechChunks.resultURL(plan: plan, part: part, prompt: prompt, magpie: magpie)
            do {
                if part.silent {
                    await onProgress("已跳过全零静音：" + label)
                    continue
                }
                if let data = try? Data(contentsOf: cache), let saved = try? JSONDecoder().decode(Output.self, from: data),
                   saved.error == nil, let text = saved.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    texts.append(text)
                    await onProgress("已复用识别结果：" + label)
                    continue
                }
                await onProgress("正在识别：" + label)
                let result = try await request(Input(file: part.file, prompt: prompt, startOffset: part.start, magpie: magpie), generation: generation)
                try checkGeneration(generation)
                guard let text = result.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw APIRequestError.internalError("语音识别返回空文本")
                }
                try JSONEncoder().encode(result).write(to: cache, options: .atomic)
                texts.append(text)
                await onProgress("已完成：" + label)
            } catch is CancellationError { throw CancellationError() }
            catch {
                throw SpeechChunks.Failure(unit: plan.key + ":" + cache.lastPathComponent,
                                           detail: label + "识别失败：" + error.localizedDescription)
            }
        }
        try checkGeneration(generation)
        let text = texts.joined(separator: "\n\n")
        guard !text.isEmpty else { throw APIRequestError.internalError("语音识别返回空文本") }
        return text
    }

    /// 原生 Qwen 辅助进程只负责单段识别；规划与缓存仍由外层统一处理。
    func recognizeOnly(file: URL, prompt: String) async throws -> String {
        beginRequest()
        defer { endRequest() }
        let generation = try await acquire()
        defer { busy = false }
        let result = try await request(Input(file: file, prompt: prompt), generation: generation)
        try checkGeneration(generation)
        guard let text = result.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw APIRequestError.internalError("语音识别返回空文本")
        }
        return text
    }

    /// 与普通识别共享常驻进程及串行锁；字幕保留真实时间戳，静音允许返回空列表。
    func recognizeSubtitles(file: URL, prompt: String,
                            onPartial: @escaping @Sendable ([SpeechSubtitleCue]) async -> Void = { _ in }) async throws -> [SpeechSubtitleCue] {
        beginRequest()
        defer { endRequest() }
        let generation = try await acquire()
        defer { busy = false }
        let result = try await request(Input(file: file, prompt: prompt, operation: .subtitles),
                                       generation: generation, onPartial: onPartial)
        try checkGeneration(generation)
        guard let cues = result.cues else {
            throw APIRequestError.internalError("字幕识别工作进程未返回时间戳")
        }
        return cues
    }

    private func checkGeneration(_ expected: UInt64) throws {
        try Task.checkCancellation()
        guard generation == expected else { throw CancellationError() }
    }

    // 从入队到退出（含等待中取消）都计入占用，避免两次 acquire 之间的空隙误触回收。
    private func beginRequest() {
        requests += 1
        idleTask?.cancel()
        idleTask = nil
    }

    private func endRequest() {
        requests -= 1
        guard requests == 0, session != nil else { return }
        let delay = pressurePending ? Duration.zero : idleTimeout
        idleTask = Task {
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            await retireIfIdle()
        }
    }

    func handleMemoryPressure(for directory: URL? = nil) async {
        // 忽略已回收进程的延迟事件，避免误杀刚启动的进程。
        guard let session, directory == nil || session.directory == directory else { return }
        pressurePending = true
        await retireIfIdle()
    }

    private func retireIfIdle() async {
        guard requests == 0, let current = session else { return }
        // 仅阻止新进程在旧进程退出前启动，不改变 generation，也不取消新请求。
        shutdowns += 1
        defer { shutdowns -= 1 }
        await discard(current, beforeTermination: beforeIdleTermination)
    }

    private func acquire() async throws -> UInt64 {
        let expected = generation
        // 关闭前排队的请求一并失效；关闭后提交的请求等待旧任务与进程完全回收。
        while busy || shutdowns > 0 {
            try await Task.sleep(nanoseconds: 50_000_000)
            try checkGeneration(expected)
        }
        try checkGeneration(expected)
        busy = true
        return expected
    }

    /// 每次规划或单段识别都拥有独立硬期限，不能用整条音频的累计耗时误杀正常长任务。
    private func request(_ input: Input, generation: UInt64,
                         onPartial: (@Sendable ([SpeechSubtitleCue]) async -> Void)? = nil) async throws -> Output {
        try checkGeneration(generation)
        if let previous = session, !previous.process.isRunning {
            await discard(previous)
            try checkGeneration(generation)
        }
        let current = try session ?? launch()
        session = current
        var input = input
        if input.operation == .subtitles, onPartial != nil {
            let requestID = UUID().uuidString
            input.requestID = requestID
            input.progress = current.directory.appendingPathComponent(requestID + ".partial.json")
        }
        defer {
            if let progress = input.progress { try? FileManager.default.removeItem(at: progress) }
        }
        var lastPartial: Data?
        var lastRevision: UInt64 = 0
        let started = ProcessInfo.processInfo.systemUptime
        let result: Output
        do {
            try JSONEncoder().encode(input).write(to: current.input, options: .atomic)
            while !FileManager.default.fileExists(atPath: current.output.path) {
                try checkGeneration(generation)
                guard current.process.isRunning else {
                    throw APIRequestError.internalError("识别工作进程异常退出（\(current.process.terminationStatus)）")
                }
                if ProcessInfo.processInfo.systemUptime - started >= timeout {
                    throw APIRequestError.internalError("语音识别超时（工作进程已终止）")
                }
                if let progress = input.progress, let requestID = input.requestID, let onPartial,
                   let data = try? Data(contentsOf: progress), data != lastPartial {
                    lastPartial = data
                    if let partial = try? JSONDecoder().decode(Partial.self, from: data),
                       partial.requestID == requestID, partial.revision > lastRevision {
                        lastRevision = partial.revision
                        await onPartial(partial.cues)
                        // UI 回调会让出 actor；关闭、取消以及后续请求不能借此复活旧任务。
                        try checkGeneration(generation)
                        if ProcessInfo.processInfo.systemUptime - started >= timeout {
                            throw APIRequestError.internalError("语音识别超时（工作进程已终止）")
                        }
                    }
                }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            try checkGeneration(generation)
            result = try JSONDecoder().decode(Output.self, from: Data(contentsOf: current.output))
            try FileManager.default.removeItem(at: current.output)
        } catch {
            await discard(current)
            throw error
        }
        // 正常返回的识别错误（例如纯静音）进入队列重试，但无需丢弃健康的模型进程。
        if let error = result.error { throw APIRequestError.internalError(error) }
        return result
    }

    private func launch() throws -> Session {
        guard let executable else { throw APIRequestError.internalError("无法定位识别工作进程") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--speech-worker", directory.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() }
        catch { try? FileManager.default.removeItem(at: directory); throw error }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global())
        source.setEventHandler { [weak self] in
            Task { await self?.handleMemoryPressure(for: directory) }
        }
        pressureSource = source
        source.activate()
        return Session(process: process, directory: directory)
    }

    private func discard(_ current: Session, beforeTermination: (@Sendable () async -> Void)? = nil) async {
        if session?.directory == current.directory {
            session = nil
            idleTask?.cancel()
            idleTask = nil
            pressureSource?.cancel()
            pressureSource = nil
            pressurePending = false
        }
        // 允许检查在旧会话已摘除、进程尚未退出的窗口内提交新请求。
        if let beforeTermination { await beforeTermination() }
        // SIGKILL 不依赖 C/GPU 线程响应取消。等待系统回收后才清理请求文件。
        if current.process.isRunning { kill(current.process.processIdentifier, SIGKILL) }
        while current.process.isRunning {
            await Task.detached { try? await Task.sleep(nanoseconds: 20_000_000) }.value
        }
        try? FileManager.default.removeItem(at: current.directory)
    }

    func shutdown() async {
        generation &+= 1
        shutdowns += 1
        defer { shutdowns -= 1 }
        if let current = session { await discard(current) }
    }

    static func handle(_ request: Input) async throws -> Output {
        switch request.operation {
        case .prepare:
            return Output(plan: try SpeechChunks.prepare(file: request.file))
        case .recognize:
            return Output(text: try await SpeechTranscriber.transcribeLive(file: request.file,
                prompt: request.prompt, magpie: request.magpie == true))
        case .subtitles:
            #if canImport(WhisperRuntime)
            guard SpeechTranscriber.usesWhisper,
                  FileManager.default.fileExists(atPath: SpeechTranscriber.vadModel.path) else {
                throw APIRequestError.internalError("字幕需要 Whisper Turbo 和语音检测模型，请运行 scripts/install-whisper-model.sh")
            }
            let duration = try await AVURLAsset(url: request.file).load(.duration).seconds
            guard duration.isFinite, duration > 0, duration <= 1800 else {
                throw APIRequestError.badRequest("字幕分段时长必须在 0 至 1800 秒之间")
            }
            let prompt = request.prompt.isEmpty ? "简体中文，带标点的语音记录。" : request.prompt
            await SpeechWorker.qwen.shutdown()
            let writer = SubtitleProgressWriter(request: request)
            defer { writer?.finish() }
            let onPartial: (@Sendable (WhisperTranscript) -> Void)? = writer.map { writer in
                { transcript in writer.submit(transcript) }
            }
            let transcript = try await WhisperEngine.shared.transcribe(file: request.file,
                model: SpeechTranscriber.whisperModel, prompt: prompt,
                vadModel: SpeechTranscriber.vadModel, subtitleMode: true, onPartial: onPartial)
            let cues = transcript.segments.map { segment in
                SpeechSubtitleCue(start: segment.start, end: segment.end, text: segment.text)
            }
            return Output(cues: cues)
            #else
            throw APIRequestError.internalError("当前应用未包含 Whisper 字幕引擎，请运行 scripts/install-whisper-model.sh 并安装支持 Whisper 的构建")
            #endif
        }
    }

    static func execute(directory: URL,
                        handle: (Input) async throws -> Output = SpeechWorker.handle) async {
        let parent = getppid()
        let watchdog = DispatchSource.makeTimerSource(queue: .global())
        watchdog.schedule(deadline: .now() + 1, repeating: 1)
        watchdog.setEventHandler { if getppid() != parent || parent == 1 { _exit(1) } }
        watchdog.resume()
        defer { watchdog.cancel() }
        let input = directory.appendingPathComponent("input.json")
        let output = directory.appendingPathComponent("output.json")
        while FileManager.default.fileExists(atPath: directory.path) {
            guard FileManager.default.fileExists(atPath: input.path) else {
                do { try await Task.sleep(nanoseconds: 50_000_000) } catch { break }
                continue
            }
            let result: Output
            do {
                let request = try JSONDecoder().decode(Input.self, from: Data(contentsOf: input))
                result = try await handle(request)
            } catch {
                result = Output(text: nil, error: error.localizedDescription)
            }
            do {
                // 必须先移除请求再发布响应，否则下一条请求可能被上一条的清理覆盖。
                try FileManager.default.removeItem(at: input)
                try JSONEncoder().encode(result).write(to: output, options: .atomic)
            } catch { _exit(1) }
        }
        await SpeechTranscriber.shutdown()
    }
}
#endif

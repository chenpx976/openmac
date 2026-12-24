#if os(macOS)
import Foundation
import CryptoKit
import NaturalLanguage

struct LiveConfiguration: Codable {
    var barkURL = ""
    var speechPrompt: String? = nil
    var magpieEnabled: Bool? = nil

    static let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("OpenMacLive", isDirectory: true)
    static let file = directory.appendingPathComponent("config.json")

    static func load() throws -> Self {
        if FileManager.default.fileExists(atPath: file.path) {
            return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        }
        let config = Self()
        try config.save()
        return config
    }

    func save() throws {
        guard (speechPrompt?.count ?? 0) <= 1000 else {
            throw APIRequestError.badRequest("识别术语请控制在 1000 字以内")
        }
        if !barkURL.isEmpty {
            guard let url = URL(string: barkURL), ["https", "http"].contains(url.scheme), url.host != nil else {
                throw APIRequestError.badRequest("Bark 地址应为包含设备 Key 的完整 HTTP(S) 地址")
            }
        }
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(self).write(to: Self.file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.file.path)
    }
}

/// 保留不同消息类型的原始附加信息，包括平台返回的字符串和对象。
enum LiveJSON: Codable {
    case string(String), number(Double), bool(Bool), object([String: LiveJSON]), array([LiveJSON]), null
    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let v = try? value.decode(String.self) { self = .string(v) }
        else if let v = try? value.decode(Bool.self) { self = .bool(v) }
        else if let v = try? value.decode(Double.self) { self = .number(v) }
        else if let v = try? value.decode([String: LiveJSON].self) { self = .object(v) }
        else { self = .array(try value.decode([LiveJSON].self)) }
    }
    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .string(let v): try value.encode(v)
        case .number(let v): try value.encode(v)
        case .bool(let v): try value.encode(v)
        case .object(let v): try value.encode(v)
        case .array(let v): try value.encode(v)
        case .null: try value.encodeNil()
        }
    }
    subscript(key: String) -> LiveJSON? {
        if case .object(let values) = self { return values[key] }
        return nil
    }
    var string: String? { if case .string(let value) = self { return value }; return nil }
}

struct LiveMessage: Codable {
    let comment_id: String
    let content_type: Int
    let user_type: Int
    let org_msg_content: String
    let more_info: LiveJSON?
    let created_timestamp: Double
    let wx_nickname: String?
    let comment_name: String?
}

enum SpeechVocabulary {
    /// 只取原始文字里的短词组，不从转写/OCR 反推名称，也不把仓位数字喂给模型。
    static func prompt(manual: String, messages: [LiveMessage]) -> String {
        let pattern = try! NSRegularExpression(pattern: #"(?<![\p{Han}A-Za-z])[\p{Han}A-Za-z]{2,8}(?![\p{Han}A-Za-z])"#)
        let sources = messages.filter { $0.content_type == 0 && $0.user_type == 1 }
            .sorted {
                if $0.created_timestamp != $1.created_timestamp { return $0.created_timestamp > $1.created_timestamp }
                return $0.comment_id < $1.comment_id
            }.prefix(20)
        var words = [String]()
        var seen = Set<String>()
        for message in sources {
            let text = String(message.org_msg_content.prefix(500))
                .replacingOccurrences(of: "<[^>]*>", with: " ", options: .regularExpression)
            let tagger = NLTagger(tagSchemes: [.lexicalClass])
            tagger.string = text
            tagger.setLanguage(.simplifiedChinese, range: text.startIndex..<text.endIndex)
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let range = Range(match.range, in: text) {
                    let word = String(text[range])
                    if !manual.contains(word), isVocabulary(word, range: range, tagger: tagger), seen.insert(word).inserted { words.append(word) }
                }
            }
        }
        let terms = words.prefix(24).sorted().joined(separator: "、")
        guard !terms.isEmpty else { return manual }
        // 自动补充只保留名词/未登录短名称，不能把普通口语句子当作识别提示。
        return manual + "\n原始文字中的词语：\(terms)。"
    }

    private static func isVocabulary(_ word: String, range: Range<String.Index>, tagger: NLTagger) -> Bool {
        guard !["左右", "一下", "这样", "这个", "那个", "什么", "大家"].contains(word) else { return false }
        var tags = [NLTag]()
        // 在完整原句内判定词性；脱离上下文的“修正”等动词容易被误判为名词。
        tagger.enumerateTags(in: range, unit: .word, scheme: .lexicalClass,
                             options: [.omitWhitespace, .omitPunctuation, .joinNames]) { tag, _ in
            tags.append(tag ?? .other)
            return true
        }
        guard !tags.isEmpty, tags.allSatisfy({ $0 == .noun || $0 == .otherWord }) else { return false }
        // 中文未登录名称可能逐字标注为 OtherWord，允许短名称，避免把整句未知文本塞进去。
        return tags.contains(.noun) || word.count <= 4
    }
}

struct LiveMediaReference: Codable {
    let url: String
    let field: String
}

struct LiveBatch: Codable {
    let appId: String
    let aliveId: String
    let roomId: String
    let title: String
    let messages: [LiveMessage]
    var media: [LiveMediaReference]? = nil
    var notify: Bool? = nil
    var roomKey: String { "\(appId):\(aliveId):\(roomId)" }
    func validate() throws {
        guard [appId, aliveId, roomId, title].allSatisfy({ !$0.isEmpty && $0.count <= 1000 }),
              messages.count <= 10000,
              messages.allSatisfy({ !$0.comment_id.isEmpty && $0.comment_id.count < 256 && $0.user_type == 1
                  && $0.created_timestamp.isFinite }) else {
            throw APIRequestError.badRequest("消息批次参数无效，请检查发送端的数据格式")
        }
    }
}

struct LiveJob: Codable {
    let key: String
    let room: String
    let title: String
    let message: LiveMessage
    var result: String?
    var recognitionVersion: Int? = nil
    var speechProfile: String? = nil
    var attempts = 0
    var failureCounts: [String: Int]? = nil
    var retryAt = Date.distantPast
    var error: String?
    var notified = false
    var notify: Bool? = nil
    var mediaFiles: [String: String]? = nil
}

struct LiveNotification: Codable {
    var id = UUID().uuidString
    let title: String
    let body: String
    var sent = false
    var retryAt = Date.distantPast
    var markdown: Bool? = nil
    var messageKeys: [String]? = nil
    var batchId: String? = nil
    var partIndex: Int? = nil
    var partCount: Int? = nil
    var createdAt: Date? = Date()
    var attempts: Int? = nil
    var lastAttemptAt: Date? = nil
    var sentAt: Date? = nil
    var lastFailure: String? = nil
}

struct LiveState: Codable {
    var jobs = [LiveJob]()
    var outbox = [LiveNotification]()
    var cache = [String: String]()
    // 与通知入队一起落盘；nil 表示旧版本，需要从已入队消息迁移。
    var notifiedImages: Set<String>? = nil
}

/// actor 串行保护状态。网络请求期间允许接收新消息，写盘成功后才返回确认。
actor LivePipeline {
    static let shared = LivePipeline()
    private var config: LiveConfiguration?
    private var state = LiveState()
    private var startupError: String?
    private var processing = false
    private var worker: Task<Void, Never>?
    private var notificationWorker: Task<Void, Never>?
    private var sendingNotifications = false
    private var activeJob: (id: String, started: Date)?
    private var activeStage = ""
    private var lastError = ""
    private let file: URL
    private let send: (URLRequest) async throws -> (Data, URLResponse)
    private let transcribe: ((URL) async throws -> String)?

    init(directory: URL = LiveConfiguration.directory, configuration: LiveConfiguration? = nil,
         send: @escaping (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) },
         transcribe: ((URL) async throws -> String)? = nil) {
        self.send = send
        self.transcribe = transcribe
        file = directory.appendingPathComponent("queue.json")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            config = try configuration ?? LiveConfiguration.load()
            if FileManager.default.fileExists(atPath: file.path) {
                state = try JSONDecoder().decode(LiveState.self, from: Data(contentsOf: file))
            }
            if state.notifiedImages == nil {
                let legacy = state
                state.notifiedImages = Set(legacy.jobs.filter { $0.notified && $0.notify != false }
                    .flatMap { Self.imageNotificationBlocks($0, cache: legacy.cache).map(\.key) })
                try JSONEncoder().encode(state).write(to: file, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            }
        } catch {
            startupError = "无法读取本地配置或队列：\(error.localizedDescription)"
        }
    }

    private func transaction(_ update: (inout LiveState) throws -> Void) throws {
        if let startupError { throw APIRequestError.internalError(startupError) }
        var next = state
        try update(&next)
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        state = next
    }

    func saveConfiguration(_ value: LiveConfiguration) throws {
        try value.save()
        config = value
    }

    func ingest(_ batch: LiveBatch, files: [String: Data] = [:]) throws -> Int {
        try batch.validate()
        var mediaFiles = [String: String]()
        let mediaDirectory = file.deletingLastPathComponent().appendingPathComponent("media", isDirectory: true)
        var total = 0
        for reference in batch.media ?? [] {
            let url = try Self.mediaURL(reference.url)
            guard let data = files[reference.field], !data.isEmpty else {
                throw APIRequestError.badRequest("上传媒体缺少字段 \(reference.field)")
            }
            total += data.count
            guard total <= 30 * 1024 * 1024 else { throw APIRequestError.badRequest("媒体总大小超过 30MB") }
            let name = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() + ".bin"
            try FileManager.default.createDirectory(at: mediaDirectory, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            let destination = mediaDirectory.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: destination.path) {
                try data.write(to: destination, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            }
            mediaFiles[url.absoluteString] = name
        }
        if batch.media != nil {
            for message in batch.messages {
                var required = [URL]()
                if message.content_type == 2 { required = try Self.imageURLs(message.org_msg_content) }
                if message.content_type == 3 {
                    guard let audio = message.more_info?["url"]?.string else {
                        throw APIRequestError.badRequest("语音消息缺少音频地址")
                    }
                    required.append(try Self.mediaURL(audio))
                    if let ppt = message.more_info?["target_ppt"]?["pic_url"]?.string {
                        required.append(try Self.mediaURL(ppt))
                    }
                }
                guard required.allSatisfy({ mediaFiles[$0.absoluteString] != nil }) else {
                    throw APIRequestError.badRequest("图片、音频或关联课件未完整上传")
                }
            }
        }
        var known = Set(state.jobs.map(\.key))
        var added = 0
        try transaction { next in
            for message in batch.messages {
                let key = batch.roomKey + ":" + message.comment_id
                if known.insert(key).inserted {
                    var job = LiveJob(key: key, room: batch.roomKey, title: batch.title, message: message)
                    job.mediaFiles = mediaFiles
                    job.notify = batch.notify
                    next.jobs.append(job)
                    added += 1
                } else if batch.notify != false,
                          let index = next.jobs.firstIndex(where: { $0.key == key && $0.notify == false }) {
                    // 导出任务也被实时监听收到时，允许它参与一次正常推送。
                    next.jobs[index].notify = true
                }
            }
        }
        return added
    }

    func retryFailures() throws {
        try transaction { next in
            for index in next.jobs.indices where next.jobs[index].error != nil {
                next.jobs[index].result = nil
                next.jobs[index].error = nil
                next.jobs[index].attempts = 0
                next.jobs[index].failureCounts = nil
                next.jobs[index].retryAt = .distantPast
                next.jobs[index].notified = false
            }
        }
        lastError = ""
    }

    static let speechVersion = 8

    private func speechPrompt(room: String) -> String {
        SpeechVocabulary.prompt(manual: config?.speechPrompt ?? "", messages: state.jobs.filter { $0.room == room }.map(\.message))
    }

    private static func speechProfile(_ prompt: String, magpie: Bool) -> String {
        let hash = SHA256.hash(data: Data(prompt.utf8)).map { String(format: "%02x", $0) }.joined()
        return "speech-v\(speechVersion):\(SpeechTranscriber.profile(magpie: magpie)):\(hash)"
    }

    /// 页面回显只读取现有结果，不能借用会迁移缓存、重新入队的导出接口。
    func transcripts(_ request: TranscriptQuery) throws -> [TranscriptResult] {
        if let startupError { throw APIRequestError.internalError(startupError) }
        guard [request.appId, request.aliveId, request.roomId].allSatisfy({ !$0.isEmpty && $0.count <= 1000 }),
              request.commentIds.count <= 100,
              request.commentIds.allSatisfy({ !$0.isEmpty && $0.count < 256 }) else {
            throw APIRequestError.badRequest("转写查询参数无效，每次最多查询 100 条")
        }
        let room = "\(request.appId):\(request.aliveId):\(request.roomId)"
        let wanted = Set(request.commentIds)
        let jobs = Dictionary(uniqueKeysWithValues: state.jobs.filter {
            $0.room == room && $0.message.content_type == 3 && wanted.contains($0.message.comment_id)
        }.map { ($0.message.comment_id, $0) })
        var visited = Set<String>()
        return request.commentIds.filter { visited.insert($0).inserted }.map { id in
            guard let job = jobs[id] else { return TranscriptResult(commentId: id, status: .missing) }
            guard job.result != nil else { return TranscriptResult(commentId: id, status: .pending) }
            if let error = job.error { return TranscriptResult(commentId: id, status: .failed, error: error) }
            let speech = speechText(job)
            guard !speech.isEmpty else {
                return TranscriptResult(commentId: id, status: .failed, error: "暂无有效转写，请重新识别")
            }
            return TranscriptResult(commentId: id, status: .completed, text: speech)
        }
    }

    /// 页面回显和 Markdown 共用语音正文，不混入附带课件的 OCR。
    private func speechText(_ job: LiveJob) -> String {
        var text: String?
        if let raw = job.message.more_info?["url"]?.string, let url = try? Self.mediaURL(raw), let profile = job.speechProfile {
            let identity = job.mediaFiles?[url.absoluteString] ?? url.absoluteString
            text = state.cache["\(profile):\(identity)"]
        }
        if text == nil, let result = job.result, let start = result.range(of: "【语音转写】\n") {
            text = String(result[start.upperBound...]).components(separatedBy: "\n\n【关联课件 OCR】").first
        }
        return SpeechTextLayout.paragraphs(text ?? "")
    }

    func markdownExport(_ request: MarkdownExportRequest) throws -> MarkdownExportState {
        if let startupError { throw APIRequestError.internalError(startupError) }
        guard [request.appId, request.aliveId, request.roomId, request.title].allSatisfy({ !$0.isEmpty && $0.count <= 1000 }),
              request.commentIds.count <= 100_000, request.commentIds.allSatisfy({ !$0.isEmpty && $0.count < 256 }) else {
            throw APIRequestError.badRequest("导出参数无效")
        }
        let room = "\(request.appId):\(request.aliveId):\(request.roomId)"
        let ids = Set(request.commentIds)
        let profile = Self.speechProfile(speechPrompt(room: room), magpie: config?.magpieEnabled == true)
        let outdated = Set(state.jobs.filter {
            $0.room == room && ids.contains($0.message.comment_id) && $0.result != nil
                && (($0.message.content_type == 3 && (($0.recognitionVersion ?? 0) < Self.speechVersion || $0.speechProfile != profile))
                    || (($0.message.content_type == 2 || $0.message.more_info?["target_ppt"] != nil) && ($0.recognitionVersion ?? 0) < 2))
        }.map(\.key))
        if !outdated.isEmpty {
            // 旧语音引擎的结果升级为长音频模型；旧 OCR 未指定中文语言，需要重新处理。
            try transaction { next in
                for index in next.jobs.indices where outdated.contains(next.jobs[index].key) {
                    next.jobs[index].result = nil
                    next.jobs[index].error = nil
                    next.jobs[index].attempts = 0
                    next.jobs[index].failureCounts = nil
                    next.jobs[index].retryAt = .distantPast
                }
            }
        }
        let jobs = state.jobs.filter { $0.room == room && ids.contains($0.message.comment_id) }
            .sorted {
                if $0.message.created_timestamp != $1.message.created_timestamp {
                    return $0.message.created_timestamp < $1.message.created_timestamp
                }
                return $0.message.comment_id < $1.message.comment_id
            }
        let present = Set(jobs.map { $0.message.comment_id })
        let missing = ids.subtracting(present).sorted()
        let completed = jobs.filter { $0.result != nil }.count
        let failed = jobs.filter { $0.result != nil && $0.error != nil }.count
        var markdown: String?
        if completed == ids.count {
            let clean = { (text: String) in text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ") }
            let format = DateFormatter()
            format.dateFormat = "HH:mm:ss"
            if let first = jobs.first, let last = jobs.last,
               !Calendar.current.isDate(Date(timeIntervalSince1970: first.message.created_timestamp),
                                        inSameDayAs: Date(timeIntervalSince1970: last.message.created_timestamp)) {
                format.dateFormat = "yyyy-MM-dd HH:mm:ss"
            }
            var sections = [String]()
            for job in jobs {
                let message = job.message
                let time = format.string(from: Date(timeIntervalSince1970: message.created_timestamp))
                var section = "## \(time)\n\n"
                if let error = job.error {
                    section += "> 处理失败：\(clean(error))"
                } else if message.content_type == 3 {
                    section += speechText(job)
                } else {
                    // 去掉内部推送标题和图片类型标签，保留原始正文。
                    var body = (job.result ?? "").split(separator: "\n", omittingEmptySubsequences: false).dropFirst().joined(separator: "\n")
                    if message.content_type == 2 {
                        let marker = "【图片 OCR】\n"
                        if body.hasPrefix(marker) { body.removeFirst(marker.count) }
                        body = body.replacingOccurrences(of: "\n\n" + marker, with: "\n\n")
                    }
                    section += body
                }
                sections.append(section)
            }
            markdown = sections.joined(separator: "\n\n") + "\n"
        }
        return MarkdownExportState(total: ids.count, completed: completed, failed: failed, missing: missing, markdown: markdown)
    }

    private enum NotificationSource {
        case live(messageKeys: [String])
        case markdown(exportId: UUID)
    }

    private static func notificationTime(_ date: Date) -> String {
        let format = DateFormatter()
        format.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return format.string(from: date)
    }

    /// 所有 Bark 通知统一在这里生成标题、分段和追踪信息。
    private static func makeNotifications(body: String, time: Date, source: NotificationSource) -> [LiveNotification] {
        guard !body.isEmpty else { return [] }
        let parts = chunks(body, limit: 1000)
        let title = notificationTime(time)
        let batchId: String
        let markdown: Bool
        let messageKeys: [String]?
        switch source {
        case .live(let keys):
            batchId = UUID().uuidString
            markdown = false
            messageKeys = keys
        case .markdown(let exportId):
            batchId = exportId.uuidString
            markdown = true
            messageKeys = nil
        }
        return parts.enumerated().map { index, part in
            LiveNotification(id: markdown ? "markdown:\(batchId):\(index)" : UUID().uuidString,
                title: title, body: part, markdown: markdown,
                messageKeys: messageKeys, batchId: batchId, partIndex: index + 1, partCount: parts.count)
        }
    }

    /// 使用导出操作 ID 去重；持久化后交由原有 Bark 队列发送及重试。
    func notifyMarkdown(_ request: MarkdownNotificationRequest) throws -> Int {
        guard !request.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              request.title.count <= 1000, !request.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              request.markdown.utf8.count <= 10 * 1024 * 1024 else {
            throw APIRequestError.badRequest("Markdown 标题或正文无效，正文最大 10MB")
        }
        guard config?.barkURL.isEmpty == false else {
            throw APIRequestError.badRequest("请先在消息转发设置中配置 Bark 地址")
        }
        let notifications = Self.makeNotifications(body: request.markdown, time: Date(), source: .markdown(exportId: request.id))
        let prefix = "markdown:\(request.id.uuidString):"
        if state.outbox.contains(where: { $0.id.hasPrefix(prefix) }) { return notifications.count }
        try transaction { next in
            next.outbox.append(contentsOf: notifications)
        }
        return notifications.count
    }

    func statusText() -> String {
        if let startupError { return startupError }
        let waiting = state.jobs.filter { $0.result == nil }.count
        let sending = state.outbox.filter { !$0.sent }.count
        return "语音顺序：\(SpeechTranscriber.engineName(magpie: config?.magpieEnabled == true))；待识别 \(waiting) 条，待推送 \(sending) 条通知" +
            (config?.barkURL.isEmpty != false ? "；尚未配置 Bark" : "") +
            (activeJob.map { "；正在处理 \($0.id)，阶段：\(activeStage)，已用时 \(Int(Date().timeIntervalSince($0.started))) 秒" } ?? "") +
            (lastError.isEmpty ? "" : "；\(lastError)")
    }

    func start() {
        guard worker == nil else { return }
        worker = Task {
            while !Task.isCancelled {
                await processOnce(deliverNotifications: false)
                // 有积压时只短暂让出执行权；空闲或等待重试时再低频轮询。
                let ready = state.jobs.contains { $0.result == nil && $0.retryAt <= Date() }
                do { try await Task.sleep(nanoseconds: ready ? 100_000_000 : 2_000_000_000) } catch { break }
            }
        }
        notificationWorker = Task {
            while !Task.isCancelled {
                await processNotifications()
                do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { break }
            }
        }
    }

    func stop() async {
        worker?.cancel()
        notificationWorker?.cancel()
        worker = nil
        notificationWorker = nil
        // 只取消直播自有任务；共享引擎可能正在为本地字幕工作，退出应用时再全局关闭。
    }

    func shutdown() async {
        let current = worker
        let notifications = notificationWorker
        await stop()
        await current?.value
        await notifications?.value
    }

    func processOnce(deliverNotifications: Bool = true) async {
        guard !processing, startupError == nil else { return }
        processing = true
        defer { processing = false }
        do {
            let started = Date()
            let jobs = state.jobs.filter { $0.result == nil && $0.retryAt <= Date() }
                .sorted { ($0.notify != false ? 0 : 1) < ($1.notify != false ? 0 : 1) }.prefix(50)
            for job in jobs {
                try Task.checkCancellation()
                activeJob = (job.message.comment_id, Date())
                activeStage = "准备媒体"
                NSLog("[OpenMac] 开始处理消息 %@", job.message.comment_id)
                defer {
                    NSLog("[OpenMac] 结束处理消息 %@，耗时 %.1f 秒", job.message.comment_id,
                          Date().timeIntervalSince(activeJob?.started ?? Date()))
                    activeJob = nil
                    activeStage = ""
                }
                let prompt = speechPrompt(room: job.room)
                let magpie = config?.magpieEnabled == true
                let profile = Self.speechProfile(prompt, magpie: magpie)
                do {
                    let text = try await render(job.message, mediaFiles: job.mediaFiles ?? [:], speechPrompt: prompt, magpie: magpie)
                    try transaction { next in
                        guard let index = next.jobs.firstIndex(where: { $0.key == job.key }) else { return }
                        next.jobs[index].result = text
                        next.jobs[index].recognitionVersion = Self.speechVersion
                        next.jobs[index].speechProfile = profile
                        next.jobs[index].error = nil
                    }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    let detail = error.localizedDescription
                    NSLog("[OpenMac] 消息 %@ 处理失败：%@", job.message.comment_id, detail)
                    lastError = detail
                    try transaction { next in
                        guard let index = next.jobs.firstIndex(where: { $0.key == job.key }) else { return }
                        next.jobs[index].recognitionVersion = Self.speechVersion
                        next.jobs[index].speechProfile = profile
                        // 每个分段独立累计，规划阶段偶发失败或切换分段都不能清空已有失败次数。
                        let failureUnit = (error as? SpeechChunks.Failure)?.unit ?? "message"
                        let previous = next.jobs[index].failureCounts?[failureUnit]
                            ?? (next.jobs[index].failureCounts == nil && failureUnit == "message" ? next.jobs[index].attempts : 0)
                        next.jobs[index].attempts = previous + 1
                        if next.jobs[index].failureCounts == nil { next.jobs[index].failureCounts = [:] }
                        next.jobs[index].failureCounts?[failureUnit] = previous + 1
                        next.jobs[index].error = detail
                        next.jobs[index].retryAt = Date().addingTimeInterval(Double(next.jobs[index].attempts * 30))
                        if next.jobs[index].attempts >= 3 {
                            let raw = String(data: try JSONEncoder().encode(job.message), encoding: .utf8) ?? ""
                            next.jobs[index].result = "【识别失败，保留原始消息】\n\(detail)\n\(raw)"
                        }
                    }
                }
                // 长识别完成后及时处理推送，让下一轮优先领取实时消息。
                if Date().timeIntervalSince(started) >= 2 { break }
            }
            if deliverNotifications { await processNotifications() }
        } catch is CancellationError { }
        catch { lastError = error.localizedDescription }
    }

    func processNotifications() async {
        guard !sendingNotifications, startupError == nil else { return }
        sendingNotifications = true
        defer { sendingNotifications = false }
        do {
            try enqueueNotifications()
            try await sendNotifications()
        } catch { lastError = error.localizedDescription }
    }

    private func render(_ message: LiveMessage, mediaFiles: [String: String], speechPrompt: String, magpie: Bool) async throws -> String {
        var parts = [String]()
        switch message.content_type {
        case 0: parts.append(message.org_msg_content)
        case 2:
            for url in try Self.imageURLs(message.org_msg_content) {
                let text = try await recognize(url: url, speech: false, mediaFiles: mediaFiles)
                parts.append("【图片 OCR】\n\(text.isEmpty ? "未识别到文字" : text)\n\(url.absoluteString)")
            }
        case 3:
            guard let audio = message.more_info?["url"]?.string else {
                throw APIRequestError.badRequest("语音消息缺少 URL")
            }
            let speech = try await recognize(url: Self.mediaURL(audio), speech: true, mediaFiles: mediaFiles, prompt: speechPrompt, magpie: magpie)
            parts.append("【语音转写】\n\n" + SpeechTextLayout.paragraphs(speech))
            if let picture = message.more_info?["target_ppt"]?["pic_url"]?.string {
                parts.append("【关联课件 OCR】\n" + (try await recognize(url: Self.mediaURL(picture), speech: false, mediaFiles: mediaFiles)))
            }
        default: parts.append("【消息类型 \(message.content_type)】\n\(message.org_msg_content)")
        }
        let format = DateFormatter()
        format.dateFormat = "MM-dd HH:mm:ss"
        let name = message.comment_name ?? message.wx_nickname ?? "发送者"
        return "[\(format.string(from: Date(timeIntervalSince1970: message.created_timestamp)))] \(name)\n" + parts.joined(separator: "\n\n")
    }

    private func recognize(url: URL, speech: Bool, mediaFiles: [String: String], prompt: String = "", magpie: Bool = false) async throws -> String {
        let stored = mediaFiles[url.absoluteString]
        let key = "\(speech ? Self.speechProfile(prompt, magpie: magpie) : "ocr-zh-v2"):\(stored ?? url.absoluteString)"
        if let cached = state.cache[key], !speech || !cached.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return cached
        }
        let data: Data
        if let stored {
            let localFile = file.deletingLastPathComponent().appendingPathComponent("media").appendingPathComponent(stored)
            data = try Data(contentsOf: localFile)
        } else {
            data = try await Self.download(url)
        }
        let text: String
        activeStage = speech ? "语音识别（硬期限 600 秒）" : "图片识别"
        if speech {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp3")
            try data.write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            if let transcribe { text = try await transcribe(file).trimmingCharacters(in: .whitespacesAndNewlines) }
            else {
                text = try await SpeechTranscriber.transcribe(file: file, prompt: prompt, magpie: magpie) { stage in
                    await self.updateSpeechStage(stage)
                }.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !text.isEmpty else { throw APIRequestError.internalError("语音识别返回空文本，请重试识别") }
        } else {
            text = try OCRService().recognizeText(in: data).text
        }
        try transaction { $0.cache[key] = text }
        return text
    }

    private func updateSpeechStage(_ stage: String) {
        activeStage = stage
        if let activeJob { NSLog("[OpenMac] 消息 %@：%@", activeJob.id, stage) }
    }

    static func mediaURL(_ string: String) throws -> URL {
        guard var parts = URLComponents(string: string), let host = parts.host,
              ["http", "https"].contains(parts.scheme), parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 80 || parts.port == 443,
              ["myqcloud.com", "xiaoeknow.com"].contains(where: { host.hasSuffix("." + $0) }) else {
            throw APIRequestError.badRequest("当前媒体地址不受支持，请使用文件上传")
        }
        parts.scheme = "https"
        parts.port = nil
        guard let url = parts.url else { throw APIRequestError.badRequest("媒体 URL 无效") }
        return url
    }

    static func imageURLs(_ raw: String) throws -> [URL] {
        struct Image: Decodable { let DownUrl: String }
        let images = try JSONDecoder().decode([Image].self, from: Data(raw.utf8))
        var urls = [String: URL]()
        var order = [String]()
        for image in images {
            let url = try mediaURL(image.DownUrl)
            let key = (url.host ?? "") + url.path
            if urls[key] == nil { order.append(key) }
            if urls[key] == nil || url.query == nil { urls[key] = url }
        }
        return order.compactMap { urls[$0] }
    }

    static func download(_ url: URL) async throws -> Data {
        let session = URLSession(configuration: .ephemeral, delegate: LiveMediaRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.timeoutInterval = 45
        let (file, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
            throw APIRequestError.internalError("媒体下载失败")
        }
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= 30 * 1024 * 1024 else { throw APIRequestError.badRequest("媒体文件超过 30MB") }
        return try Data(contentsOf: file)
    }

    static func chunks(_ text: String, limit: Int = 1800) -> [String] {
        var result = [String](), chunk = "", size = 0
        for scalar in text.unicodeScalars {
            let part = String(scalar)
            if size + part.utf8.count > limit && !chunk.isEmpty {
                // 优先在段落、换行或句末拆分，保留所有分隔符，拼接后仍是原始正文。
                let boundary = chunk.range(of: "\n\n", options: .backwards)?.upperBound
                    ?? chunk.lastIndex(where: { "\n。！？；!?".contains($0) }).map { chunk.index(after: $0) }
                if let boundary, chunk[..<boundary].utf8.count >= limit / 3 {
                    result.append(String(chunk[..<boundary]))
                    chunk = String(chunk[boundary...])
                    size = chunk.utf8.count
                } else {
                    result.append(chunk); chunk = ""; size = 0
                }
            }
            chunk += part; size += part.utf8.count
        }
        if !chunk.isEmpty { result.append(chunk) }
        return result
    }

    private struct ImageNotificationBlock {
        let key: String
        let text: String
    }

    /// 用确切的缓存 OCR 块定位图片正文，不按关键词截断语音或删除普通文字。
    private static func imageNotificationBlocks(_ job: LiveJob, cache: [String: String]) -> [ImageNotificationBlock] {
        guard job.error == nil, let result = job.result else { return [] }
        let urls: [URL]
        switch job.message.content_type {
        case 2: urls = (try? imageURLs(job.message.org_msg_content)) ?? []
        case 3:
            guard let raw = job.message.more_info?["target_ppt"]?["pic_url"]?.string,
                  let url = try? mediaURL(raw) else { return [] }
            urls = [url]
        default: return []
        }
        return urls.compactMap { url in
            let identity = job.mediaFiles?[url.absoluteString] ?? url.absoluteString
            guard let ocr = cache["ocr-zh-v2:\(identity)"], !ocr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let text = job.message.content_type == 3
                ? "【关联课件 OCR】\n\(ocr)"
                : "【图片 OCR】\n\(ocr)\n\(url.absoluteString)"
            guard result.contains(text) else { return nil }
            return ImageNotificationBlock(key: job.room + ":" + identity, text: text)
        }
    }

    private static func notificationBody(_ job: LiveJob, cache: [String: String], seen: inout Set<String>) -> String? {
        guard var body = job.result else { return nil }
        let images = imageNotificationBlocks(job, cache: cache)
        var removed = 0
        for image in images {
            if !seen.insert(image.key).inserted, let range = body.range(of: image.text, options: .backwards) {
                body.removeSubrange(range)
                removed += 1
            }
        }
        if job.message.content_type == 2, !images.isEmpty, removed == images.count,
           images.count == ((try? imageURLs(job.message.org_msg_content).count) ?? 0) { return nil }
        // 时间放在通知标题中；正文不重复内部发送者标题或识别类型标签。
        body = body.split(separator: "\n", omittingEmptySubsequences: false).dropFirst().joined(separator: "\n")
        let marker = job.message.content_type == 3 ? "【语音转写】\n"
            : job.message.content_type == 2 ? "【图片 OCR】\n" : ""
        if !marker.isEmpty, body.hasPrefix(marker) { body.removeFirst(marker.count) }
        if job.message.content_type == 2 {
            body = body.replacingOccurrences(of: "\n\n【图片 OCR】\n", with: "\n\n")
        } else if job.message.content_type == 3 {
            body = body.replacingOccurrences(of: "\n\n【关联课件 OCR】\n", with: "\n\n")
        }
        return body.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func enqueueNotifications() throws {
        let ready = state.jobs.filter { $0.result != nil && !$0.notified && $0.notify != false }
        guard !ready.isEmpty else { return }
        try transaction { next in
            var seen = next.notifiedImages ?? []
            for room in Set(ready.map(\.room)).sorted() {
                // 有失败重试中的较早消息时先等它，保持房间内的发送顺序。
                let roomJobs = next.jobs.filter { $0.room == room && !$0.notified && $0.notify != false }
                    .sorted { $0.message.created_timestamp < $1.message.created_timestamp }
                let messages = Array(roomJobs.prefix(while: { $0.result != nil }))
                guard !messages.isEmpty else { continue }
                let bodies = messages.compactMap { job -> (key: String, time: Date, body: String)? in
                    guard let body = Self.notificationBody(job, cache: next.cache, seen: &seen) else { return nil }
                    return (job.key, Date(timeIntervalSince1970: job.message.created_timestamp), body)
                }
                let body = bodies.map { bodies.count > 1 ? "\(Self.notificationTime($0.time))\n\n\($0.body)" : $0.body }
                    .joined(separator: "\n\n——\n\n")
                if let first = bodies.first {
                    next.outbox.append(contentsOf: Self.makeNotifications(body: body, time: first.time,
                        source: .live(messageKeys: bodies.map(\.key))))
                }
                let ids = Set(messages.map(\.key))
                for index in next.jobs.indices where ids.contains(next.jobs[index].key) { next.jobs[index].notified = true }
            }
            next.notifiedImages = seen
        }
    }

    private func sendNotifications() async throws {
        guard let config, !config.barkURL.isEmpty, let url = URL(string: config.barkURL) else { return }
        for notification in state.outbox.filter({ !$0.sent }).prefix(50) {
            try Task.checkCancellation()
            if notification.retryAt > Date() { break }
            try Task.checkCancellation()
            do {
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.timeoutInterval = 20
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                var notificationPayload: [String: Any] = [
                    "title": notification.title, "body": notification.body, "group": "OpenMac 消息", "isArchive": 1
                ]
                // 新版 Bark 渲染 Markdown，body 供旧版客户端回退；较小分段为两个字段预留载荷空间。
                if notification.markdown == true { notificationPayload["markdown"] = notification.body }
                request.httpBody = try JSONSerialization.data(withJSONObject: notificationPayload)
                try transaction { next in
                    if let index = next.outbox.firstIndex(where: { $0.id == notification.id }) {
                        next.outbox[index].attempts = (next.outbox[index].attempts ?? 0) + 1
                        next.outbox[index].lastAttemptAt = Date()
                    }
                }
                let (data, response) = try await send(request)
                let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                guard (response as? HTTPURLResponse)?.statusCode == 200, payload?["code"] as? Int == 200 else {
                    throw APIRequestError.internalError("Bark 未确认成功")
                }
                try transaction { next in
                    if let index = next.outbox.firstIndex(where: { $0.id == notification.id }) {
                        next.outbox[index].sent = true
                        next.outbox[index].sentAt = Date()
                        next.outbox[index].lastFailure = nil
                    }
                }
                if lastError == "Bark 推送失败，将在 30 秒后重试" { lastError = "" }
            } catch is CancellationError {
                return
            } catch {
                lastError = "Bark 推送失败，将在 30 秒后重试"
                try transaction { next in
                    if let index = next.outbox.firstIndex(where: { $0.id == notification.id }) {
                        next.outbox[index].retryAt = Date().addingTimeInterval(30)
                        next.outbox[index].lastFailure = error.localizedDescription
                    }
                }
                break
            }
        }
    }
}

private final class LiveMediaRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, let safe = try? LivePipeline.mediaURL(url.absoluteString) else {
            completionHandler(nil); return
        }
        var request = request
        request.url = safe
        completionHandler(request)
    }
}
#endif

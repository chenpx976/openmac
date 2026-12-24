#if os(macOS)
import AVFoundation
import Foundation

/// 只向本机 Magpie 交付音轨。上游账号和转发由 Magpie 管理。
enum MagpieSpeech {
    static let model = "codex/codex-transcribe"
    private static let base = URL(string: "http://127.0.0.1:3425/v1/")!
    typealias Transport = (URLRequest) async throws -> (Data, URLResponse)

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    static func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }

    private static func response(_ request: URLRequest, transport: Transport) async throws -> Data {
        try Task.checkCancellation()
        let (data, response) = try await transport(request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw APIRequestError.internalError("Magpie 请求失败")
        }
        return data
    }

    static func available(transport: Transport = send) async throws -> Bool {
        struct Models: Decodable {
            struct Model: Decodable { let id: String }
            let data: [Model]
        }
        let url = URL(string: "models?kind=transcription", relativeTo: base)!.absoluteURL
        let data = try await response(URLRequest(url: url, timeoutInterval: 2), transport: transport)
        return try JSONDecoder().decode(Models.self, from: data).data.contains { $0.id == model }
    }

    static func transcribe(file: URL) async throws -> String {
        guard try await available() else { throw APIRequestError.internalError("Magpie 未提供听写模型") }
        // 直播短语音和长文件分段可能分别为 MP3 和 CAF，统一导出无原始元数据的 M4A。
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: temp) }
        try await SpeechTranscriber.exportAudio(AVURLAsset(url: file), to: temp)
        try Task.checkCancellation()
        return try await transcribe(audio: Data(contentsOf: temp))
    }

    static func transcribe(audio: Data, transport: Transport = send) async throws -> String {
        struct Transcript: Decodable { let text: String }
        guard !audio.isEmpty else { throw APIRequestError.badRequest("音频为空") }
        let boundary = "OpenMac-" + UUID().uuidString
        var body = Data()
        func append(_ value: String) { body.append(contentsOf: value.utf8) }
        for (key, value) in [("model", model), ("language", "zh"), ("response_format", "json")] {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n")
        }
        append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.m4a\"\r\n")
        append("Content-Type: audio/mp4\r\n\r\n")
        body.append(audio)
        append("\r\n--\(boundary)--\r\n")
        var request = URLRequest(url: base.appendingPathComponent("audio/transcriptions"), timeoutInterval: 45)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let data = try await response(request, transport: transport)
        let text = try JSONDecoder().decode(Transcript.self, from: data).text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw APIRequestError.internalError("Magpie 未返回有效文字") }
        return text.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? text
    }
}

/// 已取消的任务不得继续尝试下一个引擎。只记录引擎名，不输出音频、提示或响应正文。
enum LiveSpeechRoute {
    typealias Recognize = () async throws -> String

    static func run(magpie: Recognize?, qwen: Recognize?, apple: Recognize) async throws -> String {
        for (name, recognize) in [("Magpie", magpie), ("Qwen", qwen)] {
            guard let recognize else { continue }
            try Task.checkCancellation()
            do {
                let text = try await recognize().trimmingCharacters(in: .whitespacesAndNewlines)
                try Task.checkCancellation()
                if !text.isEmpty { return text }
            } catch is CancellationError { throw CancellationError() }
            catch let error as URLError where error.code == .cancelled { throw CancellationError() }
            catch { try Task.checkCancellation() }
            NSLog("[OpenMac] %@ 转写不可用，尝试下一引擎", name)
        }
        try Task.checkCancellation()
        let text = try await apple().trimmingCharacters(in: .whitespacesAndNewlines)
        try Task.checkCancellation()
        guard !text.isEmpty else { throw APIRequestError.internalError("Apple 语音识别返回空文本") }
        return text
    }
}
#endif

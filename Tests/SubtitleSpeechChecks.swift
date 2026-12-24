import Foundation
import Darwin

private actor SubtitleSpeechPause {
    private var continuation: CheckedContinuation<Void, Never>?

    func hold() async {
        await withCheckedContinuation { continuation = $0 }
    }

    func waitUntilHeld() async throws {
        for _ in 0..<200 {
            if continuation != nil { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw NSError(domain: "Speech progress did not pause", code: 1)
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private func waitForSpeechFixture(_ file: URL) async throws -> String {
    for _ in 0..<200 {
        if let value = try? String(contentsOf: file) { return value }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    throw NSError(domain: "Speech fixture did not start", code: 1)
}

private func waitForSpeechExit(_ pid: String) async throws {
    for _ in 0..<100 {
        if kill(Int32(pid)!, 0) != 0 && errno == ESRCH { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw NSError(domain: "空闲识别进程未被回收", code: 1)
}

private func waitForSpeechQueue(_ worker: SpeechWorker) async throws {
    for _ in 0..<100 {
        if await worker.waitingRequestCount > 0 { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw NSError(domain: "请求未进入识别等待队列", code: 1)
}

private func checkBusySpeechPressure(directory: URL) async throws {
    let folder = directory.appendingPathComponent("pressure")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appendingPathComponent("source")
    // 普通空闲期限远长于退出检查的 2 秒上限，避免超时回收掩盖压力事件丢失。
    let worker = SpeechWorker(timeout: 5, idleTimeout: .seconds(60))
    do {
        let warm = try await worker.recognizeOnly(file: file, prompt: "warm")
        let subtitle = Task { try await worker.recognizeSubtitles(file: file, prompt: "subtitle-hold") }
        defer { subtitle.cancel() }
        let pid = try await waitForSpeechFixture(folder.appendingPathComponent("subtitle-hold.started"))
        try check(warm == pid + ":warm", "空闲超时前应复用已有进程")
        let live = Task { try await worker.recognizeOnly(file: file, prompt: "live-hold") }
        defer { live.cancel() }
        try await waitForSpeechQueue(worker)
        await worker.handleMemoryPressure()
        try Data().write(to: folder.appendingPathComponent("subtitle-hold.release"))
        try check(try await subtitle.value.first?.text == pid + ":subtitle-hold", "内存压力不能打断字幕")
        let livePID = try await waitForSpeechFixture(folder.appendingPathComponent("live-hold.started"))
        try check(livePID == pid, "有直播排队时不能在请求间回收模型")
        try Data().write(to: folder.appendingPathComponent("live-hold.release"))
        try check(try await live.value == pid + ":live-hold", "排队直播应正常完成")
        try await waitForSpeechExit(pid)

        let restarted = try await worker.transcribe(file: file, prompt: "restart")
        let nextPID = String(restarted.prefix { $0 != ":" })
        try check(nextPID != pid && restarted.hasSuffix(":restart"), "压力回收后直播应自动重启")
    } catch {
        await worker.shutdown()
        throw error
    }
    await worker.shutdown()
}

private func checkSpeechRetirement(directory: URL) async throws {
    let folder = directory.appendingPathComponent("idle")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appendingPathComponent("source")
    let worker = SpeechWorker(timeout: 5, idleTimeout: .milliseconds(300))
    do {
        let warm = try await worker.recognizeOnly(file: file, prompt: "warm")
        let subtitle = Task { try await worker.recognizeSubtitles(file: file, prompt: "subtitle-hold") }
        defer { subtitle.cancel() }
        let pid = try await waitForSpeechFixture(folder.appendingPathComponent("subtitle-hold.started"))
        try check(warm == pid + ":warm", "空闲超时前应复用已有进程")
        try await Task.sleep(for: .milliseconds(450))
        try Data().write(to: folder.appendingPathComponent("subtitle-hold.release"))
        try check(try await subtitle.value.first?.text == pid + ":subtitle-hold", "旧定时器不能打断字幕")
        try await waitForSpeechExit(pid)
        let cues = try await worker.recognizeSubtitles(file: file, prompt: "after-idle")
        try check(cues.first?.text.hasSuffix(":after-idle") == true, "空闲回收后字幕应自动重启")
    } catch {
        await worker.shutdown()
        throw error
    }
    await worker.shutdown()
}

private func checkEnqueueDuringRetirement(file: URL) async throws {
    let pause = SubtitleSpeechPause()
    let worker = SpeechWorker(timeout: 5, beforeIdleTermination: { await pause.hold() })
    let first = try await worker.recognizeOnly(file: file, prompt: "before")
    let pid = String(first.prefix { $0 != ":" })
    let retirement = Task { await worker.handleMemoryPressure() }
    do {
        try await pause.waitUntilHeld()
        let next = Task { try await worker.recognizeOnly(file: file, prompt: "during") }
        defer { next.cancel() }
        try await waitForSpeechQueue(worker)
        try check(kill(Int32(pid)!, 0) == 0, "新请求入队时旧进程应仍在回收中")
        await pause.release()
        await retirement.value
        let result = try await next.value
        try check(result.hasSuffix(":during") && !result.hasPrefix(pid + ":"), "回收期间入队应等待新进程并完成")
    } catch {
        await pause.release()
        await retirement.value
        await worker.shutdown()
        throw error
    }
    await worker.shutdown()
}

/// 使用测试 runner 的子进程协议检查关闭重入，以及字幕任务与直播任务的取消隔离。
private func checkMagpieSpeech() async throws {
    let legacy = try JSONDecoder().decode(LiveConfiguration.self, from: Data(#"{"barkURL":""}"#.utf8))
    try check(legacy.magpieEnabled != true, "旧配置不能隐式上传直播音频")
    try check(SpeechTranscriber.profile(magpie: true) != SpeechTranscriber.profile(magpie: false),
              "Magpie 与本地策略必须隔离缓存")
    func response(_ request: URLRequest, _ json: String, status: Int = 200) -> (Data, URLResponse) {
        (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    let ready = try await MagpieSpeech.available { request in
        try check(request.url?.absoluteString == "http://127.0.0.1:3425/v1/models?kind=transcription", "检查听写模型")
        return response(request, #"{"data":[{"id":"codex/codex-transcribe"}]}"#)
    }
    try check(ready, "应识别 Magpie 听写模型")
    let absent = try await MagpieSpeech.available { response($0, #"{"data":[]}"#) }
    try check(!absent, "没有听写模型时不得上传音频")
    let bytes = Data([255, 0, 1, 199])
    let transcript = try await MagpieSpeech.transcribe(audio: bytes) { request in
        let body = request.httpBody ?? Data()
        let fields = String(decoding: body, as: UTF8.self)
        try check(request.httpMethod == "POST" && request.url?.absoluteString == "http://127.0.0.1:3425/v1/audio/transcriptions"
                  && request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true
                  && fields.contains(MagpieSpeech.model) && fields.contains("audio.m4a") && body.range(of: bytes) != nil
                  && !fields.contains("prompt"), "听写请求应保留音频，不携带房间术语")
        return response(request, #"{"text":"  開放時間  "}"#)
    }
    try check(transcript == "开放时间", "听写应清除首尾空白和统一简体字形")
    var calls = [String]()
    let first = try await LiveSpeechRoute.run(magpie: { calls.append("M"); return "听写" },
        qwen: { calls.append("Q"); return "本地" }, apple: { calls.append("A"); return "系统" })
    try check(first == "听写" && calls == ["M"], "听写成功不应重复识别")
    for (status, json) in [(503, #"{"text":"错误"}"#), (200, "invalid"), (200, #"{"text":" "}"#)] {
        calls = []
        let next = try await LiveSpeechRoute.run(magpie: {
            calls.append("M")
            return try await MagpieSpeech.transcribe(audio: bytes) { response($0, json, status: status) }
        }, qwen: { calls.append("Q"); return "本地" }, apple: { calls.append("A"); return "系统" })
        try check(next == "本地" && calls == ["M", "Q"], "HTTP 错误、无效响应或空白正文应回退 Qwen")
    }
    let fallback = try await LiveSpeechRoute.run(magpie: { throw URLError(.timedOut) },
        qwen: { throw URLError(.cannotDecodeContentData) }, apple: { "系统" })
    try check(fallback == "系统", "前两个引擎失败应转交 Apple")
    let onlyApple = try await LiveSpeechRoute.run(magpie: nil, qwen: nil, apple: { "系统" })
    try check(onlyApple == "系统", "关闭 Magpie 且未安装 Qwen 时直接调用 Apple")
    calls = []
    do {
        _ = try await LiveSpeechRoute.run(magpie: { throw URLError(.cancelled) },
            qwen: { calls.append("Q"); return "本地" }, apple: { calls.append("A"); return "系统" })
        try check(false, "不能吞掉取消")
    } catch is CancellationError {}
    try check(calls.isEmpty, "取消后不得继续识别")
}

func checkSubtitleSpeech(directory: URL) async throws {
    try await checkMagpieSpeech()
    let folder = directory.appendingPathComponent("subtitle-speech-checks")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appendingPathComponent("source")
    try await checkBusySpeechPressure(directory: folder)
    try await checkSpeechRetirement(directory: folder)
    try await checkEnqueueDuringRetirement(file: file)
    let worker = SpeechWorker(timeout: 5)
    do {
        // 首次启动前、已有进程的两次请求之间，都可能挂起在 UI 进度回调。
        for stage in ["分析音频", "正在识别"] {
            let pause = SubtitleSpeechPause()
            let old = Task {
                try await worker.transcribe(file: file, prompt: "shutdown-" + stage) { progress in
                    if progress.hasPrefix(stage) { await pause.hold() }
                }
            }
            do {
                try await pause.waitUntilHeld()
                await worker.shutdown()
                let next = Task { try await worker.recognizeOnly(file: file, prompt: "after-" + stage) }
                defer { next.cancel() }
                await pause.release()
                do {
                    _ = try await old.value
                    throw NSError(domain: "Shutdown allowed an old request to restart", code: 1)
                } catch is CancellationError { }
                try check(try await next.value.hasSuffix(":after-" + stage), "关闭后提交的新请求应等待旧请求释放锁，并正常完成")
            } catch {
                old.cancel()
                await pause.release()
                _ = try? await old.value
                throw error
            }
        }

        let live = Task { try await worker.recognizeOnly(file: file, prompt: "live-hold") }
        defer { live.cancel() }
        let livePID = try await waitForSpeechFixture(folder.appendingPathComponent("live-hold.started"))
        let waitingSubtitle = Task { try await worker.recognizeSubtitles(file: file, prompt: "waiting-subtitle") }
        defer { waitingSubtitle.cancel() }
        try await Task.sleep(nanoseconds: 100_000_000)
        waitingSubtitle.cancel()
        do {
            _ = try await waitingSubtitle.value
            throw NSError(domain: "Waiting subtitle cancellation was ignored", code: 1)
        } catch is CancellationError { }
        try check(kill(Int32(livePID)!, 0) == 0, "取消等待中的字幕不能终止直播的识别进程")
        try Data().write(to: folder.appendingPathComponent("live-hold.release"))
        try check(try await live.value == livePID + ":live-hold", "字幕取消不能丢掉直播的识别结果")
        let cues = try await worker.recognizeSubtitles(file: file, prompt: "subtitles-after-live")
        try check(cues.count == 1 && cues[0].text == livePID + ":subtitles-after-live",
                  "字幕应串行复用直播的健康进程，并保留字幕响应")

        let subtitle = Task { try await worker.recognizeSubtitles(file: file, prompt: "subtitle-hold") }
        defer { subtitle.cancel() }
        let subtitlePID = try await waitForSpeechFixture(folder.appendingPathComponent("subtitle-hold.started"))
        let followingLive = Task { try await worker.recognizeOnly(file: file, prompt: "live-after-subtitle") }
        defer { followingLive.cancel() }
        subtitle.cancel()
        do {
            _ = try await subtitle.value
            throw NSError(domain: "Active subtitle cancellation was ignored", code: 1)
        } catch is CancellationError { }
        let resumed = try await followingLive.value
        try check(resumed.hasSuffix(":live-after-subtitle") && !resumed.hasPrefix(subtitlePID + ":"),
                  "取消正在识别的字幕应回收该进程，排队中的直播应在新进程继续")
        try check(kill(Int32(subtitlePID)!, 0) != 0, "取消字幕后不能残留持有模型的工作进程")
        let resumedPID = String(resumed.prefix { $0 != ":" })
        await worker.handleMemoryPressure(for: folder.appendingPathComponent("expired-session"))
        try check(kill(Int32(resumedPID)!, 0) == 0, "旧会话的内存压力事件不能回收新进程")
        await worker.handleMemoryPressure()
        try await waitForSpeechExit(resumedPID)
    } catch {
        await worker.shutdown()
        throw error
    }
    await worker.shutdown()
    let independentFolder = folder.appendingPathComponent("independent-subtitles")
    try FileManager.default.createDirectory(at: independentFolder, withIntermediateDirectories: true)
    let shared = SpeechWorker.shared
    let independent = Task {
        try await shared.recognizeSubtitles(file: independentFolder.appendingPathComponent("source"), prompt: "subtitle-hold")
    }
    defer { independent.cancel() }
    do {
        let pid = try await waitForSpeechFixture(independentFolder.appendingPathComponent("subtitle-hold.started"))
        let pipeline = LivePipeline(directory: independentFolder, configuration: LiveConfiguration())
        await pipeline.stop()
        try check(kill(Int32(pid)!, 0) == 0, "关闭本地 HTTP 服务不能终止独立字幕任务")
        try Data().write(to: independentFolder.appendingPathComponent("subtitle-hold.release"))
        let result = try await independent.value
        try check(result.first?.text == pid + ":subtitle-hold", "停止直播后本地字幕仍应正常返回")
    } catch {
        independent.cancel()
        await shared.shutdown()
        _ = try? await independent.value
        throw error
    }
    await shared.shutdown()
}

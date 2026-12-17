import Foundation

private actor SubtitleStreamingRecorder {
    private(set) var snapshots = [[SpeechSubtitleCue]]()
    private var continuation: CheckedContinuation<Void, Never>?
    private var held = false

    func record(_ cues: [SpeechSubtitleCue], hold: Bool = false) async {
        snapshots.append(cues)
        if hold {
            await withCheckedContinuation {
                continuation = $0
                held = true
            }
        }
    }

    func wait(count: Int, holding: Bool = false) async throws {
        for _ in 0..<250 {
            if snapshots.count >= count, !holding || held { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw NSError(domain: "Subtitle snapshot did not arrive before final output", code: 1)
    }

    func release() {
        continuation?.resume()
        continuation = nil
        held = false
    }
}

private func waitForSubtitleStreamingFile(_ file: URL) async throws {
    for _ in 0..<250 {
        if FileManager.default.fileExists(atPath: file.path) { return }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    throw NSError(domain: "Subtitle streaming fixture timed out: " + file.lastPathComponent, code: 1)
}

/// 接入 runner 的 SpeechWorker.execute 注入闭包开头；返回 nil 时沿用原 fixture。
func handleSubtitleStreamingFixture(_ request: SpeechWorker.Input) async throws -> SpeechWorker.Output? {
    guard request.prompt.hasPrefix("streaming-") else { return nil }
    let folder = request.file.deletingLastPathComponent()
    func marker(_ suffix: String) -> URL {
        folder.appendingPathComponent(request.prompt + suffix)
    }
    try JSONEncoder().encode(request).write(to: marker(".request.json"), options: .atomic)
    if request.operation != .subtitles {
        guard request.progress == nil, request.requestID == nil else {
            throw NSError(domain: "Ordinary recognition unexpectedly enabled subtitle progress", code: 1)
        }
        return SpeechWorker.Output(text: "ordinary")
    }
    guard let progress = request.progress, let requestID = request.requestID else {
        throw NSError(domain: "Subtitle streaming request identity is missing", code: 1)
    }
    func publish(_ revision: UInt64, _ cues: [SpeechSubtitleCue], identity: String? = nil) throws {
        try JSONEncoder().encode(SpeechWorker.Partial(requestID: identity ?? requestID, revision: revision, cues: cues))
            .write(to: progress, options: .atomic)
    }
    let first = [SpeechSubtitleCue(start: 0.1, end: 0.8, text: "临时第一句")]
    if request.prompt == "streaming-success" {
        try publish(99, [SpeechSubtitleCue(start: 0, end: 1, text: "其他请求")], identity: "previous-request")
        try await Task.sleep(nanoseconds: 150_000_000)
    }
    try publish(1, first)
    try await waitForSubtitleStreamingFile(marker(".advance"))
    if request.prompt == "streaming-error" {
        throw NSError(domain: "streaming-recognition-failed", code: 1)
    }
    if request.prompt == "streaming-success" {
        // 同一 revision 即使内容改变也不能再发；回退 revision 和其他请求也必须丢弃。
        try publish(1, [SpeechSubtitleCue(start: 0, end: 1, text: "重复修订")])
        try await Task.sleep(nanoseconds: 150_000_000)
        try publish(0, [SpeechSubtitleCue(start: 0, end: 1, text: "回退修订")])
        try await Task.sleep(nanoseconds: 150_000_000)
        try publish(99, [SpeechSubtitleCue(start: 0, end: 1, text: "其他请求")], identity: "previous-request")
        try await Task.sleep(nanoseconds: 150_000_000)
        try publish(2, [SpeechSubtitleCue(start: 0.2, end: 0.9, text: "修订第一句"),
                        SpeechSubtitleCue(start: 1.4, end: 2, text: "临时第二句")])
        try await waitForSubtitleStreamingFile(marker(".finish"))
    }
    return SpeechWorker.Output(cues: [SpeechSubtitleCue(start: 0.2, end: 0.9, text: "最终第一句"),
                                     SpeechSubtitleCue(start: 1.4, end: 2.1, text: "最终第二句")])
}

/// 依赖测试 runner 作为子进程，检查进度在最终响应前到达以及取消/重入隔离。
func checkSubtitleStreaming(directory: URL) async throws {
    let folder = directory.appendingPathComponent("subtitle-streaming-checks")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appendingPathComponent("source")
    func marker(_ prompt: String, _ suffix: String) -> URL {
        folder.appendingPathComponent(prompt + suffix)
    }
    func request(_ prompt: String) throws -> SpeechWorker.Input {
        try JSONDecoder().decode(SpeechWorker.Input.self, from: Data(contentsOf: marker(prompt, ".request.json")))
    }
    func signal(_ prompt: String, _ suffix: String) throws {
        try Data().write(to: marker(prompt, suffix), options: .atomic)
    }
    let worker = SpeechWorker(timeout: 5)
    do {
        let recorder = SubtitleStreamingRecorder()
        let streaming = Task {
            try await worker.recognizeSubtitles(file: file, prompt: "streaming-success") {
                await recorder.record($0)
            }
        }
        do {
            try await recorder.wait(count: 1)
            let first = await recorder.snapshots
            try check(first.count == 1 && first[0].map(\.text) == ["临时第一句"],
                      "不同请求身份的进度必须忽略，真实临时字幕应在最终结果前到达")
            try signal("streaming-success", ".advance")
            try await recorder.wait(count: 2)
            let partials = await recorder.snapshots
            try check(partials.count == 2 && partials[1].map(\.text) == ["修订第一句", "临时第二句"],
                      "只发布新快照，增量必须包含完整字幕并允许前句修订")
            try check(partials[1][0].start == 0.2 && partials[1][1].end == 2,
                      "临时快照应保留引擎相对时间")
            try signal("streaming-success", ".finish")
            let final = try await streaming.value
            try check(final.map(\.text) == ["最终第一句", "最终第二句"] && final[1].end == 2.1,
                      "最终响应必须覆盖临时快照中的正文与时间")
            let completed = try request("streaming-success")
            try check(completed.progress != nil && !FileManager.default.fileExists(atPath: completed.progress!.path),
                      "正常完成后应移除临时字幕文件")
            try check(try await worker.recognizeOnly(file: file, prompt: "streaming-ordinary") == "ordinary",
                      "普通识别仍使用原有协议")
            let legacy = SpeechWorker.Input(file: file, prompt: "legacy")
            let decoded = try JSONDecoder().decode(SpeechWorker.Input.self, from: JSONEncoder().encode(legacy))
            try check(decoded.progress == nil && decoded.requestID == nil,
                      "缺少可选进度字段的旧请求应继续兼容")
        } catch {
            streaming.cancel()
            await worker.shutdown()
            _ = try? await streaming.value
            throw error
        }

        let errors = SubtitleStreamingRecorder()
        let failed = Task {
            try await worker.recognizeSubtitles(file: file, prompt: "streaming-error") {
                await errors.record($0)
            }
        }
        do {
            try await errors.wait(count: 1)
            try signal("streaming-error", ".advance")
            do {
                _ = try await failed.value
                throw NSError(domain: "Partial subtitles hid final recognition failure", code: 1)
            } catch let error as APIRequestError {
                try check(error.localizedDescription.contains("streaming-recognition-failed"),
                          "已有临时字幕不能把最终错误变成成功")
            }
            let failedInput = try request("streaming-error")
            try check(!FileManager.default.fileExists(atPath: failedInput.progress!.path),
                      "最终错误后也应清理临时文件")
        } catch {
            failed.cancel()
            await worker.shutdown()
            _ = try? await failed.value
            throw error
        }

        for shutdown in [false, true] {
            let prompt = shutdown ? "streaming-shutdown" : "streaming-cancel"
            let paused = SubtitleStreamingRecorder()
            let old = Task {
                try await worker.recognizeSubtitles(file: file, prompt: prompt) {
                    await paused.record($0, hold: true)
                }
            }
            do {
                try await paused.wait(count: 1, holding: true)
                let oldInput = try request(prompt)
                if shutdown { await worker.shutdown() } else { old.cancel() }
                let following = Task {
                    try await worker.recognizeOnly(file: file, prompt: "streaming-next-" + prompt)
                }
                defer { following.cancel() }
                await paused.release()
                do {
                    _ = try await old.value
                    throw NSError(domain: "Suspended subtitle callback revived an invalid request", code: 1)
                } catch is CancellationError { }
                try check(try await following.value == "ordinary",
                          "关闭或取消回调后，新请求应等待旧请求释放串行锁并成功")
                try check(!FileManager.default.fileExists(atPath: oldInput.progress!.deletingLastPathComponent().path),
                          "取消或关闭应回收旧进程目录，不能留下可污染下一任务的进度")
                try check(await paused.snapshots.count == 1, "取消后不能继续发布旧字幕")
            } catch {
                old.cancel()
                await paused.release()
                await worker.shutdown()
                _ = try? await old.value
                throw error
            }
        }
    } catch {
        await worker.shutdown()
        throw error
    }
    await worker.shutdown()

    let timedWorker = SpeechWorker(timeout: 0.5)
    let timeoutRecorder = SubtitleStreamingRecorder()
    do {
        do {
            _ = try await timedWorker.recognizeSubtitles(file: file, prompt: "streaming-timeout") {
                await timeoutRecorder.record($0)
            }
            throw NSError(domain: "Streaming progress disabled the request deadline", code: 1)
        } catch let error as APIRequestError {
            try check(error.localizedDescription.contains("超时"), "临时进度不能延长识别硬期限")
        }
        try check(await timeoutRecorder.snapshots.count == 1, "超时前应已经发布临时字幕")
        let timedInput = try request("streaming-timeout")
        try check(!FileManager.default.fileExists(atPath: timedInput.progress!.deletingLastPathComponent().path),
                  "超时后应回收子进程及其临时字幕目录")
    } catch {
        await timedWorker.shutdown()
        throw error
    }
    await timedWorker.shutdown()
}

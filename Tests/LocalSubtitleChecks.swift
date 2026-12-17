import Foundation

/// 验证中断不会丢掉已完成字幕，静音不压缩原始时间轴，缓存不能跨识别配置复用。
func checkLocalSubtitles(directory: URL) async throws {
    let folder = directory.appendingPathComponent("subtitle-checks")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let parts = [
        SpeechChunks.Part(index: 0, file: folder.appendingPathComponent("first.caf"), start: 0, duration: 240, silent: false),
        SpeechChunks.Part(index: 1, file: folder.appendingPathComponent("silent.caf"), start: 240, duration: 240, silent: true),
        SpeechChunks.Part(index: 2, file: folder.appendingPathComponent("last.caf"), start: 480, duration: 120, silent: false)
    ]
    let plan = SpeechChunks.Plan(key: "checks", directory: folder, parts: parts)
    let calls = SubtitleCallLog()
    do {
        _ = try await SubtitleRecognition.recognize(plan: plan, profile: "engine-a", onProgress: { _ in }) { file, _ in
            await calls.append(file.lastPathComponent)
            if file == parts[2].file { throw CancellationError() }
            return [SpeechSubtitleCue(start: 1.25, end: 3.5, text: "第一句话。")]
        }
        throw NSError(domain: "Expected subtitle cancellation", code: 1)
    } catch is CancellationError { }
    try check(await calls.values() == ["first.caf", "last.caf"], "静音片段不能触发识别")
    await calls.reset()
    let resumed = try await SubtitleRecognition.recognize(plan: plan, profile: "engine-a", onProgress: { _ in }) { file, _ in
        await calls.append(file.lastPathComponent)
        return [SpeechSubtitleCue(start: 2, end: 4.75, text: "最后一句话。")]
    }
    try check(await calls.values() == ["last.caf"], "中断后必须仅重做未完成分段")
    try check(resumed.count == 2 && resumed[0].text == "第一句话。" && resumed[1].start == 482 && resumed[1].end == 484.75,
              "恢复缓存必须保留前段文本，并按原始时间偏移，不能扣除静音")
    try check(LocalSubtitles.srt(resumed) == "1\n00:00:01,250 --> 00:00:03,500\n第一句话。\n\n2\n00:08:02,000 --> 00:08:04,750\n最后一句话。\n",
              "SRT 应使用真实分句时间并保持空行分隔")
    let rebuiltFolder = folder.appendingPathComponent("audio-rebuilt")
    try FileManager.default.createDirectory(at: rebuiltFolder, withIntermediateDirectories: true)
    let rebuilt = SpeechChunks.Plan(key: plan.key, directory: folder, parts: [
        SpeechChunks.Part(index: 0, file: rebuiltFolder.appendingPathComponent("first.caf"), start: 0, duration: 180, silent: false),
        SpeechChunks.Part(index: 1, file: rebuiltFolder.appendingPathComponent("silent.caf"), start: 180, duration: 180, silent: true),
        SpeechChunks.Part(index: 2, file: rebuiltFolder.appendingPathComponent("last.caf"), start: 360, duration: 120, silent: false)
    ])
    await calls.reset()
    let regenerated = try await SubtitleRecognition.recognize(plan: rebuilt, profile: "engine-a", onProgress: { _ in }) { file, _ in
        await calls.append(file.lastPathComponent)
        return [SpeechSubtitleCue(start: 1, end: 2, text: "重新识别的内容。")]
    }
    try check(await calls.values() == ["first.caf", "last.caf"] && regenerated[0].text == "重新识别的内容。" && regenerated[1].start == 361,
              "损坏音频缓存重建后，不能按旧段序号复用旧字幕或时间偏移")
    await calls.reset()
    _ = try await SubtitleRecognition.recognize(plan: plan, profile: "engine-b", onProgress: { _ in }) { file, _ in
        await calls.append(file.lastPathComponent)
        return [] // 引擎确认无语音是有效结果，下一次不能反复识别。
    }
    try check(await calls.values() == ["first.caf", "last.caf"], "更改模型或提示必须重新识别")
    let empty = try await SubtitleRecognition.recognize(plan: plan, profile: "engine-b", onProgress: { _ in }) { _, _ in
        throw NSError(domain: "Cached empty result was reprocessed", code: 1)
    }
    try check(empty.isEmpty, "无语音结果应缓存，不能混入其他配置的字幕")
    do {
        _ = try await SubtitleRecognition.recognize(plan: plan, profile: "invalid-time", onProgress: { _ in }) { _, _ in
            [SpeechSubtitleCue(start: 5, end: 4, text: "错误时间")]
        }
        throw NSError(domain: "Invalid timestamp accepted", code: 1)
    } catch is APIRequestError { }
    let longCue = SpeechSubtitleCue(start: 3599.9996, end: 3601.25, text: "跨小时\n\n字幕")
    try check(LocalSubtitles.srt([longCue]) == "1\n01:00:00,000 --> 01:00:01,250\n跨小时 字幕\n",
              "毫秒进位不能破坏长视频时间戳，正文空行不能产生伪字幕块")
    let splitWords = [
        SpeechSubtitleCue(start: 0, end: 1, text: "时间范"),
        SpeechSubtitleCue(start: 1, end: 2, text: "围：Swift"),
        SpeechSubtitleCue(start: 2, end: 3, text: "UI sub"),
        SpeechSubtitleCue(start: 3, end: 4, text: "titles，重复重复。")
    ]
    try check(LocalSubtitles.plainText(splitWords) == "时间范围：SwiftUI subtitles，重复重复。",
              "TXT 和复制正文应重连字幕长度边界切开的词，保留英文空格与原话重复")
    try await checkConcurrentSubtitles(directory: folder)
    try await checkCancelledSubtitles(directory: folder)
    try await checkFailedSubtitles(directory: folder)
    try await checkSubtitleWorkerPool(directory: folder)
}

private actor SubtitleCallLog {
    private var files = [String]()
    func append(_ file: String) { files.append(file) }
    func values() -> [String] { files }
    func reset() { files.removeAll() }
}

private actor SubtitleSignal {
    private var signalled = false
    private var waiters = [CheckedContinuation<Void, Never>]()

    func wait() async {
        if signalled { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func signal() {
        signalled = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private actor SubtitleConcurrencyProbe {
    private var active = 0
    private var maximum = 0
    private var callbacks = 0
    private var maximumCallbacks = 0
    private var updates = [SubtitleUpdate]()
    private var preview = [Int: [SpeechSubtitleCue]]()
    private var latePartial: (@Sendable ([SpeechSubtitleCue]) async -> Void)?

    func begin() -> Int {
        active += 1
        maximum = max(maximum, active)
        return active
    }

    func end() { active -= 1 }
    func maximumActive() -> Int { maximum }
    func maximumUpdating() -> Int { maximumCallbacks }
    func recorded() -> [SubtitleUpdate] { updates }
    func previewCues() -> [SpeechSubtitleCue] { preview.keys.sorted().flatMap { preview[$0] ?? [] } }

    func remember(_ callback: @escaping @Sendable ([SpeechSubtitleCue]) async -> Void) {
        latePartial = callback
    }

    func sendLatePartial() async {
        await latePartial?([SpeechSubtitleCue(start: 1, end: 2, text: "迟到的临时文本")])
    }

    func record(_ update: SubtitleUpdate) async {
        callbacks += 1
        maximumCallbacks = max(maximumCallbacks, callbacks)
        await Task.yield()
        updates.append(update)
        preview[update.partIndex] = update.cues
        callbacks -= 1
    }
}

private func subtitleCheckPlan(directory: URL, name: String, count: Int) throws -> SpeechChunks.Plan {
    let folder = directory.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return SpeechChunks.Plan(key: name, directory: folder, parts: (0..<count).map {
        SpeechChunks.Part(index: $0, file: folder.appendingPathComponent("\($0).caf"),
                          start: Double($0 * 120), duration: 120, silent: false)
    })
}

private func checkConcurrentSubtitles(directory: URL) async throws {
    let plan = try subtitleCheckPlan(directory: directory, name: "concurrent", count: 5)
    let probe = SubtitleConcurrencyProbe()
    let bothStarted = SubtitleSignal()
    let secondFinal = SubtitleSignal()
    let result = try await SubtitleRecognition.recognize(plan: plan, profile: "parallel", concurrency: 8,
        onProgress: { _ in }, onUpdate: { update in
            await probe.record(update)
            if update.partIndex == 1 && update.isFinal { await secondFinal.signal() }
        }) { file, partial in
            let index = Int(file.deletingPathExtension().lastPathComponent)!
            if await probe.begin() == 2 { await bothStarted.signal() }
            if index == 0 { await secondFinal.wait() }
            if index == 1 {
                await bothStarted.wait()
                await probe.remember(partial)
                await partial([SpeechSubtitleCue(start: 1, end: 2, text: "临时一")])
                await partial([SpeechSubtitleCue(start: 1, end: 2, text: "临时修订"),
                               SpeechSubtitleCue(start: 3, end: 4, text: "临时二")])
            }
            if index == 2 { await probe.sendLatePartial() }
            await Task.yield()
            await probe.end()
            return [SpeechSubtitleCue(start: 2, end: 5, text: "定稿\(index)")]
        }
    let updates = await probe.recorded()
    let second = updates.filter { $0.partIndex == 1 }
    try check(await probe.maximumActive() == 2, "并发请求必须真实重叠，且任意配置不能超过两路")
    try check(await probe.maximumUpdating() == 1, "异步 UI 回调必须串行完成，不能在 await 时重入乱序")
    try check(updates.first(where: \.isFinal)?.partIndex == 1, "后段先完成时应立即发布，不能等待前段")
    try check(second.count == 3 && second.map(\.isFinal) == [false, false, true],
              "每段 partial 是完整快照，final 后不能发布迟到的 partial")
    try check(second[0].cues[0].start == 121 && second[1].cues.count == 2
                && second[2].cues.count == 1 && second[2].cues[0].start == 122,
              "临时和最终字幕必须带原时间偏移，最终修订替换整段临时字幕")
    try check(result.map(\.text) == (0..<5).map { "定稿\($0)" }
                && result.map(\.start) == (0..<5).map { Double($0 * 120 + 2) },
              "乱序完成的最终结果必须按分段序号和原视频时间排序")
    try check(await probe.previewCues().map(\.text) == result.map(\.text), "预览必须替换而不是重复追加分段")
    await probe.sendLatePartial()
    try check(await probe.recorded().count == updates.count, "识别结束后旧回调不能再更新字幕")

    let serial = SubtitleConcurrencyProbe()
    _ = try await SubtitleRecognition.recognize(plan: plan, profile: "serial", onProgress: { _ in }) { _, _ in
        _ = await serial.begin()
        try await Task.sleep(nanoseconds: 1_000_000)
        await serial.end()
        return []
    }
    try check(await serial.maximumActive() == 1, "默认模式只能串行识别")
}

private func checkCancelledSubtitles(directory: URL) async throws {
    let plan = try subtitleCheckPlan(directory: directory, name: "cancelled", count: 2)
    let secondStarted = SubtitleSignal()
    let firstCached = SubtitleSignal()
    let cancelled = SubtitleSignal()
    let probe = SubtitleConcurrencyProbe()
    let task = Task {
        try await SubtitleRecognition.recognize(plan: plan, profile: "cancel", concurrency: 2,
            onProgress: { _ in }, onUpdate: { update in
                await probe.record(update)
                if update.partIndex == 0 && update.isFinal { await firstCached.signal() }
            }) { file, partial in
                if file == plan.parts[0].file {
                    await secondStarted.wait()
                    return [SpeechSubtitleCue(start: 1, end: 2, text: "已缓存定稿")]
                }
                await probe.remember(partial)
                await partial([SpeechSubtitleCue(start: 1, end: 2, text: "不能缓存的临时字幕")])
                await secondStarted.signal()
                do { try await Task.sleep(nanoseconds: 60_000_000_000) }
                catch is CancellationError {
                    await cancelled.signal()
                    // 即使依赖忽略取消并返回结果，协调器也不能把它写入缓存。
                    return [SpeechSubtitleCue(start: 1, end: 2, text: "取消后的无效定稿")]
                }
                throw NSError(domain: "Cancellation did not reach subtitle child", code: 1)
            }
    }
    await firstCached.wait()
    task.cancel()
    do {
        _ = try await task.value
        throw NSError(domain: "Cancelled subtitle task succeeded", code: 1)
    } catch is CancellationError { }
    await cancelled.wait()
    let oldUpdates = await probe.recorded().count
    await probe.sendLatePartial()
    try check(await probe.recorded().count == oldUpdates, "取消后必须隔离旧回调")
    let calls = SubtitleCallLog()
    let resumed = try await SubtitleRecognition.recognize(plan: plan, profile: "cancel", concurrency: 2,
        onProgress: { _ in }) { file, _ in
            await calls.append(file.lastPathComponent)
            return [SpeechSubtitleCue(start: 3, end: 4, text: "续跑定稿")]
        }
    try check(await calls.values() == ["1.caf"], "并发取消必须保留已完成缓存，仅重做临时或取消的片段")
    try check(resumed.map(\.text) == ["已缓存定稿", "续跑定稿"] && resumed[1].start == 123,
              "续跑必须保留已完成结果，并用最终字幕替换取消前临时内容")
}

private func checkFailedSubtitles(directory: URL) async throws {
    let plan = try subtitleCheckPlan(directory: directory, name: "failed", count: 3)
    let firstStarted = SubtitleSignal()
    let firstCancelled = SubtitleSignal()
    let calls = SubtitleCallLog()
    do {
        _ = try await SubtitleRecognition.recognize(plan: plan, profile: "failure", concurrency: 2,
            onProgress: { _ in }) { file, partial in
                await calls.append(file.lastPathComponent)
                if file == plan.parts[0].file {
                    await partial([SpeechSubtitleCue(start: 1, end: 2, text: "未完成")])
                    await firstStarted.signal()
                    do { try await Task.sleep(nanoseconds: 60_000_000_000) }
                    catch is CancellationError {
                        await firstCancelled.signal()
                        throw CancellationError()
                    }
                }
                await firstStarted.wait()
                throw APIRequestError.internalError("模拟并发分段失败")
            }
        throw NSError(domain: "Failed subtitle task succeeded", code: 1)
    } catch is APIRequestError { }
    await firstCancelled.wait()
    try check(await calls.values().sorted() == ["0.caf", "1.caf"], "失败必须取消运行中的兄弟任务，且不能再启动后续分段")
}

private func waitForSubtitlePoolFixture(_ folder: URL, prompt: String = "subtitle-hold") async throws -> String {
    let marker = folder.appendingPathComponent(prompt + ".started")
    for _ in 0..<200 {
        if let value = try? String(contentsOf: marker) { return value }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    throw NSError(domain: "Subtitle pool fixture did not start", code: 1)
}

/// 使用现有 runner 的文件协议，不加载模型，验证跨调用两槽复用及等待取消。
private func checkSubtitleWorkerPool(directory: URL) async throws {
    let folders = (0..<4).map { directory.appendingPathComponent("pool-\($0)") }
    for folder in folders { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    let primary = SpeechWorker(timeout: 5)
    let secondary = SpeechWorker(timeout: 5)
    let pool = SubtitleWorkerPool(primary: primary, secondary: secondary)
    let first = Task {
        try await pool.transcribe(file: folders[0].appendingPathComponent("source"), prompt: "subtitle-hold", onPartial: { _ in })
    }
    var pending = [first]
    do {
        let firstPID = try await waitForSubtitlePoolFixture(folders[0])
        let second = Task {
            try await pool.transcribe(file: folders[1].appendingPathComponent("source"), prompt: "subtitle-hold", onPartial: { _ in })
        }
        pending.append(second)
        let secondPID = try await waitForSubtitlePoolFixture(folders[1])
        try check(firstPID != secondPID, "双路必须使用两个独立的常驻工作进程")
        let waiting = Task {
            try await pool.transcribe(file: folders[2].appendingPathComponent("source"), prompt: "subtitle-hold", onPartial: { _ in })
        }
        pending.append(waiting)
        try await Task.sleep(nanoseconds: 100_000_000)
        waiting.cancel()
        do {
            _ = try await waiting.value
            throw NSError(domain: "Pool wait cancellation ignored", code: 1)
        } catch is CancellationError { }
        try check(!FileManager.default.fileExists(atPath: folders[2].appendingPathComponent("subtitle-hold.started").path),
                  "两槽占用时第三个调用只能等待，取消等待不能启动新的工作进程")
        try Data().write(to: folders[0].appendingPathComponent("subtitle-hold.release"))
        try check(try await first.value.first?.text == firstPID + ":subtitle-hold", "取消排队请求不能影响运行中的主 worker")
        let reused = try await pool.transcribe(file: folders[0].appendingPathComponent("source"),
                                               prompt: "pool-reused", onPartial: { _ in })
        try check(reused.first?.text == firstPID + ":pool-reused", "释放的槽必须复用原进程而不是重新加载模型")
        let heldPrimary = Task {
            try await pool.transcribe(file: folders[0].appendingPathComponent("source"), prompt: "live-hold", onPartial: { _ in })
        }
        pending.append(heldPrimary)
        _ = try await waitForSubtitlePoolFixture(folders[0], prompt: "live-hold")
        let shutdownWaiter = Task {
            try await pool.transcribe(file: folders[3].appendingPathComponent("source"), prompt: "subtitle-hold", onPartial: { _ in })
        }
        pending.append(shutdownWaiter)
        try await Task.sleep(nanoseconds: 100_000_000)
        await pool.shutdown()
        for task in [second, shutdownWaiter] {
            do {
                _ = try await task.value
                throw NSError(domain: "Pool shutdown left request alive", code: 1)
            } catch is CancellationError { }
        }
        try check(!FileManager.default.fileExists(atPath: folders[3].appendingPathComponent("subtitle-hold.started").path),
                  "关闭必须使等待请求失效，不能在 worker 释放后启动旧请求")
        try Data().write(to: folders[0].appendingPathComponent("live-hold.release"))
        do {
            _ = try await heldPrimary.value
            throw NSError(domain: "Pool shutdown accepted an old primary result", code: 1)
        } catch is CancellationError { }
        do {
            _ = try await pool.transcribe(file: folders[0].appendingPathComponent("source"), prompt: "after-shutdown", onPartial: { _ in })
            throw NSError(domain: "Closed pool accepted a new request", code: 1)
        } catch is CancellationError { }
    } catch {
        for task in pending { task.cancel() }
        await pool.shutdown()
        await primary.shutdown()
        for task in pending { _ = try? await task.value }
        throw error
    }
    await primary.shutdown()
}

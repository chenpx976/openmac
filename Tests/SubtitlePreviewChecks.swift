import Foundation
import AppKit
import AVFoundation

private actor SubtitlePreviewControl {
    private var phase = 0
    private var released = 0

    func reach(_ value: Int) { phase = value }
    func release(_ value: Int) { released = value }

    func wait(for value: Int, release: Bool = false) async throws {
        for _ in 0..<200 {
            try Task.checkCancellation()
            if (release ? released : phase) >= value { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw NSError(domain: "Subtitle preview synchronization timed out", code: 1)
    }
}

@MainActor
func checkSubtitlePreview(directory: URL) async throws {
    let control = SubtitlePreviewControl()
    let first = SpeechSubtitleCue(start: 1, end: 2, text: "前段完成。")
    let second = SpeechSubtitleCue(start: 241, end: 242, text: "后段完成。")
    let model = LocalSubtitlesModel(historyRoot: directory) { _, concurrency, _, update in
        try check(concurrency == 2, "预览任务应使用用户选择的并发数")
        await update(SubtitleUpdate(partIndex: 1, cues: [SpeechSubtitleCue(start: 241, end: 242, text: "后段临时")], isFinal: false))
        await control.reach(1)
        try await control.wait(for: 1, release: true)
        await update(SubtitleUpdate(partIndex: 0, cues: [first], isFinal: true))
        await update(SubtitleUpdate(partIndex: 1, cues: [SpeechSubtitleCue(start: 241, end: 242, text: "后段修订")], isFinal: false))
        await control.reach(2)
        try await control.wait(for: 2, release: true)
        return [first, second]
    }
    model.concurrency = 2
    model.start(file: directory.appendingPathComponent("preview.mp3"))
    defer { model.cancel() }
    do {
        try await control.wait(for: 1)
        try check(model.running && model.text == "后段临时" && model.cues.isEmpty,
                  "识别结束前应显示临时字幕，但临时结果不能作为已完成字幕导出")
        await control.release(1)
        try await control.wait(for: 2)
        try check(model.text == "前段完成。后段修订" && model.cues.count == 1 && model.cues[0].text == first.text,
                  "乱序片段应按时间显示，同一片段修订必须替换而非重复追加")
        try check(model.previewText.contains("00:04:01,000 · 识别中") && model.previewText.contains("00:00:01,000 · 已完成"),
                  "乱序增量预览应明确时间位置和临时状态")
        model.cancel()
        for _ in 0..<200 {
            if !model.running { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try check(!model.running && !model.isComplete && model.text == first.text && model.cues.count == 1,
                  "取消后必须移除临时识别，只保留已完成字幕供部分导出")
    } catch {
        model.cancel()
        await control.release(2)
        throw error
    }

    let completed = LocalSubtitlesModel(historyRoot: directory) { _, _, _, update in
        await update(SubtitleUpdate(partIndex: 0, cues: [SpeechSubtitleCue(start: 1, end: 2, text: "临时旧内容")], isFinal: false))
        await update(SubtitleUpdate(partIndex: 0, cues: [first], isFinal: true))
        return [first]
    }
    completed.start(file: directory.appendingPathComponent("completed.mp4"))
    defer { completed.cancel() }
    for _ in 0..<200 {
        if !completed.running { break }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    try check(!completed.running && completed.isComplete && completed.text == first.text && completed.previewText == first.text,
              "完成后必须使用最终文本，清除临时状态与旧快照")
    try await checkSubtitleBatch(directory: directory)
    try await checkCachedSubtitleTiming(directory: directory)
    try checkSubtitleHistoryAndLongPreview(directory: directory)
}

private actor BatchProbe {
    var files = [URL]()
    var previousUpdate: (@Sendable (SubtitleUpdate) async -> Void)?

    func record(_ file: URL, update: @escaping @Sendable (SubtitleUpdate) async -> Void) {
        files.append(file)
        if previousUpdate == nil { previousUpdate = update }
    }
}

@MainActor
private func checkSubtitleBatch(directory: URL) async throws {
    let root = directory.appendingPathComponent("batch")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let files = ["A.MP3", "B.mp4", "C.mp3"].map { root.appendingPathComponent($0) }
    for file in files { try Data().write(to: file) }
    // 使用真实准备流程，模拟识别失败与取消，验证两条退出路径都归还缓存锁。
    let audio = root.appendingPathComponent("lease.caf")
    do {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000)!
        buffer.frameLength = buffer.frameCapacity
        buffer.floatChannelData![0].initialize(repeating: 0.1, count: Int(buffer.frameLength))
        let writer = try AVAudioFile(forWriting: audio, settings: format.settings)
        try writer.write(from: buffer)
    }
    let plan = try await SubtitleMedia.prepare(file: audio, root: root)
    let probe = BatchProbe()
    let control = SubtitlePreviewControl()
    let cue = SpeechSubtitleCue(start: 1, end: 2, text: "当前字幕")
    let model = LocalSubtitlesModel(historyRoot: root) { file, concurrency, progress, update in
        try check(concurrency == 1, "批量识别应保留单路设置")
        await probe.record(file, update: update)
        if file == files[0] { return [cue] }
        if file == files[1] {
            return try await LocalSubtitles.withPreparedMedia(file: audio, root: root) { _ in
                throw APIRequestError.badRequest("坏音轨")
            }
        }
        try SubtitleMedia.CacheLease(directory: plan.directory).acquireForMaintenance()
        await progress(.prepared([
            SpeechChunks.Part(index: 0, file: file, start: 0, duration: 60, silent: false),
            SpeechChunks.Part(index: 1, file: file, start: 60, duration: 20, silent: true),
            SpeechChunks.Part(index: 2, file: file, start: 80, duration: 20, silent: false)
        ]))
        await update(SubtitleUpdate(partIndex: 2, cues: [], isFinal: true))
        await update(SubtitleUpdate(partIndex: 1, cues: [], isFinal: true))
        await progress(.recognizing(0))
        let partial = SubtitleUpdate(partIndex: 0, cues: [
            SpeechSubtitleCue(start: 1, end: 10, text: "当前临时")
        ], isFinal: false)
        await update(partial)
        await update(partial)
        await probe.previousUpdate?(SubtitleUpdate(partIndex: 0, cues: [cue], isFinal: true))
        await control.reach(1)
        try await control.wait(for: 1, release: true)
        return [cue]
    }
    defer { model.cancel() }
    try check(!model.importDroppedFiles([root]), "不能导入文件夹")
    try check(model.importDroppedFiles(files + [root]), "混合批次应接受其中的有效文件")
    try await control.wait(for: 1)
    try check(await probe.files == files && model.queue.map(\.state) == [.completed, .failed, .processing, .failed],
              "按序处理，失败或非法项目不影响其他文件")
    try check(model.queue[1].error?.contains("坏音轨") == true && model.text == "当前临时",
              "保留失败原因，拒绝前一文件的迟到回调")
    try check(!model.importDroppedFiles(files), "运行期间不得替换队列")
    guard let timing = model.timing, let started = timing.recognitionStarted else {
        throw NSError(domain: "缺少批量字幕计时", code: 1)
    }
    try check(timing.fraction == 0.5 && abs((timing.remaining(at: started + 20) ?? 0) - 100) < 0.001,
              "静音和缓存仅推进覆盖率。实际识别 10 秒音频用时 20 秒，剩余 50 秒音频应估算为 100 秒")
    await control.release(1)
    for _ in 0..<200 where model.running { try await Task.sleep(nanoseconds: 10_000_000) }
    try check(!model.running && model.queue[2].state == .completed && model.timing?.fraction == 1 &&
              model.timing?.finished != nil && model.text == cue.text, "完成后停止计时并显示最终结果")

    try check(model.importDroppedFiles(files), "完成后可开启新队列")
    model.cancel()
    try check(model.fileName.isEmpty && model.text.isEmpty && model.cues.isEmpty && model.previewText.isEmpty &&
              !model.isComplete && model.timing == nil, "启动后立即取消不能保留上批预览或导出状态")
    for _ in 0..<200 where model.running { try await Task.sleep(nanoseconds: 10_000_000) }
    try check(await probe.files == files && !model.running && model.queue.allSatisfy { $0.state == .cancelled },
              "同轮取消不应调用处理器")

    let cancelled = LocalSubtitlesModel(historyRoot: root) { _, _, _, update in
        try await LocalSubtitles.withPreparedMedia(file: audio, root: root) { _ in
            await update(SubtitleUpdate(partIndex: 0, cues: [cue], isFinal: true))
            await control.reach(2)
            try await control.wait(for: 2, release: true)
            return []
        }
    }
    defer { cancelled.cancel() }
    try check(cancelled.importDroppedFiles(files), "可批量拖入")
    try await control.wait(for: 2)
    let maintenance = try SubtitleMedia.CacheLease(directory: plan.directory)
    try check((try? maintenance.acquireForMaintenance()) == nil, "识别期间应拒绝缓存清理")
    cancelled.cancel()
    for _ in 0..<200 where cancelled.running { try await Task.sleep(nanoseconds: 10_000_000) }
    try maintenance.acquireForMaintenance()
    try check(!cancelled.running && cancelled.queue.map(\.state) == [.cancelled, .cancelled, .cancelled] &&
              cancelled.text == cue.text && !cancelled.isComplete, "取消应停止后续文件并保留当前部分导出")
}

@MainActor
private func checkCachedSubtitleTiming(directory: URL) async throws {
    let root = directory.appendingPathComponent("cached-timing")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let parts = [
        SpeechChunks.Part(index: 0, file: root.appendingPathComponent("0.caf"), start: 0, duration: 89, silent: false),
        SpeechChunks.Part(index: 1, file: root.appendingPathComponent("1.caf"), start: 89, duration: 10, silent: true),
        SpeechChunks.Part(index: 2, file: root.appendingPathComponent("2.caf"), start: 99, duration: 1, silent: false)
    ]
    let seed = SpeechChunks.Plan(key: "timing", directory: root, parts: [parts[0]])
    _ = try await SubtitleRecognition.recognize(plan: seed, profile: "timing", onProgress: { _ in }) { _, _ in [] }
    let plan = SpeechChunks.Plan(key: seed.key, directory: root, parts: parts)
    let control = SubtitlePreviewControl()
    let model = LocalSubtitlesModel(historyRoot: root) { _, _, progress, update in
        await progress(.prepared(parts))
        return try await SubtitleRecognition.recognize(plan: plan, profile: "timing", onProgress: { _ in },
            onRecognitionStart: { await progress(.recognizing($0)) }, onUpdate: update) { file, _ in
                try check(file == parts[2].file, "只应识别未命中缓存的非静音片段")
                await control.reach(1)
                try await control.wait(for: 1, release: true)
                return []
            }
    }
    defer { model.cancel() }
    model.start(file: root.appendingPathComponent("cached.mp3"))
    try await control.wait(for: 1)
    guard let timing = model.timing, let started = timing.recognitionStarted else {
        throw NSError(domain: "未收到实际识别开始回调", code: 1)
    }
    try check(timing.fraction == 0.99 && timing.remaining(at: started + 10) == nil,
              "缓存与静音覆盖 99% 但仍在等待引擎时，预计剩余时间必须显示估算中")
    await control.release(1)
    for _ in 0..<200 where model.running { try await Task.sleep(nanoseconds: 10_000_000) }
    try check(model.isComplete, "续跑最后一段应能完成")
}

@MainActor
private func checkSubtitleHistoryAndLongPreview(directory: URL) throws {
    let root = directory.appendingPathComponent("history-fixture")
    let folder = root.appendingPathComponent("media")
    let audio = folder.appendingPathComponent("audio-generation")
    try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
    let parts = (0..<3).map { index in
        SpeechChunks.Part(index: index, file: audio.appendingPathComponent("\(index).caf"),
                          start: Double(index * 240), duration: 240, silent: false)
    }
    let plan = SpeechChunks.Plan(key: "history-media", directory: folder, parts: parts)
    try JSONEncoder().encode(plan).write(to: folder.appendingPathComponent("plan.json"))
    let cue = SpeechSubtitleCue(start: 1, end: 2, text: "已保存字幕。")
    for index in [0, 2] {
        try JSONEncoder().encode([cue]).write(to: audio.appendingPathComponent("subtitles-profileA-\(index).json"))
    }
    try Data("损坏的缓存".utf8).write(to: audio.appendingPathComponent("subtitles-profileA-1.json"))
    try JSONEncoder().encode([cue]).write(to: audio.appendingPathComponent("subtitles-profileB-0.json"))
    let legacy = try SubtitleHistory.entries(root: root)
    try check(legacy.count == 2, "不同识别配置应保留为独立历史记录")
    let partial = legacy.first { $0.id.hasSuffix("profileA") }!
    try check(partial.completedParts == 2 && partial.totalParts == 3 && partial.cues.map(\.start) == [1, 481],
              "历史应恢复时间偏移并跳过损坏缓存，保留未完成任务的有效字幕")
    try check(partial.name.hasPrefix("历史音视频"), "无文件名的旧缓存也必须可访问")
    try JSONEncoder().encode("课程.mp4").write(to: folder.appendingPathComponent("source-name.json"))
    try check(try SubtitleHistory.entries(root: root).allSatisfy { $0.name == "课程.mp4" },
              "新记录应显示原始文件名")
    let model = LocalSubtitlesModel(historyRoot: root)
    model.openHistory(partial)
    try check(!model.isComplete && model.cues.count == 2 && model.text.contains(cue.text),
              "打开部分历史应立即支持复制和部分字幕导出")
    try check(LocalSubtitles.srt(model.cues).contains("00:08:01,000"), "历史 SRT 应保留原始媒体时间")

    let longText = String(repeating: "这是一段较长的字幕，用于验证文本布局与滚动。\n", count: 4000)
    let preview = SubtitleTextPreview(text: longText, followsOutput: true)
    let scroll = preview.makeScrollView()
    scroll.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
    scroll.layoutSubtreeIfNeeded()
    preview.update(scroll)
    let view = scroll.documentView as! NSTextView
    view.layoutManager?.ensureLayout(for: view.textContainer!)
    try check(view.string == longText && view.isSelectable && !view.isEditable,
              "超长字幕必须完整保留并可选中复制")
    try check(view.frame.height > scroll.contentSize.height && view.frame.width <= scroll.contentSize.width + 1,
              "长字幕应纵向扩展并按预览宽度折行")
    view.setSelectedRange(NSRange(location: 10, length: 5))
    SubtitleTextPreview(text: longText + "新增字幕", followsOutput: false).update(scroll)
    try check(view.selectedRange() == NSRange(location: 10, length: 5), "刷新字幕不能破坏用户的文本选择")
}

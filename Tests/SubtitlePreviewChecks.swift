import Foundation
import AppKit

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
    let model = LocalSubtitlesModel { _, concurrency, _, update in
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

    let completed = LocalSubtitlesModel { _, _, _, update in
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
    try checkSubtitleHistoryAndLongPreview(directory: directory)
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
    let model = LocalSubtitlesModel()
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

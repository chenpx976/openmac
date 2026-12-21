import AVFoundation
import Foundation

private actor SubtitleMediaGate {
    private var reached = false
    private var released = false
    private var arrival: CheckedContinuation<Void, Never>?
    private var resume: CheckedContinuation<Void, Never>?

    func pause() async {
        reached = true
        arrival?.resume()
        arrival = nil
        if !released { await withCheckedContinuation { resume = $0 } }
    }

    func waitUntilReached() async {
        if !reached { await withCheckedContinuation { arrival = $0 } }
    }

    func release() {
        released = true
        resume?.resume()
        resume = nil
    }
}

private func writeSubtitleFixture(_ file: URL, rate: Double, frames: Int64,
                                  sample: (Int64) -> Float) throws {
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                               channels: 1, interleaved: false)!
    let audio = try AVAudioFile(forWriting: file, settings: format.settings,
                                commonFormat: .pcmFormatFloat32, interleaved: false)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192)!
    let samples = buffer.floatChannelData![0]
    var first: Int64 = 0
    while first < frames {
        buffer.frameLength = AVAudioFrameCount(min(Int64(buffer.frameCapacity), frames - first))
        for index in 0..<Int(buffer.frameLength) { samples[index] = sample(first + Int64(index)) }
        try audio.write(from: buffer)
        first += Int64(buffer.frameLength)
    }
}

@discardableResult
private func inspectSubtitlePCM(_ plan: SpeechChunks.Plan,
                                sample: (Int64, Float) throws -> Void) throws -> Int64 {
    var position: Int64 = 0
    for (index, part) in plan.parts.enumerated() {
        let audio = try AVAudioFile(forReading: part.file, commonFormat: .pcmFormatFloat32, interleaved: false)
        try check(part.index == index && abs(part.start * 16000 - Double(position)) < 0.01,
                  "分段起点必须连续，不能按解码缓冲块插入或吞掉帧")
        try check(audio.processingFormat.sampleRate == 16000 && audio.processingFormat.channelCount == 1,
                  "媒体准备必须输出 16 kHz 单声道 PCM")
        try check(abs(part.duration * 16000 - Double(audio.length)) < 0.01,
                  "分段时长必须等于 CAF 的真实帧数")
        let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 8192)!
        while audio.framePosition < audio.length {
            try audio.read(into: buffer)
            try check(buffer.frameLength > 0, "分段 CAF 不能提前结束")
            for index in 0..<Int(buffer.frameLength) {
                try sample(position, buffer.floatChannelData![0][index])
                position += 1
            }
        }
    }
    return position
}

private func subtitleCacheEntries(_ directory: URL, prefix: String) throws -> [URL] {
    try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasPrefix(prefix) }
}

/// 使用原生 CAF/QuickTime fixture，覆盖重采样、时间轴间隙、分段连续性和缓存生命周期。
func checkSubtitleMedia(directory: URL) async throws {
    let folder = directory.appendingPathComponent("subtitle-media-checks", isDirectory: true)
    let root = folder.appendingPathComponent("cache", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

    // 44.1 kHz -> 16 kHz 不是整数倍；不能用每块重采样后的帧数推断源 PTS 的间隙。
    let resampled = folder.appendingPathComponent("44100.caf")
    try writeSubtitleFixture(resampled, rate: 44100, frames: 44100 * 3) { frame in
        Float(0.2 * sin(2 * .pi * 440 * Double(frame) / 44100))
    }
    let first = try await SubtitleMedia.prepare(file: resampled, root: root)
    var maximumError = 0.0
    let resampledFrames = try inspectSubtitlePCM(first) { frame, value in
        if frame >= 100 && frame < 47900 {
            maximumError = max(maximumError, abs(Double(value) - 0.2 * sin(2 * .pi * 440 * Double(frame) / 16000)))
        }
    }
    try check(abs(resampledFrames - 48000) <= 1 && maximumError < 0.01,
              "非整数重采样必须保持真实时长和连续相位，不能逐块补静音或重置转换器")
    let cached = try await SubtitleMedia.prepare(file: resampled, root: root)
    try check(cached.parts.map(\.file) == first.parts.map(\.file), "有效媒体缓存必须复用同一代次")

    // 模拟崩溃留下的工作目录；已发布目录可能仍被别的识别任务读取。
    let abandoned = first.directory.appendingPathComponent(".prepare-abandoned", isDirectory: true)
    try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: true)
    try Data([1, 2, 3]).write(to: abandoned.appendingPathComponent("source.caf"))
    _ = try await SubtitleMedia.prepare(file: resampled, root: root)
    try check(!FileManager.default.fileExists(atPath: abandoned.path), "重启准备应清理崩溃遗留的临时 PCM")
    try check(FileManager.default.fileExists(atPath: first.parts[0].file.path), "回收临时目录不能删除已发布音频")

    // 截断 CAF 必须重新生成音频代次，旧代次保留给仍持有它的消费者。
    let damaged = try FileHandle(forWritingTo: first.parts[0].file)
    try damaged.truncate(atOffset: 16)
    try damaged.close()
    let rebuilt = try await SubtitleMedia.prepare(file: resampled, root: root)
    try check(rebuilt.parts[0].file.deletingLastPathComponent() != first.parts[0].file.deletingLastPathComponent(),
              "损坏 CAF 必须生成新代次，不能继续返回旧音频")
    try check(FileManager.default.fileExists(atPath: first.parts[0].file.deletingLastPathComponent().path),
              "重建不能删除已发布旧代次")
    try check(try subtitleCacheEntries(rebuilt.directory, prefix: ".prepare-").isEmpty,
              "成功重建不得残留临时文件")

    // 清单已写、目录尚未移动时崩溃：下一次必须清理并重建，不能返回悬空音频路径。
    let interrupted = rebuilt.directory.appendingPathComponent(".prepare-interrupted", isDirectory: true)
    try FileManager.default.createDirectory(at: interrupted, withIntermediateDirectories: true)
    let missing = rebuilt.directory.appendingPathComponent("audio-interrupted/part-0.caf")
    let interruptedPlan = SpeechChunks.Plan(key: rebuilt.key, directory: rebuilt.directory, parts: [
        SpeechChunks.Part(index: 0, file: missing, start: 0, duration: 3, silent: false)
    ])
    try JSONEncoder().encode(interruptedPlan).write(to: rebuilt.directory.appendingPathComponent("plan.json"), options: .atomic)
    let recovered = try await SubtitleMedia.prepare(file: resampled, root: root)
    try check(recovered.parts[0].file != missing && !FileManager.default.fileExists(atPath: interrupted.path),
              "发布中断的清单必须被完整的新代次替换")

    // 两个准备任务只发布一个可复用代次；取消等待锁的任务不能影响持锁者。
    let concurrentRoot = folder.appendingPathComponent("concurrent-cache")
    let gate = SubtitleMediaGate()
    let owner = Task {
        try await SubtitleMedia.prepare(file: resampled, root: concurrentRoot) { status in
            if status.hasPrefix("正在流式解码") { await gate.pause() }
        }
    }
    await gate.waitUntilReached()
    let waiter = Task { try await SubtitleMedia.prepare(file: resampled, root: concurrentRoot) }
    let cancelledWaiter = Task { try await SubtitleMedia.prepare(file: resampled, root: concurrentRoot) }
    cancelledWaiter.cancel()
    do {
        _ = try await cancelledWaiter.value
        throw NSError(domain: "Cancelled media preparation succeeded", code: 1)
    } catch is CancellationError { }
    await gate.release()
    let ownedPlan = try await owner.value
    let waitedPlan = try await waiter.value
    try check(ownedPlan.parts.map(\.file) == waitedPlan.parts.map(\.file),
              "并发准备必须取得同一已发布代次")
    try check(try subtitleCacheEntries(ownedPlan.directory, prefix: "audio-").count == 1,
              "并发准备不能留下重复或未发布的音频代次")

    let cancelRoot = folder.appendingPathComponent("cancel-cache")
    let cancelGate = SubtitleMediaGate()
    let cancelled = Task {
        try await SubtitleMedia.prepare(file: resampled, root: cancelRoot) { status in
            if status.hasPrefix("正在流式解码") { await cancelGate.pause() }
        }
    }
    await cancelGate.waitUntilReached()
    cancelled.cancel()
    await cancelGate.release()
    do {
        _ = try await cancelled.value
        throw NSError(domain: "Cancelled decode succeeded", code: 1)
    } catch is CancellationError { }
    let cancelDirectory = cancelRoot.appendingPathComponent(first.key)
    try check(try subtitleCacheEntries(cancelDirectory, prefix: ".prepare-").isEmpty,
              "取消解码必须清理本次临时文件")
    try check(try subtitleCacheEntries(cancelDirectory, prefix: "audio-").isEmpty,
              "取消解码不能发布不完整音频")

    // 310 秒跨过切段阈值；逐帧比较，覆盖分段边缘、整块和不足一块的尾帧。
    let long = folder.appendingPathComponent("continuous.caf")
    let longFrames: Int64 = 310 * 16000 + 17
    func expected(_ frame: Int64) -> Float { Float(frame % 1009 - 504) / 1024 }
    try writeSubtitleFixture(long, rate: 16000, frames: longFrames, sample: expected)
    let longPlan = try await SubtitleMedia.prepare(file: long, root: root)
    try check(longPlan.parts.count >= 2, "长媒体必须分成多个识别片段")
    let actualFrames = try inspectSubtitlePCM(longPlan) { frame, value in
        try check(value == expected(frame), "跨分段 PCM 必须逐帧保持原始顺序和数值")
    }
    try check(actualFrames == longFrames, "长媒体分段不能丢失、复制或额外添加帧")

    try await checkHistoryMaintenance(file: long, root: root, plan: longPlan)

    // 原生 composition 带 1.5 秒前导静音和 1.5 秒中间空 edit。
    let tone = folder.appendingPathComponent("tone.caf")
    try writeSubtitleFixture(tone, rate: 16000, frames: 16000) { _ in 0.25 }
    let asset = AVURLAsset(url: tone)
    let tracks = try await asset.loadTracks(withMediaType: .audio)
    let composition = AVMutableComposition()
    let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
    let sourceRange = CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 1))
    try track.insertTimeRange(sourceRange, of: tracks[0], at: CMTime(value: 3, timescale: 2))
    try track.insertTimeRange(sourceRange, of: tracks[0], at: CMTime(value: 4, timescale: 1))
    let movie = folder.appendingPathComponent("gaps.mov")
    let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)!
    exporter.outputURL = movie
    exporter.outputFileType = .mov
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        exporter.exportAsynchronously { continuation.resume() }
    }
    guard exporter.status == .completed else {
        throw exporter.error ?? NSError(domain: "Cannot export subtitle timeline fixture", code: 1)
    }
    let gapPlan = try await SubtitleMedia.prepare(file: movie, root: root)
    let gapFrames = try inspectSubtitlePCM(gapPlan) { frame, value in
        let audible = (24000..<40000).contains(frame) || (64000..<80000).contains(frame)
        try check(abs(value - (audible ? 0.25 : 0)) < 0.0001,
                  "音轨起点和内部间隙必须保留在媒体时间轴，不能压缩静音")
    }
    try check(gapFrames == 80000, "带空 edit 的音轨应保留原始五秒时间轴")
}

private func checkHistoryMaintenance(file: URL, root: URL, plan: SpeechChunks.Plan) async throws {
    let manager = FileManager.default
    let part = plan.parts[1]
    let audio = part.file.deletingLastPathComponent()
    // 模拟只有根清单、没有别名和代次时间轴的旧缓存。
    try manager.removeItem(at: audio.appendingPathComponent("timeline.json"))
    let cue = SpeechSubtitleCue(start: 1, end: 2, text: "第二段内容")
    for profile in ["A", "AB"] {
        try JSONEncoder().encode([cue]).write(to: audio.appendingPathComponent("subtitles-\(profile)-1.json"))
    }
    let unknown = audio.appendingPathComponent("用户保留.caf")
    try Data([1]).write(to: unknown)
    let outside = file.deletingLastPathComponent().appendingPathComponent("audio-outside")
    try manager.createDirectory(at: outside, withIntermediateDirectories: true)
    let external = outside.appendingPathComponent("part-0.caf")
    try Data([1]).write(to: external)
    let linked = root.appendingPathComponent("link")
    try manager.createSymbolicLink(at: linked, withDestinationURL: outside)
    try JSONEncoder().encode(SpeechChunks.Plan(key: "link", directory: linked, parts: [
        SpeechChunks.Part(index: 0, file: external, start: 0, duration: 3, silent: false)
    ])).write(to: outside.appendingPathComponent("plan.json"))

    let before = try SubtitleHistory.usage(root: root)
    try check(before.audio > 0 && before.subtitles > 0, "应分别统计共享音频及字幕")
    let entries = try SubtitleHistory.entries(root: root)
    try check(entries.count == 2 && entries.allSatisfy { $0.matches("第二段") && $0.completedParts == 1 },
              "应搜索到各配置的部分字幕")
    let original = entries.first { $0.id.hasSuffix("subtitles-A") }!
    try SubtitleHistory.rename(original, to: " 我的课程 ", root: root)
    try JSONEncoder().encode("新文件名.mp4").write(to: plan.directory.appendingPathComponent("source-name.json"))
    let renamed = try SubtitleHistory.entries(root: root)
    try check(Set(renamed.map(\.name)) == ["我的课程", "新文件名.mp4"], "续跑及其他配置不能覆盖别名")
    let stale = Result { try SubtitleHistory.delete(original, root: root) }
    if case .success = stale { try check(false, "过期的删除确认不得生效") }

    let gate = SubtitleMediaGate()
    let task = Task {
        let (_, lease) = try await SubtitleMedia.prepareForRecognition(file: file, root: root)
        defer { withExtendedLifetime(lease) {} }
        await gate.pause()
        try Task.checkCancellation()
    }
    await gate.waitUntilReached()
    let busy = Result { try SubtitleHistory.clearAudio(root: root) }
    task.cancel()
    await gate.release()
    do { try await task.value; try check(false, "识别任务必须可取消") } catch is CancellationError {}
    if case .success = busy { try check(false, "识别仍在使用时不得清理") }
    try check(try SubtitleHistory.usage(root: root).audio == before.audio, "锁冲突不能部分清理")

    try SubtitleHistory.clearAudio(root: root)
    let cleared = try SubtitleHistory.usage(root: root)
    try check(cleared.audio == 0 && cleared.subtitles == before.subtitles, "只清理音频，保留所有配置的字幕")
    try check([external, unknown, file].allSatisfy { manager.fileExists(atPath: $0.path) },
              "不得通过符号链接、未知文件或源文件越界删除")
    let archived = try SubtitleHistory.entries(root: root)
    try check(archived.count == 2 && archived.allSatisfy { $0.cues.map(\.start) == [part.start + 1] },
              "没有 CAF 时仍应恢复部分字幕的原始时间")
    let restored = try await SubtitleMedia.prepare(file: file, root: root)
    try check(restored.parts[1].file == part.file && manager.fileExists(atPath: part.file.path),
              "时间轴相同的主动清理应可续跑")
    // 重新准备时若切点改变，不能把旧字幕套用到新音频的同序号片段上。
    try SubtitleHistory.clearAudio(root: root)
    var shifted = plan.parts
    shifted[1] = SpeechChunks.Part(index: 1, file: part.file, start: part.start + 0.5,
                                   duration: part.duration - 0.5, silent: false)
    let previous = SpeechChunks.Plan(key: plan.key, directory: plan.directory, parts: shifted)
    try JSONEncoder().encode(previous).write(to: plan.directory.appendingPathComponent("plan.json"), options: .atomic)
    let replaced = try await SubtitleMedia.prepare(file: file, root: root)
    try check(replaced.parts[1].file != part.file, "切点变化必须采用新代次")
    let history = try SubtitleHistory.entries(root: root)
    try check(history.count == 2 && history.allSatisfy { $0.cues.map(\.start) == [part.start + 1.5] },
              "重建音频代次后必须保留旧时间轴")
    try SubtitleHistory.delete(history.first { $0.matches("我的课程") }!, root: root)
    let remaining = try SubtitleHistory.entries(root: root)
    try check(remaining.count == 1 && remaining[0].id.hasSuffix("subtitles-AB")
              && manager.fileExists(atPath: replaced.parts[1].file.path), "删除必须限于确认的字幕配置")
}

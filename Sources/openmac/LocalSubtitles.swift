#if os(macOS)
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 媒体准备与逐段识别分别落盘，取消或重启后复用已完成工作。
enum LocalSubtitles {

    static func timestamp(_ seconds: Double) -> String {
        let milliseconds = Int((seconds * 1000).rounded())
        return String(format: "%02d:%02d:%02d,%03d", milliseconds / 3_600_000,
                      milliseconds / 60_000 % 60, milliseconds / 1000 % 60, milliseconds % 1000)
    }

    static func srt(_ cues: [SpeechSubtitleCue]) -> String {
        cues.enumerated().map { index, cue in
            let text = cue.text.components(separatedBy: .newlines).filter { !$0.isEmpty }.joined(separator: " ")
            return "\(index + 1)\n\(timestamp(cue.start)) --> \(timestamp(cue.end))\n\(text)\n"
        }.joined(separator: "\n")
    }

    static func plainText(_ cues: [SpeechSubtitleCue]) -> String {
        // 字幕长度边界可能位于词中间；保留 token 自带空格，再按标点整理正文。
        SpeechTextLayout.paragraphs(cues.map(\.text).joined())
    }

    enum Progress: Sendable {
        case message(String)
        case prepared([SpeechChunks.Part])
    }

    static func extract(file: URL, prompt: String, concurrency: Int,
                        onProgress: @escaping @Sendable (Progress) async -> Void,
                        onUpdate: @escaping @Sendable (SubtitleUpdate) async -> Void) async throws -> [SpeechSubtitleCue] {
        guard SpeechTranscriber.usesWhisper,
              FileManager.default.fileExists(atPath: SpeechTranscriber.vadModel.path) else {
            throw APIRequestError.badRequest("生成带时间戳的字幕需要 Whisper 模型，请先运行 scripts/install-whisper-model.sh 并使用完整构建的应用")
        }
        let report: @Sendable (String) async -> Void = { await onProgress(.message($0)) }
        return try await withPreparedMedia(file: file, onProgress: report) { plan in
            await onProgress(.prepared(plan.parts))
            // 旧缓存仍可浏览；新任务补充原文件名，便于历史记录辨认。
            try JSONEncoder().encode(file.lastPathComponent).write(
                to: plan.directory.appendingPathComponent("source-name.json"), options: .atomic)
            let model = try FileManager.default.attributesOfItem(atPath: SpeechTranscriber.whisperModel.path)
            let vad = try FileManager.default.attributesOfItem(atPath: SpeechTranscriber.vadModel.path)
            let profile = "subtitles-v2:\(LivePipeline.speechVersion):\(model[.size] ?? ""):\(model[.modificationDate] ?? ""):\(vad[.size] ?? ""):\(vad[.modificationDate] ?? ""):\(prompt)"
            return try await SubtitleRecognition.recognize(plan: plan, profile: profile, concurrency: concurrency,
                onProgress: report, onUpdate: onUpdate) { audio, onPartial in
                    try await SubtitleWorkerPool.shared.transcribe(file: audio, prompt: prompt, onPartial: onPartial)
                }
        }
    }

    static func withPreparedMedia(file: URL,
                                  root: URL = LiveConfiguration.directory.appendingPathComponent("local-subtitles"),
                                  onProgress: @escaping @Sendable (String) async -> Void = { _ in },
                                  recognize: (SpeechChunks.Plan) async throws -> [SpeechSubtitleCue]) async throws -> [SpeechSubtitleCue] {
        let (plan, lease) = try await SubtitleMedia.prepareForRecognition(file: file, root: root, onProgress: onProgress)
        defer { withExtendedLifetime(lease) {} }
        return try await recognize(plan)
    }
}

@MainActor
final class LocalSubtitlesModel: ObservableObject {
    typealias Processor = @Sendable (URL, Int,
        @escaping @Sendable (LocalSubtitles.Progress) async -> Void,
        @escaping @Sendable (SubtitleUpdate) async -> Void) async throws -> [SpeechSubtitleCue]
    struct Job: Identifiable {
        enum State: String {
            case waiting = "等待中", processing = "处理中", completed = "已完成"
            case failed = "失败", cancelled = "已取消"
        }
        let id = UUID()
        let file: URL
        var state: State = .waiting
        var error: String?
    }

    struct Timing {
        let started = ProcessInfo.processInfo.systemUptime
        var finished: TimeInterval?
        var fraction = 0.0

        func elapsed(at now: TimeInterval) -> TimeInterval { max(0, (finished ?? now) - started) }

        func remaining(at now: TimeInterval) -> TimeInterval? {
            guard finished == nil, fraction > 0, fraction < 1 else { return nil }
            return elapsed(at: now) * (1 - fraction) / fraction
        }
    }

    @Published private(set) var queue = [Job]()
    @Published private(set) var currentIndex: Int?
    @Published private(set) var timing: Timing?
    private var parts = [SpeechChunks.Part]()
    private let historyRoot: URL?
    private let process: Processor
    @Published private(set) var fileName = ""
    @Published private(set) var status = "选择 MP3 或 MP4，从语音生成字幕。"
    @Published private(set) var cues = [SpeechSubtitleCue]()
    @Published private(set) var running = false
    private var task: Task<Void, Never>?
    @Published var concurrency = 1
    @Published private(set) var isComplete = false
    @Published private(set) var previewRevision = 0
    private var updates = [Int: SubtitleUpdate]()

    @Published private(set) var text = ""
    @Published private(set) var previewText = ""
    @Published private(set) var history = [SubtitleHistory.Entry]()
    @Published private(set) var historyError = ""
    private var historyGeneration = 0

    func refreshHistory() async {
        historyGeneration += 1
        let generation = historyGeneration
        do {
            let entries = try await Task.detached(priority: .utility) { [historyRoot] in
                if let historyRoot { return try SubtitleHistory.entries(root: historyRoot) }
                return try SubtitleHistory.entries()
            }.value
            guard generation == historyGeneration else { return }
            history = entries
            historyError = ""
        } catch {
            guard generation == historyGeneration else { return }
            historyError = "读取历史记录失败：\(error.localizedDescription)"
        }
    }

    func openHistory(_ entry: SubtitleHistory.Entry) {
        guard !running else { return }
        queue = []
        currentIndex = nil
        timing = nil
        fileName = entry.name
        cues = entry.cues
        text = LocalSubtitles.plainText(cues)
        previewText = text
        updates.removeAll()
        isComplete = entry.completedParts == entry.totalParts
        previewRevision += 1
        status = "历史记录：已完成 \(entry.completedParts)/\(entry.totalParts) 段，\(cues.count) 条字幕"
    }

    init(historyRoot: URL? = nil, process: @escaping Processor = { file, concurrency, progress, update in
        let prompt = try LiveConfiguration.load().speechPrompt ?? ""
        return try await LocalSubtitles.extract(file: file, prompt: prompt, concurrency: concurrency,
                                               onProgress: progress, onUpdate: update)
    }) {
        self.historyRoot = historyRoot
        self.process = process
    }

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.mp3, .mpeg4Movie]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        _ = importDroppedFiles(panel.urls)
    }

    func importDroppedFiles(_ files: [URL]) -> Bool {
        guard !running, !files.isEmpty else { return false }
        let jobs = files.map { file -> Job in
            guard file.isFileURL, ["mp3", "mp4"].contains(file.pathExtension.lowercased()) else {
                return Job(file: file, state: .failed, error: "仅支持本地 MP3 或 MP4 文件")
            }
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                return Job(file: file, state: .failed, error: "无法读取文件或拖入了文件夹")
            }
            return Job(file: file)
        }
        guard jobs.contains(where: { $0.state == .waiting }) else {
            status = jobs.first?.error ?? "请选择本地 MP3 或 MP4 文件"
            return false
        }
        start(jobs)
        return true
    }

    func start(file: URL) { start([Job(file: file)]) }

    private func start(_ jobs: [Job]) {
        guard !running else { return }
        currentIndex = nil
        timing = nil
        queue = jobs
        running = true
        let concurrency = concurrency
        task = Task {
            for index in jobs.indices where jobs[index].state == .waiting {
                if Task.isCancelled { break }
                await run(index, concurrency: concurrency)
            }
            if Task.isCancelled {
                for index in queue.indices where queue[index].state == .waiting {
                    queue[index].state = .cancelled
                }
                status = currentIndex == nil ? "队列已取消。" : "队列已取消，保留当前文件 \(cues.count) 条已完成字幕。重新选择同一文件可续跑。"
            }
            if queue.count > 1 {
                let completed = queue.filter { $0.state == .completed }.count
                let failed = queue.filter { $0.state == .failed }.count
                status = "完成 \(completed) 个，失败 \(failed) 个。\(status)"
            }
            running = false
            task = nil
            await refreshHistory()
        }
    }

    private func run(_ index: Int, concurrency: Int) async {
        currentIndex = index
        queue[index].state = .processing
        let file = queue[index].file
        let id = queue[index].id
        timing = Timing()
        parts = []
        fileName = file.lastPathComponent
        cues = []
        text = ""
        previewText = ""
        updates.removeAll(keepingCapacity: true)
        isComplete = false
        previewRevision += 1
        status = "正在读取音轨…"
        let scoped = file.startAccessingSecurityScopedResource()
        defer {
            if scoped { file.stopAccessingSecurityScopedResource() }
            timing?.finished = ProcessInfo.processInfo.systemUptime
            parts = []
        }
        do {
            let result = try await process(file, concurrency,
                { [weak self] value in await self?.updateProgress(value, id: id) },
                { [weak self] update in await self?.updatePreview(update, id: id) })
            try Task.checkCancellation()
            cues = result
            text = LocalSubtitles.plainText(result)
            previewText = text
            isComplete = true
            updates.removeAll(keepingCapacity: true)
            previewRevision += 1
            timing?.fraction = 1
            queue[index].state = .completed
            status = result.isEmpty ? "处理完成，未检测到可识别的语音。" : "已生成 \(result.count) 条字幕，可复制或导出。"
        } catch {
            retainCompletedPreview()
            if Task.isCancelled {
                queue[index].state = .cancelled
            } else {
                queue[index].state = .failed
                queue[index].error = error.localizedDescription
                status = "生成失败：\(error.localizedDescription)"
            }
        }
    }

    private func accepts(_ id: UUID) -> Bool {
        guard let index = currentIndex, task?.isCancelled == false else { return false }
        return queue[index].id == id && queue[index].state == .processing
    }

    private func updateProgress(_ value: LocalSubtitles.Progress, id: UUID) {
        guard accepts(id) else { return }
        switch value {
        case .message(let message): status = message
        case .prepared(let plan): parts = plan
        }
    }

    private func updatePreview(_ update: SubtitleUpdate, id: UUID) {
        guard accepts(id) else { return }
        updates[update.partIndex] = update
        // 双路回调可能乱序。每段只计一次，临时字幕按本段内的时间估算。
        let total = parts.reduce(0) { $0 + $1.duration }
        if total > 0, let previous = timing?.fraction {
            let covered = parts.reduce(0.0) { sum, part in
                guard let snapshot = updates[part.index] else { return sum }
                if snapshot.isFinal { return sum + part.duration }
                let end = snapshot.cues.last?.end ?? part.start
                return sum + min(part.duration, max(0, end - part.start))
            }
            timing?.fraction = max(previous, min(0.99, covered / total))
        }
        rebuildPreview()
    }

    private func retainCompletedPreview() {
        updates = updates.filter { $0.value.isFinal }
        rebuildPreview()
    }

    private func rebuildPreview() {
        let ordered = updates.keys.sorted().compactMap { updates[$0] }
        cues = ordered.filter(\.isFinal).flatMap(\.cues)
        text = LocalSubtitles.plainText(ordered.flatMap(\.cues))
        previewText = ordered.compactMap { update -> String? in
            guard let first = update.cues.first else { return nil }
            let state = update.isFinal ? "已完成" : "识别中"
            return "\(LocalSubtitles.timestamp(first.start)) · \(state)\n\(LocalSubtitles.plainText(update.cues))"
        }.joined(separator: "\n\n")
        previewRevision += 1
    }

    func cancel() {
        guard running else { return }
        status = "正在取消…"
        task?.cancel()
    }

    func save(asSRT: Bool) {
        let panel = NSSavePanel()
        let suffix = asSRT ? "srt" : "txt"
        panel.allowedContentTypes = [UTType(filenameExtension: suffix) ?? .plainText]
        panel.nameFieldStringValue = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
            + (isComplete ? "" : ".partial") + "." + suffix
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try (asSRT ? LocalSubtitles.srt(cues) : text).write(to: url, atomically: true, encoding: .utf8)
            status = "已保存：\(url.lastPathComponent)"
        } catch { status = "保存失败：\(error.localizedDescription)" }
    }
}

/// 从已发布的音频代次恢复字幕；不同识别配置的缓存不能混为一个结果。
enum SubtitleHistory {
    struct Entry: Identifiable, Sendable {
        let id: String
        let name: String
        let date: Date
        let cues: [SpeechSubtitleCue]
        let completedParts: Int
        let totalParts: Int

        var label: String {
            "\(name) · \(date.formatted(date: .abbreviated, time: .shortened)) · \(completedParts)/\(totalParts) 段"
        }
    }

    static func entries(root: URL = LiveConfiguration.directory.appendingPathComponent("local-subtitles")) throws -> [Entry] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        var entries = [Entry]()
        for directory in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            guard let data = try? Data(contentsOf: directory.appendingPathComponent("plan.json")),
                  let plan = try? JSONDecoder().decode(SpeechChunks.Plan.self, from: data),
                  !plan.parts.isEmpty else { continue }
            let name = (try? Data(contentsOf: directory.appendingPathComponent("source-name.json")))
                .flatMap { try? JSONDecoder().decode(String.self, from: $0) }
                ?? "历史音视频 \(plan.key.suffix(8))"
            let audioDirectories = Set(plan.parts.map { $0.file.deletingLastPathComponent() })
            var profiles = Set<String>()
            for audio in audioDirectories {
                guard audio.standardizedFileURL.path.hasPrefix(directory.standardizedFileURL.path + "/") else { continue }
                for file in (try? FileManager.default.contentsOfDirectory(at: audio, includingPropertiesForKeys: nil)) ?? [] {
                    let stem = file.deletingPathExtension().lastPathComponent
                    if file.pathExtension == "json", stem.hasPrefix("subtitles-"), let dash = stem.lastIndex(of: "-") {
                        profiles.insert(String(stem[..<dash]))
                    }
                }
            }
            for profile in profiles {
                var cues = [SpeechSubtitleCue]()
                var completed = 0
                var date = Date.distantPast
                for part in plan.parts.sorted(by: { $0.index < $1.index }) {
                    guard part.file.standardizedFileURL.path.hasPrefix(directory.standardizedFileURL.path + "/") else { continue }
                    if part.silent { completed += 1; continue }
                    let file = part.file.deletingLastPathComponent().appendingPathComponent("\(profile)-\(part.index).json")
                    guard let data = try? Data(contentsOf: file),
                          let saved = try? JSONDecoder().decode([SpeechSubtitleCue].self, from: data),
                          saved.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start && $0.end <= part.duration + 0.001 })
                    else { continue }
                    completed += 1
                    if let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
                        date = max(date, modified)
                    }
                    cues += saved.map { SpeechSubtitleCue(start: part.start + $0.start, end: part.start + $0.end, text: $0.text) }
                }
                guard completed > 0 else { continue }
                entries.append(Entry(id: plan.key + ":" + profile, name: name, date: date,
                                     cues: cues, completedParts: completed, totalParts: plan.parts.count))
            }
        }
        return entries.sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
    }
}

/// 原生文本布局负责长文档高度与滚动，避免单个 SwiftUI Text 超长时出现空白。
struct SubtitleTextPreview: NSViewRepresentable {
    let text: String
    let followsOutput: Bool

    func makeNSView(context: Context) -> NSScrollView { makeScrollView() }

    func makeScrollView() -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let view = NSTextView(frame: scroll.contentView.bounds)
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.containerSize = NSSize(width: scroll.contentSize.width, height: .greatestFiniteMagnitude)
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainerInset = NSSize(width: 8, height: 8)
        view.font = .systemFont(ofSize: NSFont.systemFontSize)
        view.textColor = .textColor
        view.backgroundColor = .textBackgroundColor
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) { update(scroll) }

    func update(_ scroll: NSScrollView) {
        guard let view = scroll.documentView as? NSTextView else { return }
        let displayed = text.isEmpty ? "识别到字幕后会在此逐步显示。" : text
        guard view.string != displayed else { return }
        let position = scroll.contentView.bounds.origin
        let selection = view.selectedRange()
        view.string = displayed
        let length = (displayed as NSString).length
        view.setSelectedRange(NSRange(location: min(selection.location, length),
                                      length: min(selection.length, max(0, length - min(selection.location, length)))))
        if followsOutput && !text.isEmpty {
            view.scrollRangeToVisible(NSRange(location: length, length: 0))
        } else {
            scroll.contentView.scroll(to: position)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }
}

struct LocalSubtitlesView: View {
    @ObservedObject var model: LocalSubtitlesModel
    @State private var isDropTargeted = false
    @State private var followsPreview = true

    private func duration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds < Double(Int.max) else { return "估算中" }
        let value = Int(seconds.rounded())
        return String(format: "%02d:%02d:%02d", value / 3600, value / 60 % 60, value % 60)
    }

    private var queueView: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(model.queue) { job in
                        HStack {
                            Text(job.file.lastPathComponent).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(job.state.rawValue)
                                .foregroundStyle(job.state == .failed ? Color.red : Color.secondary)
                        }
                        .help(job.file.path)
                        .id(job.id)
                        if let error = job.error {
                            Text(error).foregroundStyle(.red).textSelection(.enabled)
                        }
                    }
                }
            }
            .frame(height: 66)
            .font(.caption)
            .task(id: model.currentIndex) {
                if let index = model.currentIndex { reader.scrollTo(model.queue[index].id, anchor: .center) }
            }
        }
    }

    private func progress(_ timing: LocalSubtitlesModel.Timing) -> some View {
        TimelineView(.animation(minimumInterval: 1, paused: timing.finished != nil)) { _ in
            let now = ProcessInfo.processInfo.systemUptime
            let remaining = timing.remaining(at: now).map(duration) ?? "估算中"
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: timing.fraction)
                HStack {
                    Text("识别 \(Int(timing.fraction * 100))%")
                    Text("已用 \(duration(timing.elapsed(at: now)))")
                    if timing.finished == nil { Text("预计剩余 \(remaining)") }
                }.font(.caption).monospacedDigit()
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("本地音视频字幕").font(.headline)
            HStack {
                Menu("历史记录（\(model.history.count)）") {
                    if model.history.isEmpty { Text("暂无已保存字幕") }
                    ForEach(model.history) { entry in
                        Button(entry.label) { model.openHistory(entry) }
                    }
                }.disabled(model.running)
                Button("刷新历史") { Task { await model.refreshHistory() } }
            }
            if !model.historyError.isEmpty {
                Text(model.historyError).font(.caption).foregroundStyle(.red)
            }
            Text("文件仅在本机处理，无需开启本地服务。字幕引擎：Whisper Turbo · Metal")
                .font(.caption).foregroundStyle(.secondary)
            Picker("识别并发", selection: $model.concurrency) {
                Text("单路").tag(1)
                Text("双路").tag(2)
            }.pickerStyle(.segmented).disabled(model.running)
            Text(model.concurrency == 2 ? "双路同时识别两个片段，增加内存和 GPU 占用；实际速度取决于设备。" : "单路占用较低；字幕会随识别进度逐步显示。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("选择 MP3 / MP4") { model.chooseFile() }.disabled(model.running)
                if model.running {
                    Button("取消队列") { model.cancel() }
                    if let index = model.currentIndex { Text("第 \(index + 1) / \(model.queue.count) 个") }
                } else {
                    Text("支持多选或批量拖入，按顺序处理。").font(.caption).foregroundStyle(.secondary)
                }
            }
            if model.queue.count > 1 { queueView }
            if !model.fileName.isEmpty { Text(model.fileName).lineLimit(1).textSelection(.enabled) }
            if let timing = model.timing { progress(timing) }
            Text(model.status).font(.caption).textSelection(.enabled)
            Text("从声音生成带时间戳的字幕。长文件按停顿分段，已完成分段自动保存，取消或重启后重新选择同一文件可续跑。字幕仍需核对人名、数字及时间边界。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Text(model.running ? "增量预览 · 临时字幕会在完成后校正" : "字幕预览")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Toggle("跟随输出", isOn: $followsPreview).toggleStyle(.checkbox).font(.caption)
            }
            SubtitleTextPreview(text: model.previewText, followsOutput: followsPreview)
                .frame(minHeight: 150)
            HStack {
                Button(model.running ? "复制当前文字" : "复制文字") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.text, forType: .string)
                }.disabled(model.text.isEmpty)
                Button("导出 TXT") { model.save(asSRT: false) }.disabled(model.cues.isEmpty || model.running)
                Button("导出 SRT") { model.save(asSRT: true) }.disabled(model.cues.isEmpty || model.running)
            }
        }
        .task { await model.refreshHistory() }
        .contentShape(Rectangle())
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(isDropTargeted && !model.running ? Color.accentColor : Color.clear, lineWidth: 2)
                .allowsHitTesting(false)
        }
        .dropDestination(for: URL.self) { files, _ in
            model.importDroppedFiles(files)
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
    }
}
#endif

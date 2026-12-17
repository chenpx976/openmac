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

    static func extract(file: URL, prompt: String, concurrency: Int,
                        onProgress: @escaping @Sendable (String) async -> Void,
                        onUpdate: @escaping @Sendable (SubtitleUpdate) async -> Void) async throws -> [SpeechSubtitleCue] {
        guard SpeechTranscriber.usesWhisper,
              FileManager.default.fileExists(atPath: SpeechTranscriber.vadModel.path) else {
            throw APIRequestError.badRequest("生成带时间戳的字幕需要 Whisper 模型，请先运行 scripts/install-whisper-model.sh 并使用完整构建的应用")
        }
        let plan = try await SubtitleMedia.prepare(file: file, onProgress: onProgress)
        // 旧缓存仍可浏览；新任务补充原文件名，便于历史记录辨认。
        try JSONEncoder().encode(file.lastPathComponent).write(
            to: plan.directory.appendingPathComponent("source-name.json"), options: .atomic)
        let model = try FileManager.default.attributesOfItem(atPath: SpeechTranscriber.whisperModel.path)
        let vad = try FileManager.default.attributesOfItem(atPath: SpeechTranscriber.vadModel.path)
        let profile = "subtitles-v2:\(LivePipeline.speechVersion):\(model[.size] ?? ""):\(model[.modificationDate] ?? ""):\(vad[.size] ?? ""):\(vad[.modificationDate] ?? ""):\(prompt)"
        return try await SubtitleRecognition.recognize(plan: plan, profile: profile, concurrency: concurrency,
            onProgress: onProgress, onUpdate: onUpdate) { audio, onPartial in
                try await SubtitleWorkerPool.shared.transcribe(file: audio, prompt: prompt, onPartial: onPartial)
            }
    }


}

@MainActor
final class LocalSubtitlesModel: ObservableObject {
    typealias Processor = @Sendable (URL, Int,
        @escaping @Sendable (String) async -> Void,
        @escaping @Sendable (SubtitleUpdate) async -> Void) async throws -> [SpeechSubtitleCue]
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
            let entries = try await Task.detached(priority: .utility) {
                try SubtitleHistory.entries()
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
        fileName = entry.name
        cues = entry.cues
        text = LocalSubtitles.plainText(cues)
        previewText = text
        updates.removeAll()
        isComplete = entry.completedParts == entry.totalParts
        previewRevision += 1
        status = "历史记录：已完成 \(entry.completedParts)/\(entry.totalParts) 段，\(cues.count) 条字幕"
    }

    init(process: @escaping Processor = { file, concurrency, progress, update in
        let prompt = try LiveConfiguration.load().speechPrompt ?? ""
        return try await LocalSubtitles.extract(file: file, prompt: prompt, concurrency: concurrency,
                                               onProgress: progress, onUpdate: update)
    }) {
        self.process = process
    }

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.mp3, .mpeg4Movie]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let file = panel.url else { return }
        start(file: file)
    }

    func importDroppedFiles(_ files: [URL]) -> Bool {
        guard !running else { return false }
        guard files.count == 1, let file = files.first else {
            status = "请一次拖入一个 MP3 或 MP4 文件。"
            return false
        }
        guard file.isFileURL, ["mp3", "mp4"].contains(file.pathExtension.lowercased()) else {
            status = "仅支持本地 MP3 或 MP4 文件。"
            return false
        }
        do {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                status = "请拖入文件，不能拖入文件夹。"
                return false
            }
        } catch {
            status = "无法读取拖入的文件：\(error.localizedDescription)"
            return false
        }
        start(file: file)
        return true
    }

    func start(file: URL) {
        guard !running else { return }
        fileName = file.lastPathComponent
        cues = []
        text = ""
        previewText = ""
        updates.removeAll(keepingCapacity: true)
        isComplete = false
        previewRevision += 1
        let concurrency = concurrency
        status = "正在读取音轨…"
        running = true
        task = Task {
            let scoped = file.startAccessingSecurityScopedResource()
            defer {
                if scoped { file.stopAccessingSecurityScopedResource() }
                running = false
                task = nil
                Task { await refreshHistory() }
            }
            do {
                let result = try await process(file, concurrency,
                    { [weak self] value in await self?.updateProgress(value) },
                    { [weak self] update in await self?.updatePreview(update) })
                try Task.checkCancellation()
                cues = result
                text = LocalSubtitles.plainText(result)
                previewText = text
                isComplete = true
                updates.removeAll(keepingCapacity: true)
                previewRevision += 1
                status = result.isEmpty ? "处理完成，未检测到可识别的语音。" : "已生成 \(result.count) 条字幕，可复制或导出。"
            } catch is CancellationError {
                retainCompletedPreview()
                status = "已取消，保留 \(cues.count) 条已完成字幕；重新选择同一文件可续跑。"
            } catch {
                retainCompletedPreview()
                status = "生成失败：\(error.localizedDescription)"
            }
        }
    }

    private func updateProgress(_ value: String) { status = value }

    private func updatePreview(_ update: SubtitleUpdate) {
        guard running, task?.isCancelled == false else { return }
        updates[update.partIndex] = update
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

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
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
                    ProgressView().controlSize(.small)
                    Button("取消") { model.cancel() }
                }
            }
            Text(model.running ? "正在处理文件；完成或取消后可继续拖入。" : "也可以将一个 MP3 / MP4 文件拖到此页面。")
                .font(.caption).foregroundStyle(.secondary)
            if !model.fileName.isEmpty { Text(model.fileName).lineLimit(2).textSelection(.enabled) }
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

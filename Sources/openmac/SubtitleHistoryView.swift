#if os(macOS)
import SwiftUI
import Darwin

enum SubtitleHistory {
    static var defaultRoot: URL { LiveConfiguration.directory.appendingPathComponent("local-subtitles") }

    struct Entry: Identifiable, Sendable {
        let id: String
        let name: String
        let date: Date
        let cues: [SpeechSubtitleCue]
        let completedParts: Int
        let totalParts: Int
        fileprivate let directory: URL
        fileprivate let audio: URL
        fileprivate let profile: String
        fileprivate let revision: String

        var label: String {
            "\(name) · \(date.formatted(date: .abbreviated, time: .shortened)) · \(completedParts)/\(totalParts) 段"
        }
        var detail: String { "配置 \(profile.suffix(8)) · 版本 \(audio.lastPathComponent.suffix(8))" }
        func matches(_ query: String) -> Bool {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            return term.isEmpty || name.localizedCaseInsensitiveContains(term) ||
                cues.contains { $0.text.localizedCaseInsensitiveContains(term) }
        }
    }

    struct Usage: Sendable {
        var audio: Int64 = 0
        var subtitles: Int64 = 0
        var label: String {
            "音频 \(ByteCountFormatter.string(fromByteCount: audio, countStyle: .file)) · 字幕 \(ByteCountFormatter.string(fromByteCount: subtitles, countStyle: .file))"
        }
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private static func directories(_ root: URL) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        guard SubtitleMedia.realDirectory(root) else { throw Failure("无效的字幕缓存目录") }
        return try FileManager.default.contentsOfDirectory(at: root.standardizedFileURL, includingPropertiesForKeys: nil)
            .filter(SubtitleMedia.realDirectory).sorted { $0.path < $1.path }
    }

    // 根清单兼容旧缓存。每代的独立时间轴让重建前的字幕仍可按原始时间导出。
    private static func plans(_ directory: URL) throws -> [SpeechChunks.Plan] {
        var result = [SpeechChunks.Plan]()
        let current = SubtitleMedia.readPlan(directory.appendingPathComponent("plan.json"), directory: directory)
        if let current { result.append(current) }
        for audio in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where audio.lastPathComponent.hasPrefix("audio-") && SubtitleMedia.realDirectory(audio) {
            guard current?.parts.first?.file.deletingLastPathComponent().standardizedFileURL.path != audio.standardizedFileURL.path,
                  let plan = SubtitleMedia.readPlan(audio.appendingPathComponent("timeline.json"), directory: directory),
                  plan.parts.first?.file.deletingLastPathComponent().standardizedFileURL.path == audio.standardizedFileURL.path else { continue }
            result.append(plan)
        }
        return result
    }

    private static func string(_ file: URL) -> String? {
        guard SubtitleMedia.regularFile(file), let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(String.self, from: data)
    }

    private static func profile(of file: URL) -> String? {
        let stem = file.deletingPathExtension().lastPathComponent
        guard file.pathExtension == "json", stem.hasPrefix("subtitles-"), let dash = stem.lastIndex(of: "-"),
              let index = Int(stem[stem.index(after: dash)...]), index >= 0,
              stem.distance(from: stem.startIndex, to: dash) > "subtitles-".count else { return nil }
        return String(stem[..<dash])
    }

    static func entries(root: URL = defaultRoot) throws -> [Entry] {
        var entries = [Entry]()
        for directory in try directories(root) {
            for plan in try plans(directory) {
                let audio = plan.parts[0].file.deletingLastPathComponent()
                let files = try FileManager.default.contentsOfDirectory(at: audio, includingPropertiesForKeys: nil)
                for profile in Set(files.compactMap(profile(of:))) {
                    if let entry = read(plan, profile: profile) { entries.append(entry) }
                }
            }
        }
        return entries.sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
    }

    private static func read(_ plan: SpeechChunks.Plan, profile: String) -> Entry? {
        let audio = plan.parts[0].file.deletingLastPathComponent()
        let name = string(audio.appendingPathComponent("\(profile).name"))
            ?? string(plan.directory.appendingPathComponent("source-name.json"))
            ?? "历史音视频 \(plan.key.suffix(8))"
        var cues = [SpeechSubtitleCue]()
        var completed = 0
        var date = Date.distantPast
        var revision = name
        for part in plan.parts {
            if part.silent { completed += 1; continue }
            let file = audio.appendingPathComponent("\(profile)-\(part.index).json")
            guard SubtitleMedia.regularFile(file), let data = try? Data(contentsOf: file) else { continue }
            revision += ":\(part.index):\(SpeechChunks.digest(data))"
            guard let saved = try? JSONDecoder().decode([SpeechSubtitleCue].self, from: data),
                  saved.allSatisfy({ $0.start >= 0 && $0.end > $0.start && $0.end <= part.duration + 0.001 })
            else { continue }
            completed += 1
            date = max(date, (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
            cues += saved.map { SpeechSubtitleCue(start: part.start + $0.start, end: part.start + $0.end, text: $0.text) }
        }
        guard completed > plan.parts.filter(\.silent).count else { return nil }
        return Entry(id: audio.path + ":" + profile, name: name, date: date, cues: cues,
                     completedParts: completed, totalParts: plan.parts.count, directory: plan.directory,
                     audio: audio, profile: profile, revision: revision)
    }

    private static func modify(_ entry: Entry, root: URL, operation: (SpeechChunks.Plan, URL) throws -> Void) throws {
        let stale = Failure("历史记录已变化，请刷新后重试")
        guard try directories(root).contains(where: { $0.standardizedFileURL.path == entry.directory.standardizedFileURL.path }) else { throw stale }
        let lease = try SubtitleMedia.CacheLease(directory: entry.directory)
        try lease.acquireForMaintenance()
        defer { withExtendedLifetime(lease) {} }
        let available = try plans(entry.directory)
        guard let plan = available.first(where: { $0.parts[0].file.deletingLastPathComponent().path == entry.audio.path }),
              let current = read(plan, profile: entry.profile), current.revision == entry.revision,
              current.date == entry.date else { throw stale }
        try operation(plan, entry.audio.appendingPathComponent("\(entry.profile).name"))
    }

    static func rename(_ entry: Entry, to name: String, root: URL = defaultRoot) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Failure("名称不能为空") }
        try modify(entry, root: root) { _, alias in
            try JSONEncoder().encode(trimmed).write(to: alias, options: .atomic)
        }
    }

    // unlink 不递归删除目录，且不会跟随末级符号链接。
    private static func removeFile(_ file: URL) throws {
        if SubtitleMedia.regularFile(file), unlink(file.path) != 0 {
            throw Failure("无法删除 \(file.lastPathComponent)（\(errno)）")
        }
    }

    static func delete(_ entry: Entry, root: URL = defaultRoot) throws {
        try modify(entry, root: root) { plan, alias in
            for part in plan.parts {
                try removeFile(entry.audio.appendingPathComponent("\(entry.profile)-\(part.index).json"))
            }
            try removeFile(alias)
        }
    }

    static func usage(root: URL = defaultRoot) throws -> Usage {
        var usage = Usage()
        for directory in try directories(root) {
            for plan in try plans(directory) {
                let audio = plan.parts[0].file.deletingLastPathComponent()
                let files = try FileManager.default.contentsOfDirectory(at: audio, includingPropertiesForKeys: [.fileSizeKey])
                let parts = Set(plan.parts.map { $0.file.lastPathComponent })
                for file in files where SubtitleMedia.regularFile(file) {
                    let bytes = Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
                    if parts.contains(file.lastPathComponent) { usage.audio += bytes }
                    if profile(of: file) != nil { usage.subtitles += bytes }
                }
            }
        }
        return usage
    }

    static func clearAudio(root: URL = defaultRoot) throws {
        // 先锁住所有媒体，遇到正在准备或识别的任务时整批放弃。
        var leases = [SubtitleMedia.CacheLease]()
        defer { withExtendedLifetime(leases) {} }
        var targets = [SpeechChunks.Plan]()
        for directory in try directories(root) {
            // 遗失根清单时仍可依据代次时间轴清理。未知目录连锁文件也不创建。
            guard try !plans(directory).isEmpty else { continue }
            let lease = try SubtitleMedia.CacheLease(directory: directory)
            try lease.acquireForMaintenance()
            leases.append(lease)
            targets += try plans(directory)
        }
        for plan in targets {
            let audio = plan.parts[0].file.deletingLastPathComponent()
            try Data().write(to: audio.appendingPathComponent(".audio-cleared"), options: .atomic)
            for part in plan.parts { try removeFile(part.file) }
        }
    }
}

struct SubtitleHistoryView: View {
    @ObservedObject var model: LocalSubtitlesModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var usage = SubtitleHistory.Usage()
    @State private var editing: SubtitleHistory.Entry?
    @State private var newName = ""
    @State private var deletion: SubtitleHistory.Entry?
    @State private var clearing = false
    @State private var busy = false
    @State private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("字幕历史").font(.title2.bold())
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("刷新") { perform {} }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            TextField("搜索名称或字幕内容", text: $query).textFieldStyle(.roundedBorder)
            let entries = query.isEmpty ? model.history : model.history.filter { $0.matches(query) }
            List(entries) { entry in
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.name).lineLimit(1).truncationMode(.middle)
                        Text("\(entry.date.formatted()) · \(entry.completedParts)/\(entry.totalParts) 段 · \(entry.cues.count) 条字幕")
                        Text(entry.detail)
                    }
                    .font(.callout)
                    Spacer()
                    Button("打开") { model.openHistory(entry); dismiss() }
                    Button("重命名") { newName = entry.name; editing = entry }
                    Button("删除", role: .destructive) { deletion = entry }
                }
                .padding(.vertical, 4)
                .disabled(model.running)
            }
            .overlay {
                if entries.isEmpty && !busy {
                    Text(query.isEmpty ? "暂无字幕历史" : "没有匹配的记录").foregroundStyle(.secondary)
                }
            }
            HStack {
                Text("\(entries.count) 条记录 · \(usage.label)").foregroundStyle(.secondary)
                Spacer()
                Button("清理全部音频缓存…") { clearing = true }
                    .disabled(model.running || usage.audio == 0)
            }
            if model.running { Text("识别期间仅可浏览历史记录。") }
            if !error.isEmpty || !model.historyError.isEmpty {
                Text(error.isEmpty ? model.historyError : error).foregroundStyle(.red)
            }
        }
        .padding(20)
        .frame(minWidth: 660, minHeight: 460)
        .disabled(busy)
        .onAppear { perform {} }
        .alert("重命名字幕", isPresented: presented($editing), presenting: editing) { entry in
            TextField("名称", text: $newName)
            Button("取消", role: .cancel) {}
            Button("保存") {
                let name = newName
                perform { try SubtitleHistory.rename(entry, to: name) }
            }
        } message: { _ in Text("仅修改这条记录的显示名称，原始文件名保持不变。") }
        .alert("删除这条字幕记录？", isPresented: presented($deletion), presenting: deletion) { entry in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { perform { try SubtitleHistory.delete(entry) } }
        } message: { entry in
            Text("\(entry.label)\n\(entry.detail)\n删除后无法恢复。其他配置、音频和已导出的文件将保留。")
        }
        .alert("清理所有历史记录的音频缓存？", isPresented: $clearing) {
            Button("取消", role: .cancel) {}
            Button("清理音频", role: .destructive) { perform { try SubtitleHistory.clearAudio() } }
        } message: {
            Text("保留字幕、原始时间轴及源文件。续跑时需要重新选择源文件并准备音频。")
        }
    }

    private func presented(_ entry: Binding<SubtitleHistory.Entry?>) -> Binding<Bool> {
        Binding(get: { entry.wrappedValue != nil }, set: { if !$0 { entry.wrappedValue = nil } })
    }

    private func perform(_ operation: @escaping @Sendable () throws -> Void) {
        guard !busy else { return }
        busy = true
        error = ""
        Task {
            defer { busy = false }
            do { try await Task.detached(priority: .utility, operation: operation).value }
            catch { self.error = error.localizedDescription }
            await model.refreshHistory()
            do { usage = try await Task.detached(priority: .utility) { try SubtitleHistory.usage() }.value }
            catch { self.error = error.localizedDescription }
        }
    }
}
#endif

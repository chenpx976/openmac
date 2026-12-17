#if os(macOS)
import Foundation

/// 每个更新替换整段字幕；时间已经恢复到原始媒体时间轴。
struct SubtitleUpdate: Sendable {
    let partIndex: Int
    let cues: [SpeechSubtitleCue]
    let isFinal: Bool
}

enum SubtitleRecognition {
    static func recognize(plan: SpeechChunks.Plan, profile: String, concurrency: Int = 1,
                          onProgress: @escaping @Sendable (String) async -> Void,
                          onUpdate: @escaping @Sendable (SubtitleUpdate) async -> Void = { _ in },
                          transcribe: @escaping @Sendable (URL, @escaping @Sendable ([SpeechSubtitleCue]) async -> Void) async throws -> [SpeechSubtitleCue]) async throws -> [SpeechSubtitleCue] {
        let cacheKey = SpeechChunks.digest(Data(profile.utf8))
        let delivery = Delivery(onProgress: onProgress, onUpdate: onUpdate)
        do {
            let result = try await withThrowingTaskGroup(of: SubtitleUpdate.self) { group in
                var next = 0
                var completed = [SubtitleUpdate]()
                let limit = min(2, max(1, concurrency))
                func enqueue(_ part: SpeechChunks.Part) {
                    group.addTask {
                        try await recognize(part: part, count: plan.parts.count, cacheKey: cacheKey,
                                            delivery: delivery, transcribe: transcribe)
                    }
                }
                while next < min(limit, plan.parts.count) {
                    enqueue(plan.parts[next])
                    next += 1
                }
                do {
                    while let update = try await group.next() {
                        try Task.checkCancellation()
                        completed.append(update)
                        if next < plan.parts.count {
                            enqueue(plan.parts[next])
                            next += 1
                        }
                    }
                } catch {
                    group.cancelAll()
                    throw error
                }
                try Task.checkCancellation()
                return completed.sorted { $0.partIndex < $1.partIndex }.flatMap(\.cues)
            }
            await delivery.close()
            return result
        } catch {
            await delivery.close()
            throw error
        }
    }

    private static func recognize(part: SpeechChunks.Part, count: Int, cacheKey: String,
                                  delivery: Delivery,
                                  transcribe: @escaping @Sendable (URL, @escaping @Sendable ([SpeechSubtitleCue]) async -> Void) async throws -> [SpeechSubtitleCue]) async throws -> SubtitleUpdate {
        try Task.checkCancellation()
        let label = "第 \(part.index + 1)/\(count) 段（\(Int(part.start))–\(Int(part.start + part.duration)) 秒）"
        if part.silent {
            let update = SubtitleUpdate(partIndex: part.index, cues: [], isFinal: true)
            await delivery.progress("已跳过全零静音：" + label)
            await delivery.publish(update)
            return update
        }
        // 字幕属于完整 PCM 代次，不能在音频重建后按旧段序号复用。
        let cache = part.file.deletingLastPathComponent().appendingPathComponent("subtitles-\(cacheKey)-\(part.index).json")
        do {
            let result: [SpeechSubtitleCue]
            if let data = try? Data(contentsOf: cache),
               let saved = try? JSONDecoder().decode([SpeechSubtitleCue].self, from: data),
               valid(saved, duration: part.duration) {
                result = saved
                await delivery.progress("已复用字幕：" + label)
            } else {
                await delivery.progress("等待引擎 / 正在识别：" + label)
                try Task.checkCancellation()
                result = try await transcribe(part.file) { partial in
                    guard !Task.isCancelled, valid(partial, duration: part.duration) else { return }
                    await delivery.publish(update(partial, part: part, isFinal: false))
                }
                try Task.checkCancellation()
                guard valid(result, duration: part.duration) else {
                    throw APIRequestError.internalError("识别引擎返回无效的字幕时间戳")
                }
                // 只保存最终结果；空数组也代表已完成的无语音片段。
                try JSONEncoder().encode(result).write(to: cache, options: .atomic)
                await delivery.progress("已完成：" + label)
            }
            try Task.checkCancellation()
            let final = update(result, part: part, isFinal: true)
            await delivery.publish(final)
            return final
        } catch is CancellationError { throw CancellationError() }
        catch {
            throw APIRequestError.internalError(label + "识别失败：" + error.localizedDescription + "。重新选择同一文件可续跑。")
        }
    }

    private static func update(_ cues: [SpeechSubtitleCue], part: SpeechChunks.Part, isFinal: Bool) -> SubtitleUpdate {
        SubtitleUpdate(partIndex: part.index, cues: cues.map {
            SpeechSubtitleCue(start: part.start + $0.start, end: part.start + $0.end, text: $0.text)
        }, isFinal: isFinal)
    }

    private static func valid(_ cues: [SpeechSubtitleCue], duration: Double) -> Bool {
        var previousStart = 0.0
        for cue in cues {
            guard cue.start.isFinite, cue.end.isFinite, cue.start >= previousStart,
                  cue.end > cue.start, cue.end <= duration + 0.001,
                  !cue.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            previousStart = cue.start
        }
        return true
    }

    /// actor 在 await 回调时会重入，因此另用 FIFO 门闩保证回调完整串行。
    private actor Delivery {
        let onProgress: @Sendable (String) async -> Void
        let onUpdate: @Sendable (SubtitleUpdate) async -> Void
        private var busy = false
        private var waiters = [CheckedContinuation<Void, Never>]()
        private var finished = Set<Int>()
        private var closed = false

        init(onProgress: @escaping @Sendable (String) async -> Void,
             onUpdate: @escaping @Sendable (SubtitleUpdate) async -> Void) {
            self.onProgress = onProgress
            self.onUpdate = onUpdate
        }

        func progress(_ text: String) async {
            await acquire()
            defer { release() }
            guard !closed, !Task.isCancelled else { return }
            await onProgress(text)
        }

        func publish(_ update: SubtitleUpdate) async {
            await acquire()
            defer { release() }
            guard !closed, !Task.isCancelled, !finished.contains(update.partIndex) else { return }
            if update.isFinal { finished.insert(update.partIndex) }
            await onUpdate(update)
        }

        func close() async {
            await acquire()
            defer { release() }
            closed = true
        }

        private func acquire() async {
            if !busy {
                busy = true
                return
            }
            await withCheckedContinuation { waiters.append($0) }
        }

        private func release() {
            if waiters.isEmpty { busy = false }
            else { waiters.removeFirst().resume() }
        }
    }
}

/// 所有字幕窗口共用两个模型进程，先取得槽位才进入 worker 的串行队列。
actor SubtitleWorkerPool {
    static let shared = SubtitleWorkerPool(primary: .shared, secondary: SpeechWorker())
    private let workers: [SpeechWorker]
    private var available = [0, 1]
    private var waiters = [(id: UUID, continuation: CheckedContinuation<Int, Error>)]()
    private var stopped = false
    private var extraUsed = false
    private var idleShutdown: Task<Void, Never>?

    /// 注入两个独立 worker 供进程级检查使用；应用窗口始终使用 shared。
    init(primary: SpeechWorker = .shared, secondary: SpeechWorker = SpeechWorker()) {
        workers = [primary, secondary]
    }

    func transcribe(file: URL, prompt: String,
                    onPartial: @escaping @Sendable ([SpeechSubtitleCue]) async -> Void) async throws -> [SpeechSubtitleCue] {
        let slot = try await acquire()
        defer { release(slot) }
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        if slot == 1 { extraUsed = true }
        let result = try await workers[slot].recognizeSubtitles(file: file, prompt: prompt, onPartial: onPartial)
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        return result
    }

    private func acquire() async throws -> Int {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            guard !stopped else { throw CancellationError() }
            idleShutdown?.cancel()
            idleShutdown = nil
            if !available.isEmpty { return available.removeFirst() }
            return try await withCheckedThrowingContinuation { continuation in
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func cancel(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func release(_ slot: Int) {
        guard !stopped else { return }
        if waiters.isEmpty {
            // 单路始终优先复用主 worker，不能轮换两个槽导致额外加载模型。
            if slot == 0 { available.insert(slot, at: 0) }
            else { available.append(slot) }
            scheduleIdleShutdown()
        } else { waiters.removeFirst().continuation.resume(returning: slot) }
    }

    private func scheduleIdleShutdown() {
        guard available.count == 2, extraUsed else { return }
        idleShutdown?.cancel()
        idleShutdown = Task {
            do { try await Task.sleep(nanoseconds: 60_000_000_000) }
            catch { return }
            await retireIdleWorker()
        }
    }

    private func retireIdleWorker() async {
        guard !stopped, !Task.isCancelled, available.count == 2, waiters.isEmpty else { return }
        idleShutdown = nil
        extraUsed = false
        // shutdown 会 await；回收结束前不能让新请求取得即将被终止的 worker。
        available.removeAll { $0 == 1 }
        await workers[1].shutdown()
        release(1)
    }

    func shutdown() async {
        stopped = true
        idleShutdown?.cancel()
        idleShutdown = nil
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.continuation.resume(throwing: CancellationError()) }
        await workers[1].shutdown()
    }
}
#endif

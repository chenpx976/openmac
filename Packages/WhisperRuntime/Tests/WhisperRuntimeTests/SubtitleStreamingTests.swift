import XCTest
import AVFoundation
@testable import WhisperRuntime

private final class SubtitleSnapshotLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values = [WhisperTranscript]()

    func append(_ transcript: WhisperTranscript) { lock.withLock { values.append(transcript) } }
    var snapshots: [WhisperTranscript] { lock.withLock { values } }
}

final class SubtitleStreamingTests: XCTestCase {
    func testSnapshotsThrottleBeforeCopyingAndKeepCompleteRevisions() throws {
        let log = SubtitleSnapshotLog()
        let snapshots = SubtitleSegmentSnapshots(duration: 5) { log.append($0) }
        let first = TranscribedSegment(start: 0.2, end: 1, text: "第一", meanLogProbability: -0.1, noSpeechProbability: 0.01)
        snapshots.accept(segmentCount: 1, now: 1) { [first] }
        snapshots.accept(segmentCount: 1, now: 2) {
            XCTFail("相同 segment 数不能重复读取全部文字")
            return []
        }
        snapshots.accept(segmentCount: 2, now: 1.1) {
            XCTFail("节流必须发生在复制 C 结果之前")
            return []
        }
        let revised = TranscribedSegment(start: 0.1, end: 1.1, text: "第一修订", meanLogProbability: -0.1, noSpeechProbability: 0.01)
        let second = TranscribedSegment(start: 2, end: 3, text: "第二", meanLogProbability: -0.1, noSpeechProbability: 0.01)
        snapshots.accept(segmentCount: 3, now: 1.3) { [revised, second] }
        let values = log.snapshots
        XCTAssertEqual(values.count, 2)
        XCTAssertEqual(values[0].segments.map(\.text), ["第一"])
        XCTAssertEqual(values[1].segments.map(\.text), ["第一修订", "第二"])
        XCTAssertEqual(values[1].segments.map(\.start), [0.1, 2])
    }

    func testUntimedEarlySnapshotWaitsWithoutLosingTextOrHidingFinalError() throws {
        let log = SubtitleSnapshotLog()
        let snapshots = SubtitleSegmentSnapshots(duration: 5) { log.append($0) }
        let untimed = TranscribedSegment(start: 0, end: 0, text: "重复重复", meanLogProbability: -0.2, noSpeechProbability: 0.02)
        snapshots.accept(segmentCount: 1, now: 1) { [untimed] }
        XCTAssertTrue(log.snapshots.isEmpty)
        var invalidFinal = [untimed]
        XCTAssertThrowsError(try WhisperEngine.normalizeSubtitleSegments(&invalidFinal, duration: 5))
        snapshots.accept(segmentCount: 2, now: 1.3) {
            [untimed, TranscribedSegment(start: 1, end: 2, text: "正文", meanLogProbability: -0.1, noSpeechProbability: 0.01)]
        }
        let value = try XCTUnwrap(log.snapshots.first)
        XCTAssertEqual(value.segments.map(\.text), ["重复重复正文"])
        XCTAssertEqual(value.segments.first?.start, 1)
        XCTAssertEqual(value.segments.first?.end, 2)
    }

    func testPartialUsesFinalTimingRepairWithoutDiscardingRepeatedWords() throws {
        let log = SubtitleSnapshotLog()
        let snapshots = SubtitleSegmentSnapshots(duration: 3) { log.append($0) }
        snapshots.accept(segmentCount: 3, now: 1) {
            [TranscribedSegment(start: 1, end: 2, text: "原话", meanLogProbability: -0.1, noSpeechProbability: 0.01),
             TranscribedSegment(start: 1.5, end: 4, text: "重复", meanLogProbability: -0.1, noSpeechProbability: 0.01),
             TranscribedSegment(start: 5, end: 6, text: "重复", meanLogProbability: -0.1, noSpeechProbability: 0.01)]
        }
        let segments = try XCTUnwrap(log.snapshots.first).segments
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].start, 1)
        XCTAssertEqual(segments[0].end, 3)
        XCTAssertEqual(segments[0].text, "原话重复重复")
    }

    func testNativeSegmentCallbackStreamsAnIncompleteTranscript() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let modelPath = environment["WHISPER_TEST_MODEL"], let audioPath = environment["WHISPER_TEST_AUDIO"] else {
            throw XCTSkip("设置 WHISPER_TEST_MODEL 和 WHISPER_TEST_AUDIO；音频需含跨越两个 30 秒窗口的语音")
        }
        let model = URL(fileURLWithPath: modelPath)
        let audio = URL(fileURLWithPath: audioPath)
        let duration = try await AVURLAsset(url: audio).load(.duration).seconds
        XCTAssertGreaterThan(duration, 30, "原生流式检查需要多个解码窗口")
        let vad = model.deletingLastPathComponent().appendingPathComponent("ggml-silero-v6.2.0.bin")
        let log = SubtitleSnapshotLog()
        do {
            let final = try await WhisperEngine.shared.transcribe(file: audio, model: model, prompt: "简体中文。",
                vadModel: vad, subtitleMode: true) { log.append($0) }
            let first = try XCTUnwrap(log.snapshots.first)
            let firstEnd = try XCTUnwrap(first.segments.last?.end)
            let finalEnd = try XCTUnwrap(final.segments.last?.end)
            XCTAssertLessThan(firstEnd, finalEnd, "首个原生 segment 回调不能等完整音频识别结束")
            for snapshot in log.snapshots {
                XCTAssertTrue(snapshot.segments.allSatisfy { $0.start.isFinite && $0.end.isFinite && $0.end > $0.start })
            }
            let ordinary = SubtitleSnapshotLog()
            _ = try await WhisperEngine.shared.transcribe(file: audio, model: model, prompt: "简体中文。", vadModel: vad) {
                ordinary.append($0)
            }
            XCTAssertTrue(ordinary.snapshots.isEmpty, "普通转写不能启用字幕快照")
        } catch {
            await WhisperEngine.shared.releaseModel()
            throw error
        }
        await WhisperEngine.shared.releaseModel()
    }
}

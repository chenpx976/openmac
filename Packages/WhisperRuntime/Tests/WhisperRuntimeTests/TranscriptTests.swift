import XCTest
import AVFoundation
@testable import WhisperRuntime

final class TranscriptTests: XCTestCase {
    func testTimingBreaksPreserveRepeatedWords() {
        let first = String(repeating: "原话继续保留", count: 6)
        let transcript = WhisperTranscript(segments: [
            .init(start: 0, end: 8, text: first, meanLogProbability: -0.1, noSpeechProbability: 0.01),
            .init(start: 9, end: 12, text: "涨了涨了涨了", meanLogProbability: -0.1, noSpeechProbability: 0.01)
        ])
        XCTAssertEqual(transcript.text, first + "\n\n涨了涨了涨了")
    }

    func testUncertainTextIsFlaggedInsteadOfDeleted() {
        let transcript = WhisperTranscript(segments: [
            .init(start: 61, end: 65, text: "谢谢观看", meanLogProbability: -1.5, noSpeechProbability: 0.7)
        ])
        XCTAssertTrue(transcript.text.contains("01:01–01:05 识别存疑"))
        XCTAssertTrue(transcript.text.hasSuffix("谢谢观看"))
    }

    func testChunkOffsetUsesOriginalAudioTime() {
        let transcript = WhisperTranscript(segments: [
            .init(start: 1, end: 5, text: "重复重复原话", meanLogProbability: -1.5, noSpeechProbability: 0.7)
        ])
        let shifted = transcript.offset(by: 240)
        XCTAssertTrue(shifted.text.contains("04:01–04:05 识别存疑"))
        XCTAssertTrue(shifted.text.hasSuffix("重复重复原话"))
        XCTAssertEqual(transcript.segments[0].start, 1)
    }

    func testSubtitleRepairPreservesUntimedTextAndRepetitions() throws {
        var segments = [
            TranscribedSegment(start: -1, end: -1, text: "开头", meanLogProbability: -0.5, noSpeechProbability: 0.1),
            .init(start: 0.5, end: 1, text: "正文", meanLogProbability: -0.1, noSpeechProbability: 0.01),
            .init(start: 1, end: 1, text: "重复", meanLogProbability: -0.2, noSpeechProbability: 0.02),
            .init(start: .nan, end: .infinity, text: "重复", meanLogProbability: -1.5, noSpeechProbability: 0.7),
            .init(start: 2, end: 3, text: "结尾", meanLogProbability: -0.1, noSpeechProbability: 0.01),
            .init(start: 4, end: 5, text: "。", meanLogProbability: -0.1, noSpeechProbability: 0.01)
        ]
        try WhisperEngine.normalizeSubtitleSegments(&segments, duration: 3.1)
        XCTAssertEqual(segments.map(\.text), ["开头正文重复重复", "结尾。"])
        XCTAssertEqual(segments.map(\.start), [0.5, 2])
        XCTAssertEqual(segments.map(\.end), [1, 3])
        XCTAssertEqual(segments[0].meanLogProbability, -1.5)
        XCTAssertEqual(segments[0].noSpeechProbability, 0.7)
    }

    func testSubtitleOverlapAndBackwardTimingMergeWithoutReorderingText() throws {
        var segments = [
            TranscribedSegment(start: 1, end: 3, text: "第一", meanLogProbability: -0.1, noSpeechProbability: 0.01),
            .init(start: 4, end: 5, text: "第二", meanLogProbability: -0.1, noSpeechProbability: 0.01),
            .init(start: 2, end: 4.5, text: "第三", meanLogProbability: -0.1, noSpeechProbability: 0.01)
        ]
        try WhisperEngine.normalizeSubtitleSegments(&segments, duration: 6)
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].start, 1)
        XCTAssertEqual(segments[0].end, 5)
        XCTAssertEqual(segments[0].text, "第一第二第三")
    }

    func testSubtitleClippedTailRetainsOneMillisecond() throws {
        var segments = [TranscribedSegment(start: 1, end: 2, text: "尾句", meanLogProbability: -0.1, noSpeechProbability: 0.01)]
        try WhisperEngine.normalizeSubtitleSegments(&segments, duration: 1.0004)
        XCTAssertEqual(segments[0].start, 1)
        XCTAssertEqual(segments[0].end, 1.001)
        XCTAssertEqual(Int((segments[0].end * 1000).rounded()) - Int((segments[0].start * 1000).rounded()), 1)
        XCTAssertEqual(segments[0].text, "尾句")
    }

    func testUntimedSpeechCannotBecomeSuccessfulEmptySubtitles() throws {
        var segments = [TranscribedSegment(start: 0, end: 0, text: "不能消失", meanLogProbability: -0.1, noSpeechProbability: 0.01)]
        XCTAssertThrowsError(try WhisperEngine.normalizeSubtitleSegments(&segments, duration: 1))
        var silence = [TranscribedSegment]()
        XCTAssertNoThrow(try WhisperEngine.normalizeSubtitleSegments(&silence, duration: 1))
        XCTAssertTrue(silence.isEmpty)
    }

    func testNativeSilenceDoesNotProduceText() async throws {
        guard let path = ProcessInfo.processInfo.environment["WHISPER_TEST_MODEL"] else {
            throw XCTSkip("设置 WHISPER_TEST_MODEL 后执行本地模型集成测试")
        }
        let model = URL(fileURLWithPath: path)
        let vad = model.deletingLastPathComponent().appendingPathComponent("ggml-silero-v6.2.0.bin")
        let audio = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: audio) }
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32000))
        buffer.frameLength = 32000
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        channel.update(repeating: 0, count: 32000)
        do {
            let file = try AVAudioFile(forWriting: audio, settings: format.settings)
            try file.write(from: buffer)
        }
        do {
            _ = try await WhisperEngine.shared.transcribe(file: audio, model: model, prompt: "简体中文。", vadModel: vad)
            XCTFail("静音不能输出成功转写")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("未识别到有效文字"), error.localizedDescription)
        }
        let subtitles = try await WhisperEngine.shared.transcribe(file: audio, model: model, prompt: "简体中文。",
                                                                 vadModel: vad, subtitleMode: true)
        XCTAssertTrue(subtitles.segments.isEmpty, "字幕模式应把静音识别为有效的空结果")
        let missingAudio = audio.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".wav")
        do {
            _ = try await WhisperEngine.shared.transcribe(file: missingAudio, model: model, prompt: "简体中文。",
                                                         vadModel: vad, subtitleMode: true)
            XCTFail("允许空字幕不能吞掉音频读取错误")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("未识别到有效文字"), error.localizedDescription)
        }
        await WhisperEngine.shared.releaseModel()
    }
}

import XCTest
@testable import WhisperRuntime

final class PromptTests: XCTestCase {
    func testKeepManualTermsAndTrimAutomaticTermsAtBoundaries() throws {
        let manual = "长鑫、中概互联网、雪球敲入。"
        let first = manual + WhisperPrompt.automaticMarker + "创业板。"
        let prompt = manual + WhisperPrompt.automaticMarker + "创业板、更多自动内容。"
        let fitted = try WhisperPrompt.fit(prompt, limit: first.count, tokenCount: { $0.count })
        XCTAssertEqual(fitted, first)
        XCTAssertEqual(try WhisperPrompt.fit(prompt, limit: manual.count, tokenCount: { $0.count }), manual)
    }

    func testPromptWithinLimitRemainsUnchanged() throws {
        let prompt = "人工术语。" + WhisperPrompt.automaticMarker + "原始词语。"
        XCTAssertEqual(try WhisperPrompt.fit(prompt, limit: 224, tokenCount: { $0.count }), prompt)
    }

    func testOversizedManualPromptReportsFailureInsteadOfSilentlyDroppingNames() {
        XCTAssertThrowsError(try WhisperPrompt.fit("必须保留的专业名称", limit: 3, tokenCount: { $0.count })) {
            XCTAssertTrue($0.localizedDescription.contains("请缩短术语列表"))
        }
    }
}

import XCTest
@testable import WhisperRuntime

final class CancellationTests: XCTestCase {
    func testDeadlineIsFailureNotCancellation() {
        let state = CancellationState(timeout: 0)
        XCTAssertTrue(state.shouldAbort)
        XCTAssertThrowsError(try state.check()) { error in
            XCTAssertFalse(error is CancellationError)
            XCTAssertTrue(error.localizedDescription.contains("超时"))
        }
    }

    func testExplicitCancellation() {
        let state = CancellationState()
        state.cancel()
        XCTAssertThrowsError(try state.check()) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }
}

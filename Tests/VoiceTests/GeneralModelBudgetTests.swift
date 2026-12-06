import XCTest
@testable import Voice

final class GeneralModelBudgetTests: XCTestCase {
    func testNoDeadlineKeepsTheModelsOwnLimit() {
        XCTAssertEqual(GeneralModelBudget.seconds(modelLimit: 2.5, remaining: nil), 2.5)
    }

    func testPlentyOfTimeKeepsTheModelsOwnLimit() {
        XCTAssertEqual(GeneralModelBudget.seconds(modelLimit: 2.0, remaining: 6), 2.0)
    }

    func testModelIsCutSoDose1KeepsItsShare() {
        XCTAssertEqual(GeneralModelBudget.seconds(modelLimit: 4.0, remaining: 2.5), 1.3, accuracy: 0.001)
    }

    func testTooLittleRoomSkipsTheModel() {
        XCTAssertEqual(GeneralModelBudget.seconds(modelLimit: 4.0, remaining: 1.5), 0)
        XCTAssertEqual(GeneralModelBudget.seconds(modelLimit: 4.0, remaining: 0), 0)
    }

    func testCleanupClockReportsTimeLeftOnlyInsideItsScope() async {
        XCTAssertNil(CleanupClock.secondsLeft())
        let end = CFAbsoluteTimeGetCurrent() + 3
        let left = await CleanupClock.$endsAt.withValue(end) {
            await Task { CleanupClock.secondsLeft() }.value
        }
        XCTAssertNotNil(left)
        XCTAssertLessThanOrEqual(left ?? 99, 3)
        XCTAssertGreaterThan(left ?? 0, 2)
    }
}

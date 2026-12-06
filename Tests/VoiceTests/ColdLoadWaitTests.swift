import XCTest
@testable import Voice

final class ColdLoadWaitTests: XCTestCase {
    func testFreshLoadIsNotWaitedFor() {
        // A load that has just begun and takes about 9 s is not worth 2.5 s of waiting.
        XCTAssertEqual(ColdLoadWait.seconds(cap: 2.5, loadElapsed: 0, expectedLoad: 9), 0)
        XCTAssertEqual(ColdLoadWait.seconds(cap: 2.5, loadElapsed: nil, expectedLoad: 9), 0)
        XCTAssertEqual(ColdLoadWait.seconds(cap: 1.5, loadElapsed: 0.3, expectedLoad: 8), 0)
    }

    func testLoadAboutToFinishIsWaitedForUpToTheCap() {
        let wait = ColdLoadWait.seconds(cap: 2.5, loadElapsed: 7.5, expectedLoad: 9)
        XCTAssertGreaterThan(wait, 1.4)
        XCTAssertLessThanOrEqual(wait, 2.5)
        XCTAssertEqual(ColdLoadWait.seconds(cap: 1.5, loadElapsed: 7.9, expectedLoad: 8), 0.5, accuracy: 0.001)
    }

    func testOverdueLoadGetsTheFullCap() {
        XCTAssertEqual(ColdLoadWait.seconds(cap: 2.5, loadElapsed: 12, expectedLoad: 9), 2.5)
    }

    func testNoCapOrNoExpectationMeansNoWait() {
        XCTAssertEqual(ColdLoadWait.seconds(cap: 0, loadElapsed: 8, expectedLoad: 9), 0)
        XCTAssertEqual(ColdLoadWait.seconds(cap: 2.5, loadElapsed: 8, expectedLoad: 0), 0)
    }

    func testSmallLoadIsWaitedForFromTheStart() {
        // A 1.2 GB model that loads in 1 s is still worth the short wait.
        XCTAssertEqual(ColdLoadWait.seconds(cap: 1.5, loadElapsed: 0, expectedLoad: 1), 1.4, accuracy: 0.001)
    }
}

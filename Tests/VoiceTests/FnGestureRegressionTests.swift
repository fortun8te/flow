import XCTest
@testable import Voice

@MainActor private final class FnGestureClock {
    var now: TimeInterval = 100
}

@MainActor private final class FnGestureDelegate: HotkeyServiceDelegate {
    weak var service: HotkeyService?
    var starts = 0
    var commits = 0
    var discards = 0
    var locks = 0
    var recording = false
    var stopSynchronously = false

    func hotkeyDidActivate() {
        if service?.isLocked == true {
            recording = false
            commits += 1
            service?.endSessionFromUI()
        } else {
            starts += 1
            recording = true
        }
    }
    func hotkeyDidDeactivate() {
        recording = false
        commits += 1
        if stopSynchronously { service?.endSessionFromUI() }
    }
    func hotkeyDidQuickRelease() { recording = false; discards += 1 }
    func hotkeyDidDoubleTap() { locks += 1; service?.isLocked = true }
}

final class FnGestureRegressionTests: XCTestCase {
    @MainActor private func fixture() -> (HotkeyService, FnGestureDelegate, FnGestureClock) {
        let clock = FnGestureClock()
        let service = HotkeyService(monotonicNow: { clock.now })
        let delegate = FnGestureDelegate()
        delegate.service = service
        service.delegate = delegate
        return (service, delegate, clock)
    }

    /// 30 Nov 2026 log: fn bounced 15 times in 150 ms and Flow locked, ended and restarted five times.
    /// A press that lands within a few ms of the last release is contact bounce, not a second tap.
    @MainActor func testKeyBounceDoesNotLockOrRestart() {
        let (service, delegate, clock) = fixture()
        service.fnKeyDown()
        for _ in 0..<7 {
            clock.now += 0.005
            service.fnKeyUp()
            clock.now += 0.005
            service.fnKeyDown()
        }
        XCTAssertEqual(delegate.starts, 1)
        XCTAssertEqual(delegate.locks, 0)
        XCTAssertEqual(delegate.commits, 0)
        XCTAssertTrue(delegate.recording)
        // A real hold-and-release still commits once.
        clock.now += 0.6
        service.fnKeyUp()
        XCTAssertEqual(delegate.commits, 1)
        XCTAssertFalse(delegate.recording)
    }

    /// A deliberate double tap (gap well above bounce) still locks.
    @MainActor func testRealDoubleTapStillLocksAfterBounceFilter() {
        let (service, delegate, clock) = fixture()
        service.fnKeyDown()
        clock.now += 0.06
        service.fnKeyUp()
        clock.now += 0.08
        service.fnKeyDown()
        XCTAssertEqual(delegate.locks, 1)
    }

    @MainActor func testLateSecondTapCannotLockBeforeOverdueTimerRuns() {
        let (service, delegate, clock) = fixture()
        service.fnKeyDown()
        clock.now += 0.04
        service.fnKeyUp()
        // No run-loop turn: the old discard timer has not executed.
        clock.now += 1
        service.fnKeyDown()
        XCTAssertEqual(delegate.discards, 1)
        XCTAssertEqual(delegate.starts, 2)
        XCTAssertEqual(delegate.locks, 0)
        clock.now += 0.35
        service.fnKeyUp()
        XCTAssertEqual(delegate.commits, 1)
        XCTAssertFalse(delegate.recording)
        service.endSessionFromUI()
    }

    @MainActor func testDoubleTapAndThirdTapKeepOneRecordingAndCommitOnce() {
        let (service, delegate, clock) = fixture()
        service.fnKeyDown()
        clock.now += 0.04
        service.fnKeyUp()
        clock.now += 0.05
        service.fnKeyDown()
        service.fnKeyUp()
        XCTAssertEqual(delegate.starts, 1)
        XCTAssertEqual(delegate.locks, 1)
        XCTAssertTrue(delegate.recording)
        clock.now += 1
        service.fnKeyDown()
        service.fnKeyUp()
        XCTAssertEqual(delegate.commits, 1)
        XCTAssertFalse(delegate.recording)
        XCTAssertFalse(service.isHotkeyActive)
    }

    @MainActor func testExternalStopAllowsTheNextHoldToCommit() {
        let (service, delegate, clock) = fixture()
        service.fnSpacePressed()
        delegate.recording = false
        service.endSessionFromUI()
        service.fnKeyDown()
        clock.now += 0.35
        service.fnKeyUp()
        XCTAssertEqual(delegate.starts, 2)
        XCTAssertEqual(delegate.commits, 1)
        XCTAssertFalse(delegate.recording)
    }

    @MainActor func testStopWhileKeyHeldIgnoresRepeatUntilPhysicalRelease() {
        let (service, delegate, clock) = fixture()
        service.fnKeyDown()
        delegate.recording = false
        service.endSessionFromUI()
        service.fnKeyDown()
        XCTAssertEqual(delegate.starts, 1)
        service.fnKeyUp()
        delegate.stopSynchronously = true
        clock.now += 0.1   // a real new press, not contact bounce
        service.fnKeyDown()
        clock.now += 0.35
        service.fnKeyUp()
        XCTAssertEqual(delegate.starts, 2)
        XCTAssertEqual(delegate.commits, 1)
        XCTAssertFalse(delegate.recording)
        XCTAssertFalse(service.isHotkeyActive)
    }

    @MainActor func testDoubleTapLocksWhenTheMainThreadWasBusy() {
        let (service, delegate, clock) = fixture()
        let tap: any FnKeyTapDelegate = service
        tap.fnKeyDown(at: 100)
        clock.now = 100.384                 // the microphone is up, now the waiting keys arrive
        tap.fnKeyUp(at: 100.09)
        clock.now = 100.404
        tap.fnKeyDown(at: 100.17)
        clock.now = 100.41
        tap.fnKeyUp(at: 100.25)
        XCTAssertEqual(delegate.locks, 1)
        XCTAssertEqual(delegate.commits, 0)
        XCTAssertTrue(delegate.recording)
        clock.now = 110
        tap.fnKeyDown(at: 110)              // one more tap ends it
        XCTAssertEqual(delegate.commits, 1)
    }
}

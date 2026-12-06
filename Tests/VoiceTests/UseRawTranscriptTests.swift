import XCTest
import CoreGraphics
@testable import Voice

/// Control+Command+Z swaps the last polished dictation back to what was said (26 Nov 2026).
final class UseRawTranscriptTests: XCTestCase {
    func testOnlyWhenPolishChangedTheText() {
        var store = LastTranscriptStore()
        store.remember("Hello.", raw: "Hello.")
        XCTAssertFalse(store.shouldHandleUseRaw(isRecording: false))
        store.remember("Hello there.", raw: "hello there")
        XCTAssertTrue(store.shouldHandleUseRaw(isRecording: false))
        XCTAssertFalse(store.shouldHandleUseRaw(isRecording: true))
    }

    func testWorksOnceAndThenPasteLastGivesTheRawText() {
        var store = LastTranscriptStore()
        store.remember("- High\n- Medium", raw: "is it high, medium or low")
        store.markSwappedToRaw()
        XCTAssertFalse(store.shouldHandleUseRaw(isRecording: false))
        XCTAssertEqual(store.text, "is it high, medium or low")
    }

    func testExpiresSoItCannotUndoLaterTyping() {
        var store = LastTranscriptStore()
        store.remember("Polished.", raw: "polished")
        XCTAssertFalse(store.shouldHandleUseRaw(isRecording: false, now: Date().addingTimeInterval(120)))
    }

    func testKeyTapTakesControlCommandZOnlyWhenAvailable() {
        let flags: CGEventFlags = [.maskControl, .maskCommand]
        let yes = PolishKeyTap.decide(keyCode: PolishKeyTap.rawKeyCode, isDown: true, flags: flags,
                                      latch: .init()) { $0 == .useRaw }
        XCTAssertEqual(yes.action, .useRaw)
        XCTAssertTrue(yes.swallow)
        let no = PolishKeyTap.decide(keyCode: PolishKeyTap.rawKeyCode, isDown: true, flags: flags,
                                     latch: .init()) { _ in false }
        XCTAssertNil(no.action)
        XCTAssertFalse(no.swallow)
        let plainUndo = PolishKeyTap.decide(keyCode: PolishKeyTap.rawKeyCode, isDown: true, flags: .maskCommand,
                                            latch: .init()) { _ in true }
        XCTAssertFalse(plainUndo.swallow)
    }
}

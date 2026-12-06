import XCTest
@testable import Voice

/// 28 Nov 2026: "multi line polishing when I do a line break — don't remove the linebreak
/// if it makes sense". The cleanup models join deliberately broken lines; the restoration
/// puts the source's line structure back by word alignment, and stays out when the model
/// restructured too much to align or already kept (or added) the structure itself.
final class LineBreakRestorationTests: XCTestCase {
    func testSpokenLineBreakTheModelJoinedComesBack() {
        XCTAssertEqual(
            LineBreakRestoration.restore(source: "hey john\njust checking in on the build",
                                         edited: "Hey John, just checking in on the build."),
            "Hey John,\njust checking in on the build.")
    }

    func testBlankLineComesBackAsParagraphBreak() {
        XCTAssertEqual(
            LineBreakRestoration.restore(source: "the build is green\nship it after lunch",
                                         edited: "The build is green. Ship it after lunch."),
            "The build is green.\nShip it after lunch.")
        XCTAssertEqual(
            LineBreakRestoration.restore(source: "the build is green\n\nship it after lunch",
                                         edited: "The build is green. Ship it after lunch."),
            "The build is green.\n\nShip it after lunch.")
    }

    func testEveryBreakOfManyLinesComesBack() {
        let source = "fix the bugs\ncall noor\nsend the invoice"
        let edited = "Fix the bugs. Call Noor. Send the invoice."
        XCTAssertEqual(LineBreakRestoration.restore(source: source, edited: edited),
                       "Fix the bugs.\nCall Noor.\nSend the invoice.")
    }

    func testNoOpWhenTheModelKeptTheLines() {
        let edited = "Hey John,\njust checking in on the build."
        XCTAssertEqual(
            LineBreakRestoration.restore(source: "hey john\njust checking in on the build",
                                         edited: edited), edited)
    }

    func testNoOpWhenTheModelAddedStructureOfItsOwn() {
        let source = "three things to do buy milk call noor pay rent"
        let edited = "Three things to do:\n- Buy milk\n- Call Noor\n- Pay rent"
        XCTAssertEqual(LineBreakRestoration.restore(source: source, edited: edited), edited)
    }

    func testNoOpOnASingleLineSource() {
        XCTAssertEqual(LineBreakRestoration.restore(source: "hey john", edited: "Hey John."), "Hey John.")
    }

    func testNoOpWhenTheModelRewroteTooMuchToAlign() {
        let source = "yo so like the thing with the server was totally broken lol"
        let edited = "The server outage has been fully resolved and root-caused."
        XCTAssertEqual(LineBreakRestoration.restore(source: source, edited: edited), edited)
    }

    func testFillerDroppedByTheModelStillAligns() {
        XCTAssertEqual(
            LineBreakRestoration.restore(source: "um send the invoice\ncall noor tomorrow",
                                         edited: "Send the invoice. Call Noor tomorrow."),
            "Send the invoice.\nCall Noor tomorrow.")
    }

    func testNoBreakIsPutInsideAFencedCodeBlock() {
        let source = "```\nline one\nline two\n```"
        let edited = "```\nline one line two\n```"
        // The model joined the code lines; the fence is the author's layout, so nothing goes back inside it.
        XCTAssertEqual(LineBreakRestoration.restore(source: source, edited: edited), edited)
    }

    func testBreakLandsRightWhenTyposSurroundIt() {
        let cases = [
            ("yo\ntihisis a quick test", "Yo this is a quick test", "Yo\nthis is a quick test"),
            ("hey can u chekc\nthe build for me please", "Hey, can you check the build for me please",
             "Hey, can you check\nthe build for me please"),
            ("thanks for teh update\nill chekc it tmrw\nspeak soon mate",
             "Thanks for the update, I'll check it tomorrow, speak soon mate.",
             "Thanks for the update,\nI'll check it tomorrow,\nspeak soon mate."),
            ("hi sam\nthx", "Hi Sam, thanks", "Hi Sam,\nthanks"),
            ("send it to hmi\ntmrw morning", "Send it to him tomorrow morning", "Send it to him\ntomorrow morning"),
        ]
        for (source, edited, expected) in cases {
            XCTAssertEqual(LineBreakRestoration.restore(source: source, edited: edited), expected)
        }
    }

    func testBlankLineShrunkToOneBreakIsWidenedAgain() {
        XCTAssertEqual(
            LineBreakRestoration.restore(source: "yo\n\nthis is a quick test", edited: "Yo\nThis is a quick test"),
            "Yo\n\nThis is a quick test")
    }

    func testOneLostBreakComesBackEvenWhenTheLineCountMatches() {
        XCTAssertEqual(
            LineBreakRestoration.restore(source: "first thing here\nsecond thing here\nthird thing here",
                                         edited: "First thing here\nSecond thing here third thing here"),
            "First thing here\nSecond thing here\nthird thing here")
    }

    // MARK: - Opt+1 wiring

    func testOptOneLayoutRestoresLinesTheModelJoined() {
        XCTAssertEqual(OptOneLayout.apply(source: "buy milk\ncall noor",
                                          edited: "Buy milk. Call Noor."),
                       "Buy milk.\nCall Noor.")
    }

    func testOptOneLayoutKeepsTheJoinWhenTheRewriteCannotAlign() {
        let rewritten = "I have taken care of everything you asked about earlier."
        XCTAssertEqual(OptOneLayout.apply(source: "yo the thing from before is done lol\nor is it",
                                          edited: rewritten),
                       rewritten)
    }
}

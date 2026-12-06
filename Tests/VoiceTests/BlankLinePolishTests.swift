import XCTest
@testable import Voice

/// 29 Nov 2026: "line breaks with an empty line in Flow polishing ... it removes empty lines always".
/// Chromium reports an empty paragraph as nothing ("a\n\nb" reads "a\nb" from AX) in T3 Code and other
/// web composers, so Opt+1 polished the flattened text and pasted it over the user's blank lines. Measured in
/// Chrome 29 Nov: <p>a</p><p><br></p><p>b</p> -> AXValue and AXSelectedText "a\nb". The app's own copy
/// keeps the blank line; Flow now polishes that layout and checks the paste ignoring the AX shortfall.
final class BlankLinePolishTests: XCTestCase {
    func testCopyWithBlankLinesWinsOverFlattenedAXText() {
        XCTAssertEqual(PasteFieldContext.richerLayout(copied: "fix more bugs\n\nfix the pill", axText: "fix more bugs\nfix the pill"),
                       "fix more bugs\n\nfix the pill")
        XCTAssertEqual(PasteFieldContext.richerLayout(copied: "um so first thing\n\n\nuh second thing",
                                                      axText: "um so first thing\n\nuh second thing"),
                       "um so first thing\n\n\nuh second thing")
    }

    func testCopyKeepsTheSelectionsOuterWhitespaceFromAX() {
        XCTAssertEqual(PasteFieldContext.richerLayout(copied: "look into it\n\nalso this\n", axText: "\nlook into it\nalso this "),
                       "\nlook into it\n\nalso this ")
    }

    func testCopyWithDifferentWordsOrNoExtraBreaksIsIgnored() {
        XCTAssertNil(PasteFieldContext.richerLayout(copied: "fix more bugs\n\n@pill.swift", axText: "fix more bugs\npill"))
        XCTAssertNil(PasteFieldContext.richerLayout(copied: "same\ntext", axText: "same\ntext"))
        XCTAssertNil(PasteFieldContext.richerLayout(copied: "a b", axText: "a\n\nb"))
    }

    func testReadBackThatOnlyLosesBlankLinesCountsAsLanded() {
        XCTAssertTrue(PasteFieldContext.sameIgnoringBlankLines("Fix more bugs.\nFix the pill.", "Fix more bugs.\n\nFix the pill."))
        XCTAssertFalse(PasteFieldContext.sameIgnoringBlankLines("fix more bugs\nfix the pill", "Fix more bugs.\n\nFix the pill."))
    }

    func testUndoRangeFollowsWhatTheFieldReports() {
        let expected = "intro\nFix more bugs\n\nFix the pill\nend"
        let field = "intro\nFix more bugs\nFix the pill\nend"
        let found = PolishTransaction.fieldCandidate(readBack: field, expected: expected, location: 6,
                                                     candidate: "Fix more bugs\n\nFix the pill")
        XCTAssertEqual(found?.text, "Fix more bugs\nFix the pill")
        XCTAssertEqual(found?.length, 26)
        XCTAssertNil(PolishTransaction.fieldCandidate(readBack: expected, expected: expected, location: 6, candidate: "x"))
    }

    func testOptOnePipelineKeepsHisBlankLines() {
        let cases: [(String, String, String)] = [
            ("fix more bugs \n\nFix bugs with decision models\nfix bugs with efficiency",
             "Fix more bugs\n\nFix bugs with decision models\nFix bugs with efficiency",
             "Fix more bugs\n\nFix bugs with decision models\nFix bugs with efficiency"),
            ("um so first thing\n\n\nuh second thing here", "So first thing\n\n\nSecond thing here",
             "So first thing\n\n\nSecond thing here"),
            ("todo\n\n- buy milk\n\n- call noor\n\nthanks", "Todo\n\n- Buy milk\n\n- Call Noor\n\nThanks",
             "Todo\n\n- Buy milk\n\n- Call Noor\n\nThanks"),
        ]
        for (source, model, wanted) in cases {
            let judged = OptOneReferee.finish(source: source, model: model, protectedTerms: []).text
            let laid = OptOneLayout.apply(source: source, edited: judged)
            let final = DictationFinalPass.apply(laid)
            let pasted = PasteFieldContext.replacement(final, original: source, kind: .multiLine)
            XCTAssertEqual(pasted.trimmingCharacters(in: .whitespaces), wanted, source)
        }
    }

    func testModelThatJoinedHisParagraphsGetsTheBlankLineBack() {
        let source = "ok so this is the first paragraph\n\nthis is the second one"
        let laid = OptOneLayout.apply(source: source, edited: "Ok so this is the first paragraph. This is the second one.")
        XCTAssertEqual(laid, "Ok so this is the first paragraph.\n\nThis is the second one.")
    }

    func testSpokenParagraphAndLineCommandsWithFillers() {
        let formatter = TextFormatter()
        XCTAssertEqual(formatter.format("so first thing new paragraph second thing new line third thing"),
                       "So first thing\n\nSecond thing\nThird thing.")
        let out = DictationFinalPass.apply(formatter.format("hey noor new paragraph um the build is green new paragraph uh ship it"))
        XCTAssertEqual(out.components(separatedBy: "\n\n").count, 3, out)
        XCTAssertFalse(out.lowercased().contains("um") || out.lowercased().contains(" uh"), out)
    }

    func testDictationPasteKeepsAParagraphBreak() {
        let pasted = CursorPaster.resolvedInsertion("First thought.\n\nSecond thought.", field: nil, selection: nil,
                                                    preFormatted: false, bundleID: "com.t3tools.t3code", fieldKind: .multiLine)
        XCTAssertEqual(pasted, "First thought.\n\nSecond thought.")
    }

    func testChromiumEditorsAreTheOnesThatGetTheCopyCheck() {
        XCTAssertTrue(CursorPaster.flattensBlankLines(bundleID: "com.t3tools.t3code"))
        XCTAssertTrue(CursorPaster.flattensBlankLines(bundleID: "com.google.Chrome"))
        XCTAssertFalse(CursorPaster.flattensBlankLines(bundleID: "com.apple.TextEdit"))
        XCTAssertFalse(CursorPaster.flattensBlankLines(bundleID: nil))
    }
}

import XCTest
@testable import Voice

/// Smart paste (27 Nov 2026): the text is shaped for the field it lands in.
final class PasteFieldContextTests: XCTestCase {
    // MARK: Field kind

    func testRolesDecideTheKind() {
        XCTAssertEqual(PasteFieldContext.kind(.init(role: "AXTextField", bundleID: "com.google.Chrome")), .singleLine)
        XCTAssertEqual(PasteFieldContext.kind(.init(role: "AXSearchField", bundleID: "com.apple.finder")), .singleLine)
        XCTAssertEqual(PasteFieldContext.kind(.init(role: "AXComboBox", bundleID: "com.apple.Safari")), .singleLine)
        XCTAssertEqual(PasteFieldContext.kind(.init(role: "AXTextField", subrole: "AXSearchField", bundleID: nil)), .singleLine)
        XCTAssertEqual(PasteFieldContext.kind(.init(role: "AXTextArea", bundleID: "com.apple.TextEdit")), .multiLine)
        XCTAssertEqual(PasteFieldContext.kind(.init(role: "AXTextArea", bundleID: "com.google.Chrome")), .multiLine)
    }

    func testATextFieldThatAlreadyHoldsLinesIsMultiLine() {
        XCTAssertEqual(PasteFieldContext.kind(.init(role: "AXTextField", bundleID: "x", valueHasLineBreak: true)), .multiLine)
    }

    func testElectronComposersWithoutAFieldAreMultiLine() {
        for app in ["com.t3tools.t3code", "com.openai.codex", "com.tinyspeck.slackmacgap", "com.hnc.Discord",
                    "net.whatsapp.WhatsApp", "com.apple.MobileSMS"] {
            XCTAssertEqual(PasteFieldContext.kind(.init(role: nil, bundleID: app)), .multiLine, app)
            XCTAssertEqual(PasteFieldContext.kind(.init(role: "AXGroup", bundleID: app)), .multiLine, app)
        }
        // A browser without a readable field: unknown, the text is only tidied.
        XCTAssertEqual(PasteFieldContext.kind(.init(role: nil, bundleID: "com.google.Chrome")), .unknown)
        XCTAssertEqual(PasteFieldContext.kind(.init(role: "AXWebArea", bundleID: "com.google.Chrome")), .unknown)
        // A search box inside a chat app is still one line.
        XCTAssertEqual(PasteFieldContext.kind(.init(role: "AXSearchField", bundleID: "com.tinyspeck.slackmacgap")), .singleLine)
    }

    func testChatAppsWhereEnterSends() {
        for app in ["com.apple.MobileSMS", "net.whatsapp.WhatsApp", "com.tinyspeck.slackmacgap", "com.hnc.Discord",
                    "ru.keepcoder.Telegram", "com.t3tools.t3code", "com.openai.codex"] {
            XCTAssertTrue(PasteFieldContext.enterSends(bundleID: app), app)
        }
        XCTAssertFalse(PasteFieldContext.enterSends(bundleID: "com.apple.TextEdit"))
        XCTAssertFalse(PasteFieldContext.enterSends(bundleID: nil))
    }

    func testMultiLineTextIsNeverTypedKeyByKey() {
        // The only typed path (the readback fallback) refuses any line break, so a Return can never be
        // typed into a chat composer; multi-line text always goes in as one Cmd+V block.
        XCTAssertFalse(PasteReadback.canType("first line\nsecond line"))
        XCTAssertFalse(PasteReadback.canType("first line\r\nsecond line"))
        XCTAssertFalse(PasteReadback.canType("first\u{2028}second"))
        XCTAssertTrue(PasteReadback.canType("one line only"))
    }

    // MARK: Single-line fields

    func testSingleLineJoinsParagraphsWithOneSpace() {
        XCTAssertEqual(PasteFieldContext.oneLine("Make sure it works.\n\nThen ship it."), "Make sure it works. Then ship it.")
        XCTAssertEqual(PasteFieldContext.oneLine("first line\nsecond line"), "first line second line")
        XCTAssertEqual(PasteFieldContext.oneLine("Hi Sam,\nthanks for the notes"), "Hi Sam, thanks for the notes")
    }

    func testSingleLineAddsAFullStopWhereABreakEndedASentence() {
        XCTAssertEqual(PasteFieldContext.oneLine("Fix more bugs\nMake sure it is fast"), "Fix more bugs. Make sure it is fast")
        // Not when the line was wrapped mid-sentence.
        XCTAssertEqual(PasteFieldContext.oneLine("We met with\nJohn yesterday"), "We met with John yesterday")
    }

    func testSingleLineDropsListMarkers() {
        XCTAssertEqual(PasteFieldContext.oneLine("Groceries:\n- milk\n- eggs\n- bread"), "Groceries: milk, eggs, bread")
        XCTAssertEqual(PasteFieldContext.oneLine("1. milk\n2. eggs"), "milk, eggs")
        XCTAssertEqual(PasteFieldContext.oneLine("Steps:\n1. Send the draft.\n2. Book the studio."),
                       "Steps: Send the draft. Book the studio.")
        XCTAssertEqual(PasteFieldContext.oneLine("Bring:\n- milk, cold\n- eggs"), "Bring: milk, cold; eggs")
        XCTAssertEqual(PasteFieldContext.oneLine("- milk\n- eggs\nThanks"), "milk, eggs. Thanks")
    }

    func testSingleLineHasNoDoubleSpacesOrTabs() {
        XCTAssertEqual(PasteFieldContext.oneLine("one  two\tthree\n"), "one two three")
        XCTAssertEqual(PasteFieldContext.oneLine("plain text"), "plain text")
    }

    // MARK: Multi-line fields

    func testMultiLineKeepsParagraphsAndAtMostOneBlankLine() {
        XCTAssertEqual(PasteFieldContext.tidyLines("First point.\n\n\n\nSecond point."), "First point.\n\nSecond point.")
        XCTAssertEqual(PasteFieldContext.tidyLines("First.  \nSecond.   "), "First.\nSecond.")
        XCTAssertEqual(PasteFieldContext.tidyLines("Two  spaces  here.\nNext"), "Two spaces here.\nNext")
    }

    func testMultiLineListsAreTightWithOneMarkerStyle() {
        XCTAssertEqual(PasteFieldContext.tidyLines("Groceries:\n- milk\n\n* eggs\n\n• bread"), "Groceries:\n- milk\n- eggs\n- bread")
        XCTAssertEqual(PasteFieldContext.tidyLines("1. first\n1. second\n\n4) third"), "1. first\n2. second\n3. third")
        // A list after a paragraph keeps the paragraph's blank line.
        XCTAssertEqual(PasteFieldContext.tidyLines("Plan:\n\n- a\n- b\n\nThanks"), "Plan:\n\n- a\n- b\n\nThanks")
    }

    func testMultiLineKeepsNestedItemsAndIndentation() {
        let nested = "- outer\n  - inner one\n  - inner two\n- second"
        XCTAssertEqual(PasteFieldContext.tidyLines(nested), nested)
    }

    func testMultiLineKeepsDeliberateEdgeBreaks() {
        XCTAssertEqual(PasteFieldContext.tidyLines("\n\nNew paragraph"), "\n\nNew paragraph")
        XCTAssertEqual(PasteFieldContext.tidyLines("\nNext line"), "\nNext line")
        XCTAssertEqual(PasteFieldContext.tidyLines("Line\r\nOther\r\n"), "Line\nOther\n")
        XCTAssertEqual(PasteFieldContext.tidyLines("\n\n\n"), "\n\n")
    }

    func testCodeEditorsKeepTheTextExactly() {
        let code = "func a() {\n    let  x = 1\n\n\n}"
        XCTAssertEqual(PasteFieldContext.adapt(code, kind: .multiLine, code: true), code)
        XCTAssertEqual(PasteFieldContext.adapt("a\nb", kind: .singleLine, code: true), "a b")
    }

    // MARK: Joining the field's text (CursorPaster.resolvedInsertion)

    private func paste(_ text: String, into field: String, at location: Int? = nil, kind: PasteFieldKind,
                       app: String = "com.apple.TextEdit", preFormatted: Bool = false) -> String {
        let at = location ?? (field as NSString).length
        let selection = NSRange(location: at, length: 0)
        let insertion = CursorPaster.resolvedInsertion(text, field: field, selection: selection, preFormatted: preFormatted,
                                                      bundleID: app, fieldKind: kind)
        return (field as NSString).replacingCharacters(in: selection, with: insertion)
    }

    func testSingleLineFieldGetsOneLineWithTheRightSpace() {
        XCTAssertEqual(paste("Best Linux distro\nfor AI work", into: "search:", kind: .singleLine, app: "com.google.Chrome"),
                       "search: best Linux distro for AI work")
        XCTAssertEqual(paste("Make sure it works.\n\nThen ship it.", into: "", kind: .singleLine, app: "com.google.Chrome"),
                       "Make sure it works. Then ship it.")
    }

    func testMultiLineFieldKeepsLinesAndJoinsCleanly() {
        XCTAssertEqual(paste("First line\nSecond line", into: "Notes: ", kind: .multiLine), "Notes: first line\nSecond line")
        XCTAssertEqual(paste("First line\n\n\nSecond line", into: "", kind: .multiLine), "First line\n\nSecond line")
    }

    func testAListStartsOnItsOwnLine() {
        XCTAssertEqual(paste("- milk\n- eggs", into: "Groceries:", kind: .multiLine), "Groceries:\n- milk\n- eggs")
        XCTAssertEqual(paste("- milk\n- eggs", into: "Groceries:\n", kind: .multiLine), "Groceries:\n- milk\n- eggs")
    }

    func testMultiLineKeepsSeparateNumberedLists() {
        let lists = "1. Wash the filter\n2. Rinse the cover\n\n1. Dry the filter\n2. Refit the cover"
        XCTAssertEqual(paste(lists, into: "Cleaning:", kind: .multiLine), "Cleaning:\n" + lists)
    }

    func testPastedListKeepsTheFollowingLineAndExistingIndentation() {
        XCTAssertEqual(paste("1. Milk\n2. Eggs.", into: "Notes:Thanks", at: 6, kind: .multiLine),
                       "Notes:\n1. Milk\n2. Eggs.\nThanks")
        XCTAssertEqual(paste("- Milk\n- Eggs", into: "Notes:\nThanks", at: 6, kind: .multiLine),
                       "Notes:\n- Milk\n- Eggs\nThanks")
        XCTAssertEqual(paste("- Milk\n  - Oat\n- Eggs", into: "Notes:\n  ", kind: .multiLine),
                       "Notes:\n  - Milk\n    - Oat\n  - Eggs")
        XCTAssertEqual(paste("- Milk\n- Eggs", into: "Pipe ", kind: .multiLine, app: "com.apple.Terminal"),
                       "Pipe - Milk\n- Eggs")
    }

    func testPastedListWithAHeadingKeepsFollowingProseOnItsOwnLine() {
        let list = "Groceries:\n- milk\n- eggs"
        XCTAssertEqual(paste(list, into: "Thanks", at: 0, kind: .multiLine), list + "\nThanks")
        XCTAssertEqual(paste(list, into: "\nThanks", at: 0, kind: .multiLine), list + "\nThanks")
        XCTAssertEqual(paste(list + "\n", into: "Thanks", at: 0, kind: .multiLine), list + "\nThanks")
    }

    func testNoDuplicateOrMissingSpaceAtTheJoin() {
        XCTAssertEqual(paste(" more words", into: "Some text ", kind: .multiLine), "Some text more words")
        XCTAssertEqual(paste("More words", into: "Some text", kind: .multiLine), "Some text more words")
        XCTAssertEqual(paste("More words", into: "Line one\n", kind: .multiLine), "Line one\nMore words")
        XCTAssertEqual(paste("More words", into: "", kind: .multiLine), "More words")
    }

    func testCapitalAfterASentenceEndOnly() {
        XCTAssertEqual(paste("then ship it", into: "It works.", kind: .multiLine), "It works. Then ship it")
        XCTAssertEqual(paste("then ship it", into: "", kind: .multiLine), "Then ship it")
        XCTAssertEqual(paste("then ship it", into: "Done\n", kind: .multiLine), "Done\nThen ship it")
        XCTAssertEqual(paste("then ship it", into: "Test it", kind: .multiLine), "Test it then ship it")
    }

    func testCapitalisingLeavesSlangLinksAndChatsAlone() {
        XCTAssertEqual(paste("idk maybe later", into: "", kind: .multiLine), "idk maybe later")
        XCTAssertEqual(paste("lol fair", into: "Ok.", kind: .multiLine), "Ok. lol fair")
        XCTAssertEqual(paste("https://example.com is up", into: "", kind: .multiLine), "https://example.com is up")
        XCTAssertEqual(paste("iPhone first", into: "", kind: .multiLine), "iPhone first")
        XCTAssertEqual(paste("sounds good", into: "", kind: .multiLine, app: "com.apple.MobileSMS"), "sounds good")
    }

    func testLowercaseMidSentenceKeepsNamesAndAcronyms() {
        XCTAssertEqual(paste("I think so", into: "Well", kind: .multiLine), "Well I think so")
        XCTAssertEqual(paste("PURE is faster", into: "Now", kind: .multiLine), "Now PURE is faster")
        XCTAssertEqual(paste("The plan works", into: "So", kind: .multiLine), "So the plan works")
        // A name the dictation capitalises again later.
        XCTAssertEqual(paste("Sam said Sam would call", into: "Then", kind: .multiLine), "Then Sam said Sam would call")
        // A name from the vocabulary.
        let insertion = CursorPaster.resolvedInsertion("Kavo sent it", field: "And", selection: NSRange(location: 3, length: 0),
                                                       preFormatted: false, bundleID: "com.apple.TextEdit", fieldKind: .multiLine,
                                                       isProperNoun: { $0 == "Kavo" })
        XCTAssertEqual(insertion, " Kavo sent it")
    }

    func testPreformattedTextKeepsItsCasingButStillGetsOneLine() {
        XCTAssertEqual(paste("then ship it", into: "", kind: .multiLine, preFormatted: true), "then ship it")
        XCTAssertEqual(paste("One.\nTwo.", into: "", kind: .singleLine, preFormatted: true), "One. Two.")
    }

    // MARK: Opt+1 replacement

    func testReplacementKeepsTheSelectionsOuterWhitespace() {
        XCTAssertEqual(PasteFieldContext.replacement("Properly working etc", original: "porperly wokring etc etc "),
                       "Properly working etc ")
        XCTAssertEqual(PasteFieldContext.replacement("Fix it", original: " fix ti\n"), " Fix it\n")
        XCTAssertEqual(PasteFieldContext.replacement("Fix it\n\n", original: "fix ti"), "Fix it")
    }

    func testReplacementKeepsTheSelectionsLineEndings() {
        XCTAssertEqual(PasteFieldContext.replacement("One.\nTwo.", original: "one\r\ntwo\r\n"), "One.\r\nTwo.\r\n")
        XCTAssertEqual(PasteFieldContext.replacement("One.\n\nTwo.", original: "one\n\ntwo"), "One.\n\nTwo.")
        XCTAssertEqual(PasteFieldContext.replacement("One.\nTwo.", original: "one\u{2028}two"), "One.\u{2028}Two.")
    }

    func testReplacementInASingleLineFieldStaysOneLine() {
        // OptOneLayout may break one long block into paragraphs; a web <input> would glue them.
        XCTAssertEqual(PasteFieldContext.replacement("Do this first.\n\nThen that.", original: "do this frist. then that",
                                                     kind: .singleLine), "Do this first. Then that.")
        XCTAssertEqual(PasteFieldContext.replacement("Do this first.\n\nThen that.", original: "do this frist. then that",
                                                     kind: .multiLine), "Do this first.\n\nThen that.")
    }

    // MARK: Readback comparisons

    func testEditorsThatStoreSpacesDifferentlyStillMatch() {
        XCTAssertTrue(PasteFieldContext.sameFieldText("Fix it\u{00A0}", "Fix it "))
        XCTAssertTrue(PasteFieldContext.sameFieldText("a\r\nb", "a\nb"))
        XCTAssertTrue(PasteFieldContext.sameFieldText("a\u{2028}b", "a\nb"))
        XCTAssertFalse(PasteFieldContext.sameFieldText("Fix it", "Fix it "))
        XCTAssertFalse(PasteFieldContext.sameFieldText("fix it", "Fix it"))
    }

    func testSelectionLinesUpOnlyAtTheSameLength() {
        XCTAssertTrue(PasteFieldContext.selectionLinesUp(rangeText: "two\u{00A0}words ", selectedText: "two words "))
        XCTAssertTrue(PasteFieldContext.selectionLinesUp(rangeText: "same", selectedText: "same"))
        // CRLF in the value but LF in the selection: different lengths, the range cannot be trusted.
        XCTAssertFalse(PasteFieldContext.selectionLinesUp(rangeText: "a\r\nb", selectedText: "a\nb"))
        XCTAssertFalse(PasteFieldContext.selectionLinesUp(rangeText: "other", selectedText: "words"))
    }
}

import Foundation
import Testing
@testable import Voice

/// The recogniser may still change an earlier comma or capital. That must not make the line blink.
@Suite("Live words on the pill")
struct PillLiveLineTests {
    @Test("Only new words come in")
    func newWords() {
        let line = PillLiveLine("please send the file").taking("please send the file now")
        #expect(line.added == " now")
    }

    @Test("A corrected word changes in place and brings nothing back in")
    func corrections() {
        let line = PillLiveLine("the train leaves add").taking("The train leaves at nine")
        #expect(line.added == " nine")
        #expect(PillLiveLine("we can wait").taking("we can wait.").added.isEmpty)
    }

    @Test("Fewer or no words are fine")
    func shorter() {
        #expect(PillLiveLine("one two three").taking("one two").added.isEmpty)
        #expect(PillLiveLine("one two").taking("").added.isEmpty)
    }

    @Test("The newest words stay where they are when an early one changes")
    func slide() {
        let old = PillLiveLine("the train leaves add nine"), next = old.taking("The train leaves at nine every day")
        #expect(next.slide(from: old) { CGFloat($0.count) } == 10)
        let end = PillLiveLine("we can wai"), fixed = end.taking("we can wait here")
        #expect(fixed.slide(from: end) { CGFloat($0.count) } == 6)
    }

    @Test("A word more further back does not bring the newest word in again")
    func earlyInsertion() {
        let old = PillLiveLine("so the mail goes out"), next = old.taking("so when the mail goes out")
        #expect(next.added.isEmpty)
        #expect(next.slide(from: old) { CGFloat($0.count) } == 0)
    }

    @Test("A doubt of one look is never shown, and new words do not wait for it")
    func doubts() {
        var live = LiveSteady()
        #expect(live.take("Hey").isEmpty)
        #expect(live.take("So").isEmpty)
        #expect(live.take("So, the") == "So, the")
        // Only the newest word is heard differently: that shows at once.
        #expect(live.take("So, when the mail goes") == "So, when the mail goes")
        #expect(live.take("So, the mail goes") == "So, when the mail goes")
        #expect(live.take("So, when the mail goes out") == "So, when the mail goes out")
        #expect(live.take("So, the mail goes out today") == "So, when the mail goes out today")
        // Heard twice: it is meant.
        #expect(live.take("So, the mail goes out today") == "So, the mail goes out today")
        // The newest word goes and comes back, and older words keep their commas.
        #expect(live.take("So, the mail goes out") == "So, the mail goes out today")
        #expect(live.take("So the mail goes out today and") == "So, the mail goes out today and")
        #expect(LiveWords.shown("Really?") == "Really")
    }

    @Test("Minutes of text only send their end through the rules")
    func endOfLongText() {
        var from = 0
        let text = Array(repeating: "word", count: 400).joined(separator: " ")
        let first = LiveWords.end(of: text, from: &from)
        #expect(first.count < 620 && text.hasSuffix(first) && first.hasPrefix("word"))
        let held = from
        _ = LiveWords.end(of: text + " more", from: &from)
        #expect(from == held)
        #expect(LiveWords.end(of: "new take", from: &from) == "new take" && from == 0)
    }
}

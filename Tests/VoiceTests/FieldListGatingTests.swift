// VOICE — Field-list backtick gating tests
// ============================================================
// detectAndMarkFieldLists wraps comma-separated identifier lists in
// backticks so the polish stage emits inline code. Weak triggers
// ("with", "has", "includes", ...) used to over-fire on prose
// ("a smoothie with banana, apple, and yogurt" got backticked).
// They now require a schema-like signal in the same sentence.
// ============================================================

import Testing
import Foundation
@testable import Voice

@Suite("Field-list backtick gating")
struct FieldListGatingTests {

    private func makeFormatter() -> TextFormatter {
        TextFormatter(config: TextFormatterConfig())
    }

    @Test("prose list after a weak trigger is not backticked")
    func proseListNotBackticked() {
        let got = makeFormatter().format("a smoothie with banana, apple, and yogurt")
        #expect(!got.contains("`"), "Prose list got backticked: \(got)")
    }

    @Test("strong trigger backticks without any signal")
    func strongTriggerStillFires() {
        let got = makeFormatter().format("the users table with user_id, created_at, and status")
        // Casing-agnostic: this test pins the backticking, not the token form.
        #expect(got.lowercased().contains("`user_id`"), "Schema list lost its backticks: \(got)")
    }

    @Test("weak trigger fires when the sentence has a schema signal")
    func weakTriggerWithSignalFires() {
        let got = makeFormatter().format("the user table has name, email, and phone")
        #expect(got.lowercased().contains("`name`"), "Gated trigger did not fire with signal: \(got)")
    }

    @Test("weak trigger stays quiet on a signal-free sentence")
    func weakTriggerWithoutSignalStaysQuiet() {
        let got = makeFormatter().format("the recipe includes flour, sugar, and butter")
        #expect(!got.contains("`"), "Prose list got backticked without a signal: \(got)")
    }

    @Test("capitalization keeps backticked code tokens in their exact form")
    func backticksKeepCodeForm() {
        let got = makeFormatter().format("done. `user_id` is the key")
        #expect(got.contains("`user_id`"), "Code token got capitalized: \(got)")
        #expect(!got.contains("`User_id`"), "Code token got capitalized: \(got)")
    }
}

import Foundation
import XCTest
@testable import Voice

final class DictionarySafetyRegressionTests: XCTestCase {
    private func judge() -> AutoDictionary.WordJudge {
        AutoDictionary.WordJudge(count: { ["because", "the", "tea"].contains($0.lowercased()) ? 10_000_000 : nil },
                                 isKnown: { ["because", "the", "tea"].contains($0.lowercased()) })
    }

    private func temporaryStore() throws -> (AutoDictionary, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (AutoDictionary(directory: dir, settings: nil), dir)
    }

    func testRepeatedChecksOfOnePasteAreOneSighting() throws {
        let (store, dir) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let operation = UUID()
        for _ in 0..<2 {
            store.observe(before: "it broke becuase yesterday", after: "it broke because yesterday",
                          source: .dictationEdit, operation: operation, judge: judge())
        }
        XCTAssertEqual(store.entry(heard: "becuase", written: "because")?.count, 1)
        // A spelling typed in the field goes live on that one sighting.
        XCTAssertEqual(store.liveSpellings()["becuase"], "because")
        store.observe(before: "it broke becuase yesterday", after: "it broke because yesterday",
                      source: .dictationEdit, operation: UUID(), judge: judge())
        XCTAssertEqual(store.liveSpellings()["becuase"], "because")
    }

    func testUndoOfOneKeptPolishPreservesIndependentCorrections() throws {
        let (store, dir) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let before = "it broke becuase yesterday", after = "it broke because yesterday"
        store.observe(before: before, after: after, source: .dictationEdit, operation: UUID(), judge: judge())
        store.observe(before: before, after: after, source: .dictationEdit, operation: UUID(), judge: judge())
        let polish = UUID()
        store.observe(before: before, after: after, source: .opt1Kept, operation: polish, judge: judge())
        store.observeUndo(original: before, candidate: after, operation: polish)
        XCTAssertEqual(store.entry(heard: "becuase", written: "because")?.count, 2)
        XCTAssertEqual(store.liveSpellings()["becuase"], "because")
    }

    func testLearnedCorrectionOverridesBundledCorrection() throws {
        let (store, dir) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        for _ in 0..<2 {
            store.observe(before: "make teh please", after: "make tea please",
                          source: .dictationEdit, operation: UUID(), judge: judge())
        }
        XCTAssertEqual(TypoRepair.personalDictionary["teh"], "the")
        XCTAssertEqual(store.liveSpellings()["teh"], "tea")
        XCTAssertEqual(TypoRepair.currentPersonalDictionary(learned: store)["teh"], "tea")
    }

    func testOverlayRebuildsFromPrimaryAfterFailure() throws {
        let (store, dir) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: store.overlayURL, withIntermediateDirectories: true)
        for _ in 0..<2 {
            store.observe(before: "it broke becuase yesterday", after: "it broke because yesterday",
                          source: .dictationEdit, operation: UUID(), judge: judge())
        }
        XCTAssertEqual(store.liveSpellings()["becuase"], "because")
        try FileManager.default.removeItem(at: store.overlayURL)
        let reloaded = AutoDictionary(directory: dir, settings: nil)
        XCTAssertEqual(reloaded.liveSpellings()["becuase"], "because")
        let overlay = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: reloaded.overlayURL))
        XCTAssertEqual(overlay["becuase"], "because")
    }

    func testSeedDoesNotTreatDeliveryAsAnApprovedCorrection() throws {
        let (store, dir) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let evidenceDir = dir.appendingPathComponent("opt1-evidence")
        try FileManager.default.createDirectory(at: evidenceDir, withIntermediateDirectories: true)
        let row: [String: Any] = ["outcome": "applied", "operationID": UUID().uuidString,
                                  "input": "it broke becuase yesterday", "proposedOutput": "it broke because yesterday",
                                  "verifiedTrainingTarget": false]
        let data = try JSONSerialization.data(withJSONObject: row)
        try data.write(to: evidenceDir.appendingPathComponent("attempts.jsonl"))
        let report = AutoDictionarySeed.run(into: store, judge: judge(),
                                            wispr: dir.appendingPathComponent("missing.sqlite"), voice: dir)
        XCTAssertEqual(report.opt1Kept, 0)
        XCTAssertTrue(store.allEntries().isEmpty)
    }

    func testOneKeptPolishDoesNotActivateAReplacement() throws {
        let (store, dir) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        store.observe(before: "it broke becuase yesterday", after: "it broke because yesterday",
                      source: .opt1Kept, operation: UUID(), judge: judge())
        XCTAssertEqual(store.entry(heard: "becuase", written: "because")?.status, .pending)
        XCTAssertTrue(store.liveSpellings().isEmpty)
    }

    func testLegacyModelOnlyNameIsRetainedButNotUsed() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let entry = AutoDictionaryEntry(heard: "zorvex", written: "Zorvexa", kind: .name, status: .live,
            count: 2, undos: 0, firstSeen: now, lastSeen: now, liveSince: now, removedAt: nil,
            replaces: true, examples: [], sources: [AutoDictionary.Source.opt1Kept.rawValue: 2])
        struct Fixture: Encodable { let version = 1; let entries: [AutoDictionaryEntry] }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(Fixture(entries: [entry])).write(to: dir.appendingPathComponent("auto-dictionary.json"))
        let store = AutoDictionary(directory: dir, settings: nil)
        XCTAssertEqual(store.entry(heard: "zorvex", written: "Zorvexa")?.status, .pending)
        XCTAssertTrue(store.liveNames().isEmpty)
        XCTAssertTrue(store.liveReplacements().isEmpty)
    }

    func testUndoOfRejectedPolishDoesNotEraseRemovedCorrection() throws {
        let (store, dir) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let before = "it broke becuase yesterday", after = "it broke because yesterday"
        for _ in 0..<2 { store.observe(before: before, after: after, source: .dictationEdit, operation: UUID(), judge: judge()) }
        store.observeUndo(original: before, candidate: after)
        store.remove(written: "because")
        let op = UUID()
        store.observe(before: before, after: after, source: .opt1Kept, operation: op, judge: judge())
        store.observeUndo(original: before, candidate: after, operation: op)
        XCTAssertEqual(store.entry(heard: "becuase", written: "because")?.status, .removed)
        store.observe(before: before, after: after, source: .dictationEdit, operation: UUID(), judge: judge())
        XCTAssertEqual(store.entry(heard: "becuase", written: "because")?.status, .removed)
    }

    func testIndependentWritersKeepEachOthersCorrections() throws {
        let (first, dir) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let second = AutoDictionary(directory: dir, settings: nil)
        first.observe(before: "it broke becuase yesterday", after: "it broke because yesterday", source: .dictationEdit, judge: judge())
        second.observe(before: "make teh please", after: "make tea please", source: .dictationEdit, judge: judge())
        let reloaded = AutoDictionary(directory: dir, settings: nil)
        XCTAssertNotNil(reloaded.entry(heard: "becuase", written: "because"))
        XCTAssertNotNil(reloaded.entry(heard: "teh", written: "tea"))
    }

    func testConcurrentWritersDoNotLoseSightings() throws {
        let (first, dir) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let second = AutoDictionary(directory: dir, settings: nil)
        let wordJudge = judge()
        DispatchQueue.concurrentPerform(iterations: 20) { i in
            let store = i.isMultiple(of: 2) ? first : second
            store.observe(before: "it broke becuase yesterday", after: "it broke because yesterday",
                          source: .dictationEdit, operation: UUID(), judge: wordJudge)
        }
        let reloaded = AutoDictionary(directory: dir, settings: nil)
        XCTAssertEqual(reloaded.entry(heard: "becuase", written: "because")?.count, 20)
    }

    func testSamePasteCannotRelearnAnUndoneCorrectionInReverse() throws {
        let (store, dir) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        store.observePair(heard: "zorvik", written: "Zorvexa", source: .dictationEdit, judge: judge())
        XCTAssertEqual(store.entry(heard: "zorvik", written: "Zorvexa")?.status, .live)
        let op = UUID()
        store.observe(before: "say Zorvexa please", after: "say zorvik please", source: .dictationEdit, operation: op, judge: judge())
        store.observe(before: "say Zorvexa please now", after: "say zorvik please now", source: .dictationEdit, operation: op, judge: judge())
        XCTAssertNil(store.entry(heard: "Zorvexa", written: "zorvik"))
    }

    func testRepeatedModelEditsNeedAnIndependentCorrection() throws {
        let (store, dir) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let before = "say zorvik please", after = "say Zorvexa please"
        let first = UUID(), second = UUID()
        store.observe(before: before, after: after, source: .opt1Kept, operation: first, judge: judge())
        store.observe(before: before, after: after, source: .opt1Kept, operation: second, judge: judge())
        XCTAssertEqual(store.entry(heard: "zorvik", written: "Zorvexa")?.count, 2)
        XCTAssertEqual(store.entry(heard: "zorvik", written: "Zorvexa")?.status, .pending)
        XCTAssertFalse(store.liveNames().contains("Zorvexa"))
        store.observeUndo(original: before, candidate: after, operation: second)
        XCTAssertEqual(store.entry(heard: "zorvik", written: "Zorvexa")?.status, .pending)
        store.observe(before: before, after: after, source: .dictationEdit, operation: UUID(), judge: judge())
        XCTAssertTrue(store.liveNames().contains("Zorvexa"))
    }

    func testModelCannotUndoAConfirmedName() throws {
        let (store, dir) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        store.observePair(heard: "zorvik", written: "Zorvexa", source: .dictationEdit, judge: judge())
        store.observe(before: "say Zorvexa please", after: "say zorvik please",
                      source: .opt1Kept, operation: UUID(), judge: judge())
        XCTAssertEqual(store.entry(heard: "zorvik", written: "Zorvexa")?.status, .live)
        XCTAssertNil(store.entry(heard: "Zorvexa", written: "zorvik"))
    }

    func testLearnedNameWinsOverBuiltInAndCacheUsesCorrectStore() throws {
        let (first, dir) = try temporaryStore()
        let (second, otherDir) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: otherDir) }
        first.observePair(heard: "quen", written: "Quenta", source: .dictationEdit, judge: judge())
        second.observePair(heard: "quen", written: "Quenix", source: .dictationEdit, judge: judge())
        XCTAssertEqual(ProperNounVocabulary.applyHeardNameFixesUsing("ask quen", learned: first), "ask Quenta")
        XCTAssertEqual(ProperNounVocabulary.applyHeardNameFixesUsing("ask quen", learned: second), "ask Quenix")
    }

    func testConflictingCorrectionsAlsoBlockBundledDefaults() throws {
        let (store, dir) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        for _ in 0..<2 {
            store.observePair(heard: "teh", written: "tea", source: .dictationEdit, judge: judge())
            store.observePair(heard: "teh", written: "the", source: .dictationEdit, judge: judge())
        }
        store.observePair(heard: "quen", written: "Quenta", source: .dictationEdit, judge: judge())
        store.observePair(heard: "quen", written: "Quenix", source: .dictationEdit, judge: judge())
        XCTAssertNil(TypoRepair.currentPersonalDictionary(learned: store)["teh"])
        XCTAssertEqual(ProperNounVocabulary.applyHeardNameFixesUsing("ask quen", learned: store), "ask quen")
    }

    func testPolishPreservesOrviaWhenModelSaysRadio() {
        let result = OptOneReferee.finish(source: "Open Orvia browser", model: "Open radio browser",
                                          protectedTerms: ["Orvia"], wait: true)
        XCTAssertEqual(result.text, "Open Orvia browser")
    }

    func testHistoryImportDoesNotCountOneDictationOrReplayTwice() throws {
        let (store, dir) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let training = dir.appendingPathComponent("training")
        try FileManager.default.createDirectory(at: training, withIntermediateDirectories: true)
        let row: [String: Any] = ["kind": "edit", "id": "same-dictation", "correctionEvidence": "boundedUTF16",
                                  "finalText": "it broke becuase yesterday", "editedField": "it broke because yesterday",
                                  "recordedAt": "2026-11-30T12:00:00Z"]
        let encoded = try JSONSerialization.data(withJSONObject: row)
        var rows = Data(); rows.append(encoded); rows.append(10); rows.append(encoded); rows.append(10)
        try rows.write(to: training.appendingPathComponent("dictations.jsonl"))
        let missing = dir.appendingPathComponent("missing.sqlite")
        _ = AutoDictionarySeed.run(into: store, judge: judge(), wispr: missing, voice: dir)
        XCTAssertEqual(store.entry(heard: "becuase", written: "because")?.count, 1)
        let reloaded = AutoDictionary(directory: dir, settings: nil)
        let replay = AutoDictionarySeed.run(into: reloaded, judge: judge(), wispr: missing, voice: dir)
        XCTAssertTrue(replay.skipped)
        XCTAssertEqual(reloaded.entry(heard: "becuase", written: "because")?.count, 1)
    }
    func testUnreadableDictionaryIsNotOverwritten() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("auto-dictionary.json")
        let broken = Data("{incomplete".utf8)
        try broken.write(to: url)
        let store = AutoDictionary(directory: dir, settings: nil)
        store.removeAll()
        XCTAssertEqual(try Data(contentsOf: url), broken)
    }

    func testExcludedNamesAreCaseInsensitive() {
        let name = "dictionary-exclusion-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(["Orvia"], forKey: ProperNounVocabulary.excludedTermsKey)
        XCTAssertTrue(ProperNounVocabulary.excludedTerms(defaults: defaults).contains("orvia"))
    }
}

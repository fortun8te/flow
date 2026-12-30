// AutoDictionary.swift
//
//
//
//
//
// REVIEW: the whole store is plain JSON at VOICE/auto-dictionary.json, each entry with its examples, count
// and dates. A short copy goes to Flow's settings (`voice.autoDictionary`) so PURE can show the list.

import Foundation
import Darwin

struct AutoDictionaryEntry: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case name, spelling, phrase, soundAlike }
    enum Status: String, Codable, Sendable { case pending, live, removed }

    struct Example: Codable, Equatable, Sendable {
        var before: String
        var after: String
        var source: String
        var at: Date
    }

    var heard: String
    var written: String
    var kind: Kind
    var status: Status
    /// Independent sightings that counted.
    var count: Int
    var undos: Int
    var firstSeen: Date
    var lastSeen: Date
    var liveSince: Date?
    var removedAt: Date?
    /// Text replacement heard -> written is applied. False when the heard form is an ordinary word on its
    /// own ("trigger" -> "Illustrator"): then only the written name is boosted.
    var replaces: Bool
    var examples: [Example]
    var sources: [String: Int]

    var key: String { AutoDictionary.key(heard, written) }
}

final class AutoDictionary: @unchecked Sendable {
    enum Source: String, Sendable {
        case dictationEdit = "dictation edit"
        case opt1Kept = "Opt+1 kept"
        case recurringName = "recurring name"
        case wisprEdit = "Wispr edit"
        case wisprDictionary = "Wispr dictionary"
        case flowHistory = "Flow history"

        var isOwnEdit: Bool { self == .dictationEdit || self == .wisprEdit || self == .wisprDictionary || self == .flowHistory }
    }

    enum Rules {
        static let ownNameSightings = 1
        static let sightings = 2
        static let recurringNameSightings = 3
        static let maxLive = 300
        static let maxPending = 400
        static let maxExamples = 3
        /// Bumped when admission rules get stricter.
        static let revision = 4
        /// Swaps that teach something, per edit.
        static let maxPairsPerObservation = 8
        static let pendingDecaySeconds: TimeInterval = 60 * 86_400
        static let undoCooldownSeconds: TimeInterval = 30 * 86_400
        static let permanentUndos = 2
        /// words.txt count at or above this is an everyday word (about 5 per million): "pale", "trigger", "fig".
        static let commonCount: Double = 2_000_000
        /// Below this a lexicon word is rare enough to be a typo of a common one ("bette" is not).
        static let rareCount: Double = 50_000
        /// Share of tokens a fix may touch before it counts as a rewrite.
        static let maxChangedShare = 0.4
        static let exampleChars = 140
        /// Everyday words that are never learned, also when the word list is missing.
        static let everyday: Set<String> = [
            "the", "and", "but", "for", "are", "was", "were", "you", "your", "they", "them", "this", "that",
            "with", "from", "have", "has", "had", "not", "what", "when", "where", "who", "why", "how", "all",
            "any", "can", "could", "would", "should", "will", "just", "like", "about", "into", "than", "then",
            "there", "their", "here", "some", "more", "most", "much", "many", "want", "need", "make", "made",
            "take", "come", "going", "yes", "yeah", "okay", "well", "actually", "maybe", "really", "today",
            "now", "thing", "things", "stuff", "good", "great", "nice", "bad", "sure", "right", "left", "very",
            "also", "even", "still", "back", "over", "again", "kind", "sort", "look", "said", "tell", "think",
            "know", "feel", "work", "start", "empty", "smaller", "pale", "pill", "test", "better",
        ]
    }

    /// One promotion or removal, for the toast and the tests.
    struct Event: Equatable, Sendable {
        enum Change: String, Sendable { case promoted, removed }
        let change: Change
        let heard: String
        let written: String
        let kind: AutoDictionaryEntry.Kind
    }

    /// A word-level swap found between two texts.
    struct Pair: Equatable, Sendable {
        let heard: String
        let written: String
        /// The written side opens a sentence, so its capital proves nothing.
        let writtenAtSentenceStart: Bool
    }

    /// What Flow knows about a word, from the bundled frequency list.
    struct WordJudge: Sendable {
        /// Count in words.txt; nil when the word is not listed.
        var count: @Sendable (String) -> Double?
        /// Listed, an inflection, a contraction or Flow's own slang.
        var isKnown: @Sendable (String) -> Bool

        static func lexicon(wait: Bool) -> WordJudge? {
            guard let lex = TypoRepair.shared.lexicon(wait: wait) else { return nil }
            let total = lex.totalCount
            return WordJudge(
                count: { w in lex.logFrequency[w.lowercased()].map { Double(exp($0)) * total } },
                isKnown: { w in TypoRepair.shared.isKnown(w, lexicon: lex, userKeys: [:]) })
        }
    }

    static let shared = AutoDictionary(directory: defaultDirectory)

    static var defaultDirectory: URL {
        let env = ProcessInfo.processInfo.environment
        if let override = env["FLOW_AUTODICT_DIR"] { return URL(fileURLWithPath: override, isDirectory: true) }
        if env["XCTestConfigurationFilePath"] != nil || NSClassFromString("XCTestCase") != nil {
            return FileManager.default.temporaryDirectory.appendingPathComponent("flow-autodict-tests-\(getpid())", isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("VOICE", isDirectory: true)
    }

    static let settingsKey = "voice.autoDictionary"

    let storeURL: URL
    let overlayURL: URL
    /// Where the short review list goes. nil: not mirrored (CLI tools).
    private let settings: UserDefaults?
    private let lock = NSRecursiveLock()
    private var entries: [String: AutoDictionaryEntry] = [:]
    private var loadedStamp: Date?
    private var storeUnreadable = false
    private var historySeeded = false
    private var checkedAt = Date.distantPast
    /// Bumped on every change; consumers cache on it.
    private(set) var revision = 0
    /// Opt+1 keeps, by operation, so an Undo after the keep can take the sighting back.
    private var keptKeys: [UUID: [String]] = [:]
    /// Repeated field checks of the same paste are one observation, not independent evidence.
    private var observationKeys: [UUID: Set<String>] = [:]
    private var observationOrder: [UUID] = []
    private var suspendSaves = false
    private var mutationDepth = 0
    var judgeProvider: () -> WordJudge? = { WordJudge.lexicon(wait: false) }

    init(directory: URL, settings: UserDefaults? = AutoDictionary.defaultSettings) {
        storeURL = directory.appendingPathComponent("auto-dictionary.json")
        overlayURL = directory.appendingPathComponent("typo_dictionary.user.json")
        self.settings = settings
        mutate(()) { mirrorLocked() }
    }

    static var defaultSettings: UserDefaults? {
        Bundle.main.bundleIdentifier == "com.fortun8te.flow" ? .standard : nil
    }

    static func key(_ heard: String, _ written: String) -> String {
        heard.lowercased() + "\u{2192}" + written.lowercased()
    }

    /// Serialize read-modify-write across Flow and offline tools. A batch keeps this lock for its whole body.
    private func mutate<T>(_ fallback: T, _ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        if mutationDepth > 0 { return body() }
        let directory = storeURL.deletingLastPathComponent()
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        catch { print("[VOICE-AUTODICT] could not access dictionary directory: \(error.localizedDescription)"); return fallback }
        let fd = open(directory.appendingPathComponent("auto-dictionary.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { print("[VOICE-AUTODICT] could not open dictionary lock"); return fallback }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { print("[VOICE-AUTODICT] could not lock dictionary"); return fallback }
        defer { flock(fd, LOCK_UN) }
        mutationDepth += 1
        defer { mutationDepth -= 1 }
        reloadIfChangedLocked(bypassThrottle: true)
        guard !storeUnreadable else { return fallback }
        revalidateLocked()
        return body()
    }

    /// True when an entry learned under looser rules would be refused today, judged from the entry and the examples
    /// it was learned from.
    static func failsCurrentRules(_ entry: AutoDictionaryEntry) -> Bool {
        let heard = entry.heard.lowercased(), written = entry.written.lowercased()
        switch entry.kind {
        case .spelling:
            if normalized(heard).contains("'") { return true }
            if heard.count < 3 || TypoRepair.slang.contains(heard) || shorthand.contains(heard) { return true }
            if isRegionalVariant(heard, written) || ProperNounVocabulary.isAbbreviation(heard) { return true }
        case .name:
            if DictationSoundAlikes.misheardNames.contains(written) { return true }
            if heard == written, shorthand.contains(heard) { return true }
            // Only the first letter changed and the word list doesn't know it: a sentence capital, not a name.
            if heard == written, !hasInnerCapital(entry.written), entry.heard.first?.isLowercase == true,
               entry.examples.allSatisfy({ example in
                   let after = example.after.trimmingCharacters(in: .whitespaces)
                   return after.hasPrefix(entry.written) || after.contains(". " + entry.written) || after.contains("\n" + entry.written)
               }) { return true }
        default:
            return false
        }
        guard !heard.contains(" "), !written.contains(" ") else { return false }
        return entry.examples.contains { example in
            let before = tokens(example.before).map { $0.text.lowercased() }
            let after = tokens(example.after).map { $0.text.lowercased() }
            for i in before.indices where before[i] == heard {
                for j in after.indices where after[j] == written {
                    // The word before or after changed as well, and each pair spells the same letters.
                    if i > 0, j > 0, before[i - 1] != after[j - 1], before[i - 1] + before[i] == after[j - 1] + after[j] { return true }
                    if i + 1 < before.count, j + 1 < after.count, before[i + 1] != after[j + 1],
                       before[i] + before[i + 1] == after[j] + after[j + 1] { return true }
                    // Half of a word that was split in two ("s ession" for "session").
                    if i > 0, before[i - 1] + before[i] == after[j] { return true }
                    if i + 1 < before.count, before[i] + before[i + 1] == after[j] { return true }
                }
            }
            return false
        }
    }

    /// Once per rules revision: drop learned entries that today's rules refuse.
    private func revalidateLocked() {
        guard rulesRevision < Rules.revision else { return }
        let failing = entries.values.filter { $0.status != .removed && Self.failsCurrentRules($0) }
        for entry in failing { entries.removeValue(forKey: entry.key) }
        // Names kept often enough under the new boost rule go live now instead of on their next sighting.
        var promoted = 0
        for (key, var e) in entries where e.status == .pending && Self.isBoostOnlyName(e) {
            e.status = .live; e.liveSince = Date(); entries[key] = e; promoted += 1
        }
        rulesRevision = Rules.revision
        if failing.isEmpty && promoted > 0 { saveLocked(); return }
        // Nothing dropped: nothing to write. The revision goes out with the next real save, and until then
        // the check simply runs again at launch (it is cheap and gives the same answer).
        guard !failing.isEmpty else { return }
        print("[VOICE-AUTODICT] rules revision \(Rules.revision): dropped \(failing.count) entries learned under older rules")
        Telemetry.log("autodict.revalidated", properties: ["dropped": failing.count, "revision": Rules.revision])
        saveLocked()
    }

    // MARK: Reading (hot paths)

    /// Every entry, newest first: the plain review list.
    func allEntries() -> [AutoDictionaryEntry] {
        lock.lock(); defer { lock.unlock() }
        reloadIfChangedLocked()
        return entries.values.sorted { $0.lastSeen > $1.lastSeen }
    }

    func entry(heard: String, written: String) -> AutoDictionaryEntry? {
        lock.lock(); defer { lock.unlock() }
        reloadIfChangedLocked()
        return entries[Self.key(heard, written)]
    }

    private func live(_ kinds: Set<AutoDictionaryEntry.Kind>) -> [AutoDictionaryEntry] {
        lock.lock(); defer { lock.unlock() }
        reloadIfChangedLocked()
        return entries.values.filter { $0.status == .live && kinds.contains($0.kind) }
    }

    /// Learned names and terms: the speech model boosts them and the polish keeps their spelling.
    func liveNames() -> [String] {
        var seen = Set<String>()
        return live([.name, .phrase]).map(\.written).sorted().filter { seen.insert($0.lowercased()).inserted }
    }

    static func isBoostOnlyName(_ e: AutoDictionaryEntry) -> Bool {
        guard e.count >= Rules.recurringNameSightings else { return false }
        return (e.kind == .name && !e.replaces) || e.kind == .spelling
    }

    private static func hasOnlyPolishEvidence(_ entry: AutoDictionaryEntry) -> Bool {
        let polish = Source.opt1Kept.rawValue
        return entry.sources[polish, default: 0] > 0
            && !entry.sources.contains { source, count in source != polish && count > 0 }
    }

    /// A replacement needs two sightings.
    static func autoApplies(_ entry: AutoDictionaryEntry) -> Bool {
        guard !hasOnlyPolishEvidence(entry) else { return false }
        if entry.count >= Rules.sightings { return true }
        return (entry.kind == .name || entry.kind == .spelling)
            && (entry.sources[Source.dictationEdit.rawValue, default: 0] > 0
                || (entry.kind == .name && entry.sources.contains { source, count in
                    count > 0 && Source(rawValue: source)?.isOwnEdit == true
                }))
    }

    /// A trigger with two distinct live destinations has no safe automatic replacement. An entry that has not
    /// earned an automatic rewrite (see `autoApplies`) never takes part, so it cannot hide a confirmed fix either.
    private static func groupedReplacements<S: Sequence>(_ entries: S) -> [String: [AutoDictionaryEntry]]
    where S.Element == AutoDictionaryEntry {
        let candidates = entries.filter {
            $0.status == .live && $0.kind != .soundAlike && $0.replaces && autoApplies($0)
                && $0.heard.lowercased() != $0.written.lowercased()
        }
        return Dictionary(grouping: candidates, by: { $0.heard.lowercased() })
    }

    private static func unambiguousReplacements<S: Sequence>(_ entries: S) -> [AutoDictionaryEntry]
    where S.Element == AutoDictionaryEntry {
        groupedReplacements(entries).values
            .filter { $0.count == 1 }.compactMap(\.first)
            .sorted { $0.heard.lowercased() < $1.heard.lowercased() }
    }

    /// Conflicting confirmed corrections suppress defaults too: neither spelling is safe to apply globally.
    func conflictingReplacementTriggers() -> Set<String> {
        let groups = Self.groupedReplacements(live([.name, .phrase, .spelling]))
        return Set(groups.compactMap { $0.value.count > 1 ? $0.key : nil })
    }

    private func liveUnambiguousReplacements() -> [AutoDictionaryEntry] {
        Self.unambiguousReplacements(live([.name, .phrase, .spelling]))
    }

    /// Learned heard -> written replacements (names and phrases).
    func liveReplacements() -> [(heard: String, written: String)] {
        liveUnambiguousReplacements().filter { $0.kind == .name || $0.kind == .phrase }
            .map { ($0.heard.lowercased(), $0.written) }
    }

    /// Learned misspellings, lowercase keys: the user overlay of the typo dictionary.
    func liveSpellings() -> [String: String] {
        Dictionary(uniqueKeysWithValues: liveUnambiguousReplacements().filter { $0.kind == .spelling }
            .map { ($0.heard.lowercased(), $0.written) })
    }

    /// Learned sound-alike directions, "whether" -> "weather".
    func liveSoundAlikes() -> Set<String> {
        Set(live([.soundAlike]).map(\.key))
    }

    var currentRevision: Int {
        lock.lock(); defer { lock.unlock() }
        reloadIfChangedLocked()
        return revision
    }

    // MARK: Learning

    @discardableResult
    func observe(before: String, after: String, source: Source, now: Date = Date(),
                 operation: UUID? = nil, judge: WordJudge? = nil) -> [Event] {
        guard before != after, let judge = judge ?? judgeProvider() else { return [] }
        let pairs = Self.substitutions(before: before, after: after)
        guard !pairs.isEmpty else { return [] }
        return mutate([]) {
        var events: [Event] = []
        var touched: [String] = []
        var changed = false
        func remember(_ key: String) {
            guard let operation else { return }
            if observationKeys[operation] == nil {
                observationOrder.append(operation)
                if observationOrder.count > 256 {
                    let old = observationOrder.removeFirst()
                    observationKeys.removeValue(forKey: old)
                    keptKeys.removeValue(forKey: old)
                }
            }
            observationKeys[operation, default: []].insert(key)
        }
        var taught = 0
        for pair in pairs {
            // Only swaps that pass `classify` (or undo a learned fix) count toward the limit.
            guard taught < Rules.maxPairsPerObservation else { break }
            let observedKey = Self.key(pair.heard, pair.written)
            if let operation, observationKeys[operation]?.contains(observedKey) == true { continue }
            // Editing a learned fix back is an undo of that fix, never a new fix the other way.
            // (Sound-alikes go both ways in different sentences, so they are only counted.)
            if let reverse = entries[Self.key(pair.written, pair.heard)], reverse.kind != .soundAlike, reverse.status == .live {
                guard source != .opt1Kept else { continue }
                if let e = undoLocked(key: reverse.key, now: now) { events.append(e); changed = true }
                remember(observedKey)
                taught += 1
                continue
            }
            guard let classified = Self.classify(pair, judge: judge) else { continue }
            taught += 1
            // A misspelling is stored lowercase: "Teh" at a sentence start teaches "teh" -> "the".
            let pair = classified.kind == .spelling
                ? Pair(heard: pair.heard.lowercased(), written: pair.written.lowercased(), writtenAtSentenceStart: false) : pair
            let example = AutoDictionaryEntry.Example(before: Self.clip(before, around: pair.heard),
                                                     after: Self.clip(after, around: pair.written),
                                                     source: source.rawValue, at: now)
            let sighting = sightLocked(pair: pair, kind: classified.kind, replaces: classified.replaces,
                                       clearName: classified.clearName, source: source, example: example, now: now)
            guard sighting.counted else { continue }
            if let e = sighting.event { events.append(e) }
            changed = true
            touched.append(Self.key(pair.heard, pair.written))
            remember(observedKey)
        }
        if let operation, source == .opt1Kept, !touched.isEmpty {
            keptKeys[operation, default: []].append(contentsOf: touched)
        }
        if changed { pruneLocked(now: now); saveLocked() }
        return events
        }
    }

    /// A fix known only as the two words (Wispr's dictionary rows): no sentence around it.
    @discardableResult
    func observePair(heard: String, written: String, source: Source, now: Date = Date(), judge: WordJudge? = nil) -> [Event] {
        guard let judge = judge ?? judgeProvider() else { return [] }
        let h = heard.trimmingCharacters(in: .whitespacesAndNewlines), w = written.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty, !w.isEmpty, h != w, h.split(separator: " ").count <= 3, w.split(separator: " ").count <= 3 else { return [] }
        var pair = Pair(heard: h, written: w, writtenAtSentenceStart: false)
        guard let classified = Self.classify(pair, judge: judge) else { return [] }
        if classified.kind == .spelling { pair = Pair(heard: h.lowercased(), written: w.lowercased(), writtenAtSentenceStart: false) }
        return mutate([]) {
        if let reverse = entries[Self.key(w, h)], reverse.kind != .soundAlike, reverse.status == .live { return [] }
        let example = AutoDictionaryEntry.Example(before: h, after: w, source: source.rawValue, at: now)
        let sighting = sightLocked(pair: pair, kind: classified.kind, replaces: classified.replaces,
                                clearName: classified.clearName, source: source, example: example, now: now)
        if sighting.counted { pruneLocked(now: now); saveLocked() }
        return sighting.event.map { [$0] } ?? []
        }
    }

    /// Many observations, one save at the end (the history seed).
    func batch(_ body: () -> Void) {
        mutate(()) {
            suspendSaves = true
            body()
            suspendSaves = false
            saveLocked()
        }
    }

    /// Historical observations may be imported only once; the marker and entries share one atomic save.
    @discardableResult
    func seedHistoryOnce(_ body: () -> Void) -> Bool {
        mutate(false) {
            guard !historySeeded else { return false }
            let previous = entries
            let previousObserved = observationKeys
            let previousOrder = observationOrder
            let previousKept = keptKeys
            suspendSaves = true
            body()
            suspendSaves = false
            historySeeded = true
            guard saveLocked() else {
                entries = previous
                observationKeys = previousObserved
                observationOrder = previousOrder
                keptKeys = previousKept
                historySeeded = false
                return false
            }
            return true
        }
    }

    /// Empties the store (tests).
    func removeAll() {
        mutate(()) {
        entries = [:]
        historySeeded = false
        keptKeys = [:]
        observationKeys = [:]
        observationOrder = []
        saveLocked()
        }
    }

    @discardableResult
    func observeRecurringName(_ name: String, context: String, now: Date = Date(), judge: WordJudge? = nil) -> [Event] {
        guard let judge = judge ?? judgeProvider() else { return [] }
        let word = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isNameLike(word, atSentenceStart: false, judge: judge) else { return [] }
        return mutate([]) {
        let example = AutoDictionaryEntry.Example(before: Self.clip(context, around: word), after: Self.clip(context, around: word),
                                                 source: Source.recurringName.rawValue, at: now)
        let sighting = sightLocked(pair: Pair(heard: word, written: word, writtenAtSentenceStart: false), kind: .name,
                                replaces: false, clearName: false, source: .recurringName, example: example, now: now)
        if sighting.counted { pruneLocked(now: now); saveLocked() }
        return sighting.event.map { [$0] } ?? []
        }
    }

    /// Opt+1 Undo: every learned fix the undone edit made is taken out, and a keep it counted is taken back.
    @discardableResult
    func observeUndo(original: String, candidate: String, operation: UUID? = nil, now: Date = Date()) -> [Event] {
        return mutate([]) {
        var events: [Event] = []
        let kept = operation.flatMap { keptKeys.removeValue(forKey: $0) }
        if let keys = kept {
            for key in keys {
                guard var e = entries[key], e.status != .removed else { continue }
                e.count = max(0, e.count - 1)
                e.sources[Source.opt1Kept.rawValue] = max(0, (e.sources[Source.opt1Kept.rawValue] ?? 1) - 1)
                if e.count == 0 { entries[key] = nil }
                else {
                    if e.status == .live && !Self.autoApplies(e) && !Self.isBoostOnlyName(e) {
                        e.status = .pending
                        e.liveSince = nil
                    }
                    entries[key] = e
                }
            }
        }
        for pair in Self.substitutions(before: original, after: candidate) {
            let key = Self.key(pair.heard, pair.written)
            if kept?.contains(key) == true { continue }
            if entries[key]?.status == .live, let e = undoLocked(key: key, now: now) { events.append(e) }
        }
        saveLocked()
        return events
        }
    }

    func remove(written: String, now: Date = Date()) {
        mutate(()) {
        let target = written.lowercased()
        var changed = false
        for (key, var e) in entries where e.written.lowercased() == target && e.status != .removed {
            e.status = .removed
            e.removedAt = now
            e.undos = max(e.undos, Rules.permanentUndos)
            entries[key] = e
            changed = true
        }
        if changed { saveLocked() }
        }
    }

    // MARK: Evidence rules

    private func sightLocked(pair: Pair, kind: AutoDictionaryEntry.Kind, replaces: Bool, clearName: Bool,
                             source: Source, example: AutoDictionaryEntry.Example, now: Date) -> (counted: Bool, event: Event?) {
        let key = Self.key(pair.heard, pair.written)
        var e = entries[key] ?? AutoDictionaryEntry(
            heard: pair.heard, written: pair.written, kind: kind, status: .pending, count: 0, undos: 0,
            firstSeen: now, lastSeen: now, liveSince: nil, removedAt: nil, replaces: replaces, examples: [], sources: [:])
        if e.status == .removed {
            // Out for good after two undos; otherwise back to pending only after the cooldown.
            guard e.undos < Rules.permanentUndos, let at = e.removedAt,
                  now.timeIntervalSince(at) >= Rules.undoCooldownSeconds else { return (false, nil) }
            e.status = .pending
            e.count = 0
            e.removedAt = nil
            e.sources = [:]
        }
        if pair.written != e.written, pair.written.lowercased() == e.written.lowercased() { e.written = pair.written }
        e.count += 1
        e.lastSeen = now
        e.sources[source.rawValue, default: 0] += 1
        if !e.examples.contains(where: { $0.before == example.before && $0.after == example.after }) {
            e.examples.append(example)
            if e.examples.count > Rules.maxExamples { e.examples.removeFirst(e.examples.count - Rules.maxExamples) }
        }
        var event: Event?
        let boostOnlyName = Self.isBoostOnlyName(e)
        // "Quan" beside the known "Qwen" is far more often a slip than a new name: one fix is not enough.
        let needed = e.kind == .name && soundsLikeAKnownNameLocked(e.written)
            ? Rules.recurringNameSightings : Self.needed(kind: e.kind, source: source, clearName: clearName)
        if e.status == .pending, !Self.hasOnlyPolishEvidence(e) || boostOnlyName, e.count >= needed {
            let liveCount = entries.values.filter { $0.status == .live }.count
            if liveCount < Rules.maxLive {
                e.status = .live
                e.liveSince = now
                event = Event(change: .promoted, heard: e.heard, written: e.written, kind: e.kind)
            }
        }
        entries[key] = e
        return (true, event)
    }

    /// Another spelling of a name Flow already writes one way: it sounds the same and differs by two letters at most.
    private func soundsLikeAKnownNameLocked(_ name: String) -> Bool {
        let lower = name.lowercased()
        guard !lower.contains(" "), lower.count >= 4 else { return false }
        let live = entries.values.lazy.filter { $0.status == .live && $0.kind == .name }.map(\.written)
        let known = ProperNounVocabulary.builtInNames.union(live.map { $0.lowercased() })
        guard !known.contains(lower) else { return false }
        let sound = ProperNounVocabulary.soundKey(lower)
        return known.contains {
            abs($0.count - lower.count) <= 2 && ProperNounVocabulary.soundKey($0) == sound
                && LearnedWordRules.editDistance($0, lower) <= 2
        }
    }

    static func needed(kind: AutoDictionaryEntry.Kind, source: Source, clearName: Bool) -> Int {
        if source == .recurringName { return Rules.recurringNameSightings }
        // Phrases, sound-alikes and polish-only evidence still need two.
        if source == .dictationEdit, kind == .name || kind == .spelling { return Rules.ownNameSightings }
        if kind == .name, clearName, source.isOwnEdit { return Rules.ownNameSightings }
        return Rules.sightings
    }

    private func undoLocked(key: String, now: Date) -> Event? {
        guard var e = entries[key] else { return nil }
        let wasLive = e.status == .live
        e.undos += 1
        e.status = .removed
        e.removedAt = now
        e.count = 0
        entries[key] = e
        return wasLive ? Event(change: .removed, heard: e.heard, written: e.written, kind: e.kind) : nil
    }

    private func pruneLocked(now: Date) {
        for (key, e) in entries where e.status == .pending && now.timeIntervalSince(e.lastSeen) > Rules.pendingDecaySeconds {
            entries[key] = nil
        }
        let pending = entries.values.filter { $0.status == .pending }
        if pending.count > Rules.maxPending {
            let drop = pending.sorted { ($0.count, $0.lastSeen) < ($1.count, $1.lastSeen) }.prefix(pending.count - Rules.maxPending)
            for e in drop { entries[e.key] = nil }
        }
    }

    struct Classified: Equatable {
        let kind: AutoDictionaryEntry.Kind
        let replaces: Bool
        let clearName: Bool
    }

    /// The sound-alike groups Flow checks in context (SoundAlikeCheck).
    static let soundAlikeGroups: [[String]] = [
        ["whether", "weather"], ["their", "there", "they're"], ["your", "you're"], ["its", "it's"],
        ["to", "too", "two"], ["then", "than"], ["affect", "effect"], ["lose", "loose"]
    ]

    static func isSoundAlike(_ a: String, _ b: String) -> Bool {
        let x = normalized(a), y = normalized(b)
        return x != y && soundAlikeGroups.contains { $0.contains(x) && $0.contains(y) }
    }

    private static func normalized(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
    }

    private static let negations: Set<String> = [
        "not", "no", "never", "none", "nothing", "nobody", "without", "cannot", "neither", "nor"
    ]

    /// Chat shorthand: neither a misspelling nor a name, whatever capitals it is typed in. Kept apart from
    /// `TypoRepair.slang`, which also lists real product words ("github", "json") that are worth learning.
    static let shorthand: Set<String> = [
        "idk", "bs", "tldr", "afaik", "fyi", "irl", "nvm", "imho", "imo", "iirc", "lmk", "wip", "brb", "ty", "np",
        "idc", "ofc", "jk", "lol", "lmao", "omg", "wtf", "tbh", "ngl", "btw", "asap", "ikr", "yk", "fr", "rn", "smth",
        "im", "ive", "id", "dont", "cant",
    ]

    /// British and American spellings of one word ("analyse" / "analyze", "colour" / "color"). Both are right,
    /// so neither is learned as a fix for the other.
    static func isRegionalVariant(_ a: String, _ b: String) -> Bool {
        guard a != b else { return false }
        let endings = [("ise", "ize"), ("ised", "ized"), ("ises", "izes"), ("ising", "izing"), ("isation", "ization"),
                       ("yse", "yze"), ("ysed", "yzed"), ("ysing", "yzing"), ("our", "or"), ("ours", "ors"),
                       ("re", "er"), ("res", "ers"), ("ogue", "og"), ("lled", "led"), ("lling", "ling"),
                       ("ller", "ler"), ("ence", "ense"), ("mme", "m")]
        func matches(_ x: String, _ y: String) -> Bool {
            endings.contains { british, american in
                x.hasSuffix(british) && y.hasSuffix(american) && x.dropLast(british.count) == y.dropLast(american.count)
                    && x.count - british.count >= 2
            }
        }
        return matches(a, b) || matches(b, a)
    }

    /// Decides what a swap teaches, or nil when it teaches nothing safe.
    static func classify(_ pair: Pair, judge: WordJudge) -> Classified? {
        let heardWords = pair.heard.split(separator: " ").map(String.init)
        let writtenWords = pair.written.split(separator: " ").map(String.init)
        guard !heardWords.isEmpty, !writtenWords.isEmpty else { return nil }
        // Meaning guards: numbers and negations must not change.
        guard digits(pair.heard) == digits(pair.written) else { return nil }
        let negH = heardWords.filter { negations.contains(normalized($0)) || normalized($0).hasSuffix("n't") }.count
        let negW = writtenWords.filter { negations.contains(normalized($0)) || normalized($0).hasSuffix("n't") }.count
        guard negH == negW else { return nil }
        guard MeaningIntegrity.preservesQuantities(original: pair.heard, candidate: pair.written) else { return nil }

        if heardWords.count == 1, writtenWords.count == 1 {
            let h = heardWords[0], w = writtenWords[0]
            if isSoundAlike(h, w) { return Classified(kind: .soundAlike, replaces: false, clearName: false) }
            if h.lowercased() == w.lowercased() {
                // Chat shorthand in capitals ("idk" -> "IDK") is a mood, not a spelling.
                guard !shorthand.contains(h.lowercased()) else { return nil }
                // "rlly" -> "Rlly" at the start of a sentence is the sentence's capital, never a name.
                if pair.writtenAtSentenceStart, !hasInnerCapital(w) { return nil }
                guard isNameLike(w, atSentenceStart: pair.writtenAtSentenceStart, judge: judge) else { return nil }
                return Classified(kind: .name, replaces: false, clearName: hasInnerCapital(w) || !pair.writtenAtSentenceStart)
            }
            if isNameLike(w, atSentenceStart: pair.writtenAtSentenceStart, judge: judge) {
                // A name, not a changed ending or a slip of one letter ("Qwen" -> "Qwens").
                guard LearnedWordRules.isRealChange(from: h, to: w) || hasInnerCapital(w) else { return nil }
                let clear = hasInnerCapital(w) || (w.first?.isUppercase == true && !pair.writtenAtSentenceStart)
                return Classified(kind: .name, replaces: isSafeHeard(h, judge: judge), clearName: clear)
            }
            // A misspelling: the heard form is not a word, the written one is an everyday word close to it.
            let hl = h.lowercased(), wl = w.lowercased()
            let heardIsTypo = !judge.isKnown(hl) || (judge.count(hl) ?? 0) < Rules.rareCount
            // The word list has no counts for contractions, so "let's" looks like a rare typo of "lets".
            guard heardIsTypo, !normalized(hl).contains("'"), h == hl || h == h.prefix(1).uppercased() + hl.dropFirst(),
                  judge.isKnown(wl), (judge.count(wl) ?? 0) >= Rules.rareCount,
                  hl.count >= 3, LearnedWordRules.editDistance(hl, wl) <= max(2, wl.count / 3),
                  !TypoRepair.slang.contains(hl), !shorthand.contains(hl),
                  !isRegionalVariant(hl, wl), !ProperNounVocabulary.isAbbreviation(hl) else { return nil }
            return Classified(kind: .spelling, replaces: true, clearName: false)
        }
        let writtenIsTerm = writtenWords.contains { isNameLike($0, atSentenceStart: false, judge: judge) }
            && writtenWords.count <= 2
        guard writtenIsTerm else { return nil }
        guard pair.heard.lowercased().filter(\.isLetter) != pair.written.lowercased().filter(\.isLetter)
                || hasInnerCapital(pair.written) else {
            return Classified(kind: .phrase, replaces: true, clearName: true)
        }
        let replaces = heardWords.count > 1 || isSafeHeard(heardWords[0], judge: judge)
        return Classified(kind: .phrase, replaces: replaces, clearName: false)
    }

    static func isNameLike(_ word: String, atSentenceStart: Bool, judge: WordJudge) -> Bool {
        if DictationSoundAlikes.misheardNames.contains(word.lowercased()) { return false }
        let letters = word.filter(\.isLetter)
        guard letters.count >= 2 else { return false }
        let lower = word.lowercased()
        guard !LearnedWordRules.functionWords.contains(lower), !Rules.everyday.contains(lower) else { return false }
        if let c = judge.count(lower), c >= Rules.commonCount { return false }
        if hasInnerCapital(word) { return true }
        if word.first?.isUppercase == true, !atSentenceStart { return true }
        // Lowercase or sentence-initial: only when the word list does not know it ("searxng", "lfm").
        return !judge.isKnown(lower) && letters.count >= 3
    }

    /// The heard form may be replaced everywhere: not an everyday word on its own.
    static func isSafeHeard(_ word: String, judge: WordJudge) -> Bool {
        let lower = word.lowercased()
        guard lower.filter(\.isLetter).count >= 3, !LearnedWordRules.functionWords.contains(lower),
              !Rules.everyday.contains(lower) else { return false }
        // "e-commerce": a hyphenated everyday word is an everyday word.
        let parts = lower.split(whereSeparator: { $0 == "-" || $0 == "'" }).map(String.init).filter { $0.count >= 3 }
        if parts.count > 1, parts.contains(where: { (judge.count($0) ?? 0) >= Rules.commonCount }) { return false }
        return (judge.count(lower) ?? 0) < Rules.commonCount
    }

    static func hasInnerCapital(_ word: String) -> Bool {
        let chars = Array(word)
        guard chars.count >= 2 else { return false }
        if chars.dropFirst().contains(where: \.isUppercase) { return true }
        return chars.contains(where: \.isNumber) && chars.contains(where: \.isLetter)
    }

    private static func digits(_ s: String) -> String { String(s.filter(\.isNumber)) }

    // MARK: Pair extraction

    private static let tokenPattern = try! NSRegularExpression(pattern: #"[\p{L}\p{N}]+(?:['’\-][\p{L}\p{N}]+)*"#)
    private static let skipPattern = try! NSRegularExpression(pattern:
        #"`[^`\n]*`|https?://\S+|www\.\S+|[\w.+-]+@[\w-]+(?:\.[\w-]+)+|(?<![\w])[~/][\w.\-/]+"#)

    struct Token { let text: String; let sentenceStart: Bool }

    static func tokens(_ text: String) -> [Token] {
        let ns = text as NSString
        let whole = NSRange(location: 0, length: ns.length)
        let skip = skipPattern.matches(in: text, range: whole).map(\.range)
        var out: [Token] = []
        for m in tokenPattern.matches(in: text, range: whole) {
            if skip.contains(where: { NSIntersectionRange($0, m.range).length > 0 }) {
                out.append(Token(text: "\u{1}" + ns.substring(with: m.range), sentenceStart: false))
                continue
            }
            var j = m.range.location - 1
            while j >= 0, let c = Unicode.Scalar(ns.character(at: j)), c == " " || c == "\t" || c == "\"" || c == "(" { j -= 1 }
            let start = j < 0 || [".", "!", "?", "\n", ":", "-", "*", "•"].contains(ns.substring(with: NSRange(location: j, length: 1)))
            out.append(Token(text: ns.substring(with: m.range), sentenceStart: start))
        }
        return out
    }

    /// Word swaps between two texts: runs of 1-3 changed words on both sides. Insertions, deletions, links
    /// and code are ignored; a text where too much changed is a rewrite and gives nothing.
    static func substitutions(before: String, after: String) -> [Pair] {
        let a = tokens(before), b = tokens(after)
        let m = a.count, n = b.count
        guard m > 0, n > 0, m <= 600, n <= 600 else { return [] }
        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in stride(from: m - 1, through: 0, by: -1) {
            for j in stride(from: n - 1, through: 0, by: -1) {
                dp[i][j] = a[i].text == b[j].text ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
            }
        }
        var blocks: [(ArraySlice<Token>, ArraySlice<Token>)] = []
        var i = 0, j = 0
        var bi = 0, bj = 0
        func close() {
            if i > bi || j > bj { blocks.append((a[bi..<i], b[bj..<j])) }
        }
        while i < m || j < n {
            if i < m, j < n, a[i].text == b[j].text {
                close(); i += 1; j += 1; bi = i; bj = j
            } else if j >= n || (i < m && dp[i + 1][j] >= dp[i][j + 1]) {
                i += 1
            } else {
                j += 1
            }
        }
        close()
        var changedWords = 0
        var pairs: [Pair] = []
        for (old, new) in blocks {
            let caseOnly = old.count == new.count && zip(old, new).allSatisfy { $0.text.lowercased() == $1.text.lowercased() }
            if !caseOnly { changedWords += max(old.count, new.count) }
            guard !old.isEmpty, !new.isEmpty, old.count <= 3, new.count <= 3 else { continue }
            if (old + new).contains(where: { $0.text.hasPrefix("\u{1}") }) { continue }
            // A letter that slid across a space ("an dmake" for "and make") leaves the same letters in the same
            // order. Neither half is a word to learn: that is how "dmake", "efans" and "enow" got in.
            let letters: (ArraySlice<Token>) -> String = { $0.map { $0.text.lowercased() }.joined() }
            if old.count == new.count, old.count > 1, letters(old) == letters(new) { continue }
            if old.count == new.count, old.count > 1 {
                for (o, w) in zip(old, new) where o.text != w.text {
                    pairs.append(Pair(heard: o.text, written: w.text, writtenAtSentenceStart: w.sentenceStart))
                }
            } else {
                pairs.append(Pair(heard: old.map(\.text).joined(separator: " "), written: new.map(\.text).joined(separator: " "),
                                  writtenAtSentenceStart: new.first!.sentenceStart))
            }
        }
        guard Double(changedWords) <= max(3, Rules.maxChangedShare * Double(m)) else { return [] }
        return pairs
    }

    static func clip(_ text: String, around word: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        guard flat.count > Rules.exampleChars else { return flat }
        guard let r = flat.range(of: word) else { return String(flat.prefix(Rules.exampleChars)) }
        let center = flat.distance(from: flat.startIndex, to: r.lowerBound)
        let start = max(0, min(center - Rules.exampleChars / 2, flat.count - Rules.exampleChars))
        let s = flat.index(flat.startIndex, offsetBy: start)
        return String(flat[s..<flat.index(s, offsetBy: Rules.exampleChars)])
    }

    // MARK: Storage

    private struct File: Codable {
        var version: Int
        var entries: [AutoDictionaryEntry]
        var historySeeded: Bool?
        /// The `Rules.revision` this store was last checked against (absent: never).
        var rulesRevision: Int?
    }
    private var rulesRevision = 0

    private func reloadIfChangedLocked(force: Bool = false, bypassThrottle: Bool = false) {
        let now = Date()
        guard force || bypassThrottle || now.timeIntervalSince(checkedAt) > 1 else { return }
        checkedAt = now
        let stamp = (try? FileManager.default.attributesOfItem(atPath: storeURL.path))?[.modificationDate] as? Date
        guard force || storeUnreadable || stamp != loadedStamp else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if stamp != nil {
            guard let data = try? Data(contentsOf: storeURL), let file = try? decoder.decode(File.self, from: data) else {
                storeUnreadable = true
                print("[VOICE-AUTODICT] dictionary unreadable; preserving existing entries and refusing to overwrite it")
                return
            }
            entries = Dictionary(file.entries.map { entry in
                var entry = entry
                // Keep older model-only suggestions for review while withholding them from live vocabulary.
                if entry.status == .live && Self.hasOnlyPolishEvidence(entry) && !Self.isBoostOnlyName(entry) {
                    entry.status = .pending
                    entry.liveSince = nil
                }
                return (entry.key, entry)
            }, uniquingKeysWith: { a, _ in a })
            historySeeded = file.historySeeded ?? false
            rulesRevision = file.rulesRevision ?? 0
        } else if !force && loadedStamp != nil {
            storeUnreadable = true
            print("[VOICE-AUTODICT] dictionary disappeared; refusing to overwrite it")
            return
        }
        storeUnreadable = false
        loadedStamp = stamp
        revision += 1
        if stamp != nil && mutationDepth > 0 { syncOverlayLocked() }
        if force { mirrorLocked() }
    }

    @discardableResult
    private func saveLocked() -> Bool {
        revision += 1
        if suspendSaves { return true }
        guard !storeUnreadable else { return false }
        do {
            let dir = storeURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let list = entries.values.sorted { ($0.status.rawValue, $0.written.lowercased()) < ($1.status.rawValue, $1.written.lowercased()) }
            try encoder.encode(File(version: 1, entries: list, historySeeded: historySeeded ? true : nil,
                                    rulesRevision: rulesRevision > 0 ? rulesRevision : nil)).write(to: storeURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storeURL.path)
            loadedStamp = (try? FileManager.default.attributesOfItem(atPath: storeURL.path))?[.modificationDate] as? Date
            syncOverlayLocked()
        } catch {
            print("[VOICE-AUTODICT] could not save the learned dictionary: \(error.localizedDescription)")
            return false
        }
        mirrorLocked()
        if settings != nil { FlowBroadcast.changed("dictionary") }
        return true
    }

    /// The overlay is derived data. Rebuild it after a successful load or save, including after a failed write.
    private func syncOverlayLocked() {
        let spellings = Dictionary(uniqueKeysWithValues: Self.unambiguousReplacements(entries.values)
            .filter { $0.kind == .spelling }.map { ($0.heard.lowercased(), $0.written) })
        do {
            if let data = try? Data(contentsOf: overlayURL),
               let existing = try? JSONDecoder().decode([String: String].self, from: data), existing == spellings { return }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(spellings).write(to: overlayURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: overlayURL.path)
        } catch {
            print("[VOICE-AUTODICT] could not update spelling overlay; will retry on the next load or save: \(error.localizedDescription)")
        }
    }

    /// The short review list in Flow's settings, for PURE: newest first, live and pending only.
    private func mirrorLocked() {
        guard let settings else { return }
        let iso = ISO8601DateFormatter()
        let rows: [[String: Any]] = entries.values.filter { $0.status != .removed }
            .sorted { $0.lastSeen > $1.lastSeen }.prefix(200).map { e in
                var row: [String: Any] = ["heard": e.heard, "written": e.written, "kind": e.kind.rawValue,
                                          "status": e.status.rawValue, "count": e.count, "lastSeen": iso.string(from: e.lastSeen)]
                if let ex = e.examples.last { row["example"] = ex.after; row["source"] = ex.source }
                return row
            }
        settings.set(rows, forKey: Self.settingsKey)

        // PURE Live only needs name spellings. Keep examples, typed typos and
        // pending guesses out of the call worker. Resolve conflicts here, in Flow.
        var aliases = Dictionary(ProperNounVocabulary.heardNameFixes.map { ($0.heard, $0.written) },
                                 uniquingKeysWith: { first, _ in first })
        let groups = Self.groupedReplacements(entries.values)
        for (key, choices) in groups {
            guard choices.count == 1, let entry = choices.first else {
                aliases.removeValue(forKey: key)
                continue
            }
            if entry.kind == .name || entry.kind == .phrase { aliases[key] = entry.written }
        }
        let names = entries.values.filter { $0.status == .live && ($0.kind == .name || $0.kind == .phrase) }
            .map(\.written).sorted()
        settings.set(["aliases": aliases, "names": names], forKey: "voice.callVocabulary.v1")
    }
}

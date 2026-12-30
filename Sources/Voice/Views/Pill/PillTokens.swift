import Foundation
import os

// MARK: - Every number and word of the pill, in one table
//
// Change the look here. One row is one thing you can see: its value, the range that still looks right, where it
// belongs, and what it does. A value changed here is changed everywhere it shows. (The spacing inside the big cards
// is in `PillCardStyle` and `PillChangesStyle`; which parts a state has is in PillStates.swift.)
//
// Trying something without building: `scripts/pill set workWidth 80`. The running Flow, the Studio and the renders
// read the same small file of trial values (`PillTuning`) and follow it at once. `scripts/pill save` writes the
// trial values into this table and empties the file. Guide: docs/PILL_ENGINE.md.
//
// `scripts/pill` edits the rows below by their shape, so keep one row per line.

enum PillTokenGroup: String, CaseIterable, Sendable {
    case body = "Body", listening = "Listening", live = "Live Words", working = "Working"
    case words = "Words", buttons = "Buttons", tips = "Tips", ink = "Ink", glass = "Glass", motion = "Motion"
}

enum PillToken: Int, CaseIterable, Sendable {
    // Body
    case thickness, workWidth, restWidth, restHeight, readyWidth, meetingWidth, largestWidth, noticeWidth, cardCorner
    // Listening
    case bars, barWidth, barPitch, barRest, barWave, barQuietInk, barWorkInk, micSign, micSignSize, micSignLine, micSignInk
    // Live words
    case liveWidth, liveMinWidth, liveStep, liveStart, liveGap, liveEnd, liveFade, liveSlide, liveOlder
    // Working
    case workSpinner, workPulse, workPulseSpeed, spinnerSize, polishMinWidth
    // Words
    case labelSize, wordsStart, signCentre, signToWords, signToBars, wordsEnd, markSize
    // Buttons
    case sideButton, sideButtonGap, melt, buttonGap, buttonInset
    // Tips
    case tipSize, tipPadding, tipHeight, tipDelay, tipHoldAfterLock
    // Ink
    case ink, inkSoft, inkFaint, buttonFill
    // Glass (Jet, the default skin)
    case jetTint, jetFrost, jetBend, jetBevel, shadow, shadowRadius, shadowDrop, sheenSeconds
    // Motion
    case openSpring, changeSpring, restSpring, contentOut, contentWait, contentIn, press, resultSeconds

    struct Spec: Sendable {
        let value: Double
        let range: ClosedRange<Double>
        let group: PillTokenGroup
        let help: String

        init(_ value: Double, _ range: ClosedRange<Double>, _ group: PillTokenGroup, _ help: String) {
            self.value = value
            self.range = range
            self.group = group
            self.help = help
        }
    }

    var spec: Spec {
        switch self {
        case .thickness: Spec(30, 26...38, .body, "How tall the open pill is")
        case .workWidth: Spec(80, 60...140, .body, "Listening, hands-free, writing and a bare failure: one width")
        case .restWidth: Spec(32, 20...70, .body, "The little bar at rest: how wide")
        case .restHeight: Spec(7, 4...14, .body, "The little bar at rest: how tall")
        case .readyWidth: Spec(50, 40...90, .body, "Open under the pointer, before you click")
        case .meetingWidth: Spec(136, 110...200, .body, "While meeting notes run")
        case .largestWidth: Spec(320, 240...360, .body, "No line of words makes the pill wider than this")
        case .noticeWidth: Spec(300, 220...340, .body, "The widest one-line message")
        case .cardCorner: Spec(22, 10...30, .body, "Corner of the cards the pill grows into")

        case .bars: Spec(10, 5...16, .listening, "How many bars")
        case .barWidth: Spec(2.2, 1.2...4, .listening, "How thick one bar is")
        case .barPitch: Spec(4, 2.5...7, .listening, "From one bar to the next")
        case .barRest: Spec(3, 1.5...8, .listening, "How tall a bar is in silence")
        case .barQuietInk: Spec(0.6, 0...1, .listening, "How bright the bars are before the microphone hears anything")
        case .barWorkInk: Spec(0.9, 0...1, .listening, "How bright the bars are while the pill writes")
        case .barWave: Spec(1, 0...2, .listening, "How much the bars ripple on their own (0 is still)")
        case .micSign: Spec(0, 0...1, .listening, "1 shows the microphone beside the bars. At 0 it is only in the tip, with its name")
        case .micSignSize: Spec(11, 8...16, .listening, "The microphone drawing: size")
        case .micSignLine: Spec(1.3, 0.8...2, .listening, "The microphone drawing: line")
        case .micSignInk: Spec(0.9, 0.3...1, .listening, "The microphone drawing: how white")

        case .liveWidth: Spec(276, 180...320, .live, "The widest the pill gets while your words appear")
        case .liveMinWidth: Spec(156, 100...240, .live, "Its width at the first words")
        case .liveStep: Spec(60, 10...160, .live, "It grows in steps of this size, so it does not twitch on every word")
        case .liveStart: Spec(15, 8...26, .live, "Room before the bars")
        case .liveGap: Spec(11, 4...24, .live, "From the bars to the words")
        case .liveEnd: Spec(16, 8...28, .live, "Room after the newest word")
        case .liveFade: Spec(38, 0...90, .live, "Older words fade out over this distance instead of being cut")
        case .liveSlide: Spec(0.26, 0...0.6, .live, "Seconds the line takes to move along for a new word")
        case .liveOlder: Spec(0.62, 0.3...1, .live, "How white the words at the front are. They get whiter towards the newest one")

        case .workSpinner: Spec(0, 0...1, .working, "1 shows a spinner beside the bars while it writes. At 0 the bars themselves show it")
        case .workPulse: Spec(3.2, 0...8, .working, "How far the bars rise as the wave runs through them while it writes")
        case .workPulseSpeed: Spec(1.1, 0.3...3, .working, "Seconds for that wave to pass once")
        case .spinnerSize: Spec(13, 9...18, .working, "The spinner beside a polish")
        case .polishMinWidth: Spec(116, 80...180, .working, "The narrowest polishing pill")

        case .labelSize: Spec(12, 10...15, .words, "Size of the words")
        case .wordsStart: Spec(12, 8...22, .words, "Room before words that have no sign")
        case .signCentre: Spec(18, 12...28, .words, "From the end of the pill to the middle of the sign")
        case .signToWords: Spec(31, 22...44, .words, "From the end of the pill to words after a sign")
        case .signToBars: Spec(30.1, 24...44, .words, "From the middle of a sign to the middle of the bars")
        case .wordsEnd: Spec(13, 8...24, .words, "Room after the last word")
        case .markSize: Spec(13, 9...18, .words, "The check, the cross and the warning mark")

        case .sideButton: Spec(28, 22...36, .buttons, "The round buttons beside the pill")
        case .sideButtonGap: Spec(6, 2...16, .buttons, "From the pill to a round button")
        case .melt: Spec(6, 0...14, .buttons, "How much the buttons melt into the pill as they come out")
        case .buttonGap: Spec(8, 4...18, .buttons, "From the words to a button inside the pill")
        case .buttonInset: Spec(3, 2...8, .buttons, "From that button to the end of the pill")

        case .tipSize: Spec(12, 10...14, .tips, "Size of the words in a tip")
        case .tipPadding: Spec(11, 6...18, .tips, "Room at the sides of a tip")
        case .tipHeight: Spec(26, 20...34, .tips, "How tall a tip is")
        case .tipDelay: Spec(0.6, 0...1.5, .tips, "Seconds the pointer rests before a tip comes")
        case .tipHoldAfterLock: Spec(2.5, 0...6, .tips, "Seconds the hands-free tip stays after you lock")

        case .ink: Spec(0.96, 0.7...1, .ink, "Words, bars and signs: how white")
        case .inkSoft: Spec(0.58, 0.3...0.9, .ink, "Second lines")
        case .inkFaint: Spec(0.36, 0.15...0.7, .ink, "Bars before the microphone is live")
        case .buttonFill: Spec(0.10, 0.04...0.4, .ink, "The plate of a button inside the pill")

        case .jetTint: Spec(0.94, 0.5...1, .glass, "Jet: how black (1 is solid)")
        case .jetFrost: Spec(8, 0...20, .glass, "Jet: how blurred the screen behind is")
        case .jetBend: Spec(5, 0...20, .glass, "Jet: how much the rim bends what is behind")
        case .jetBevel: Spec(3.5, 1...10, .glass, "Jet: how wide the lit rim is")
        case .shadow: Spec(0.45, 0...0.8, .glass, "Jet: how dark the shadow is")
        case .shadowRadius: Spec(8, 0...20, .glass, "How soft the shadow is")
        case .shadowDrop: Spec(3, 0...10, .glass, "How far the shadow falls")
        case .sheenSeconds: Spec(11, 0...30, .glass, "Seconds for the slow light to pass over the glass (0 is off)")

        case .openSpring: Spec(0.24, 0.1...0.6, .motion, "Opening for a dictation")
        case .changeSpring: Spec(0.32, 0.1...0.7, .motion, "From one state to the next")
        case .restSpring: Spec(0.36, 0.1...0.8, .motion, "Back to rest")
        case .contentOut: Spec(0.07, 0.02...0.3, .motion, "Seconds the old content takes to leave")
        case .contentWait: Spec(0.055, 0...0.3, .motion, "Seconds before the new content comes")
        case .contentIn: Spec(0.1, 0.03...0.4, .motion, "Seconds the new content takes to appear")
        case .press: Spec(0.98, 0.9...1, .motion, "How far it sinks under a click")
        case .resultSeconds: Spec(5, 2...12, .motion, "Seconds the result of a polish stays")
        }
    }

    /// The name in files and on the command line.
    var name: String { String(describing: self) }
    /// Its value now: a trial value if there is one, else the table's.
    var now: Double { PillTuning.value(self) }
    var points: CGFloat { CGFloat(now) }
    var on: Bool { now >= 0.5 }
}

/// What the pill says. Names and buttons in Title Case, messages as a plain sentence.
enum PillWord: Int, CaseIterable, Sendable {
    case warming, polished, cleanedUp, pasted, cancelled, hidden, seeChanges, undo, handsFreeTip, finishTip

    struct Spec: Sendable {
        let text: String
        let help: String
        init(_ text: String, _ help: String) { self.text = text; self.help = help }
    }

    var spec: Spec {
        switch self {
        case .warming: Spec("Warming up", "Speech recognition is still loading")
        case .polished: Spec("Polished", "A polish is done")
        case .cleanedUp: Spec("Cleaned up", "A cleanup is done")
        case .pasted: Spec("Pasted", "The dictation is in the text")
        case .cancelled: Spec("Transcript cancelled", "You pressed Esc or the cross")
        case .hidden: Spec("The Flow Bar will be hidden for an hour", "Hidden from the right-click menu")
        case .seeChanges: Spec("See Changes", "Button that opens the changes")
        case .undo: Spec("Undo", "Button after a paste, a cancel or hiding")
        case .handsFreeTip: Spec("Hands-Free · Tap to Finish", "Tip just after you lock a dictation")
        case .finishTip: Spec("Tap to Finish", "Tip under the pointer while hands-free")
        }
    }

    var name: String { "say." + String(describing: self) }
    var now: String { PillTuning.text(self) }
}

// MARK: - Trial values

/// Values being tried out, on top of the table. A file so that a slider in the Studio, `scripts/pill` and any
/// agent change the pill on the screen without building anything. Empty in normal use.
enum PillTuning {
    struct Trial: Equatable, Sendable {
        var numbers: [Int: Double] = [:]
        var words: [Int: String] = [:]
        /// Names in the file that the table does not have.
        var unknown: [String] = []
        var isEmpty: Bool { numbers.isEmpty && words.isEmpty }

        /// `{"workWidth": 90, "say.pasted": "Done"}`. A number outside its range is held at the edge; what cannot be
        /// read is left out, so a broken file never breaks the pill.
        init() {}
        init(json: Data) {
            guard let object = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else { return }
            for (key, raw) in object {
                if let token = PillTuning.tokens[key] {
                    guard let number = (raw as? NSNumber)?.doubleValue, number.isFinite else { continue }
                    let range = token.spec.range
                    numbers[token.rawValue] = min(range.upperBound, max(range.lowerBound, number))
                } else if let word = PillTuning.wordNames[key] {
                    guard let text = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
                    words[word.rawValue] = String(text.prefix(60))
                } else {
                    unknown.append(key)
                }
            }
            unknown.sort()
        }

        var json: Data {
            var object: [String: Any] = [:]
            for (index, value) in numbers { if let token = PillToken(rawValue: index) { object[token.name] = value } }
            for (index, value) in words { if let word = PillWord(rawValue: index) { object[word.name] = value } }
            return (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
        }

        func value(_ token: PillToken) -> Double { numbers[token.rawValue] ?? PillTuning.table[token.rawValue] }
        func text(_ word: PillWord) -> String { words[word.rawValue] ?? PillTuning.sentences[word.rawValue] }
    }

    fileprivate static let tokens = Dictionary(uniqueKeysWithValues: PillToken.allCases.map { ($0.name, $0) })
    fileprivate static let wordNames = Dictionary(uniqueKeysWithValues: PillWord.allCases.map { ($0.name, $0) })
    fileprivate static let table = PillToken.allCases.map(\.spec.value)
    fileprivate static let sentences = PillWord.allCases.map(\.spec.text)

    private struct Held { var trial = Trial(); var revision = 0 }
    private static let held = OSAllocatedUnfairLock(initialState: Held())

    static func value(_ token: PillToken) -> Double { held.withLock { $0.trial.numbers[token.rawValue] } ?? table[token.rawValue] }
    static func text(_ word: PillWord) -> String { held.withLock { $0.trial.words[word.rawValue] } ?? sentences[word.rawValue] }
    /// Goes up with every change, so a skin built from old values is built again.
    static var revision: Int { held.withLock { $0.revision } }
    static var trial: Trial { held.withLock { $0.trial } }

    /// True if something changed.
    @discardableResult static func use(_ trial: Trial) -> Bool {
        held.withLock {
            guard $0.trial != trial else { return false }
            $0.trial = trial
            $0.revision += 1
            return true
        }
    }

    /// `FLOW_PILL_TUNING` points a preview at another file (or at nothing, to see the saved pill).
    static let file: URL = {
        if let path = ProcessInfo.processInfo.environment["FLOW_PILL_TUNING"], !path.isEmpty { return URL(fileURLWithPath: path) }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/VOICE/pill/trial.json")
    }()

    @discardableResult static func load(from url: URL = file) -> Bool {
        use((try? Data(contentsOf: url)).map(Trial.init(json:)) ?? Trial())
    }
}

/// Follows the trial file and tells the pill to draw again. One folder watch, no polling.
@MainActor @Observable
final class PillTuningWatch {
    static let shared = PillTuningWatch()
    private(set) var revision = 0
    @ObservationIgnored private var source: DispatchSourceFileSystemObject?

    /// Reads the file, and from then on whenever it changes.
    func start() {
        guard source == nil else { return }
        let folder = PillTuning.file.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let descriptor = open(folder.path, O_EVTONLY)
        if descriptor >= 0 {
            // Writers replace the file, which changes the folder: watching the folder survives that.
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: .main)
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.reload() } }
            source.setCancelHandler { close(descriptor) }
            source.resume()
            self.source = source
        }
        reload()
    }

    func reload() { if PillTuning.load() { revision = PillTuning.revision } }

    /// Only on this screen, without touching the file (the Studio's Compare).
    func show(_ trial: PillTuning.Trial) { if PillTuning.use(trial) { revision = PillTuning.revision } }

    /// The Studio's own changes: seen at once, and written for everyone else.
    func apply(_ trial: PillTuning.Trial) {
        _ = PillTuning.use(trial)
        revision = PillTuning.revision
        try? trial.json.write(to: PillTuning.file, options: .atomic)
    }
}

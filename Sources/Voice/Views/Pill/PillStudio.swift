#if DEBUG
import SwiftUI
import AppKit

// MARK: - Pill Studio
//
// `scripts/pill studio`: the real pill on a stand-in screen, every state one click away, and every row of the table in
// PillTokens.swift as a slider beside it. A change shows here and on the running Flow at once (they share the trial
// file). Save writes the trial values into the table; Reset forgets them. It never listens, pastes or records.

@MainActor
enum PillStudio {
    private static var window: NSWindow?

    static func open(picture: URL? = nil) {
        Telemetry.isSuppressed = true
        PillTuningWatch.shared.start()
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1240, height: 760),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Pill Studio"
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(white: 0.09, alpha: 1)
        window.contentMinSize = CGSize(width: 1080, height: 600)
        window.contentView = NSHostingView(rootView: PillStudioView())
        if let picture {
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.orderBack(nil)
            self.window = window
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                guard let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try? bitmap.representation(using: .png, properties: [:])?.write(to: picture)
                exit(0)
            }
            return
        }
        window.center()
        window.orderFrontRegardless()
        self.window = window
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in exit(0) }
    }
}

@MainActor @Observable
private final class PillStudioModel {
    /// Nil: a whole dictation, over and over.
    var scene: PillInspectionScene?
    var state = RecordingState()
    /// A new pill per state, so nothing of the last one is left on it.
    var run = 0
    var skin = UserDefaults.standard.string(forKey: "studio.skin") ?? "jet" { didSet { store() } }
    var dock = PillDockEdge(rawValue: UserDefaults.standard.string(forKey: "studio.dock") ?? "") ?? .bottom { didSet { store() } }
    var backdrop = PillInspectionBackdrop(rawValue: UserDefaults.standard.string(forKey: "studio.backdrop") ?? "") ?? .dark { didSet { store() } }
    var trial = PillTuning.trial
    var past: [PillTuning.Trial] = []
    var showsSaved = false { didSet { PillTuningWatch.shared.show(showsSaved ? PillTuning.Trial() : trial) } }
    var message = ""
    @ObservationIgnored let suite = "flow.studio." + UUID().uuidString
    @ObservationIgnored lazy var defaults = UserDefaults(suiteName: suite)!
    @ObservationIgnored private var playing: Task<Void, Never>?

    init() { store(); play() }

    private func store() {
        UserDefaults.standard.set(skin, forKey: "studio.skin")
        UserDefaults.standard.set(dock.rawValue, forKey: "studio.dock")
        UserDefaults.standard.set(backdrop.rawValue, forKey: "studio.backdrop")
        defaults.set(skin, forKey: "pillSkin")
        defaults.set(dock.anchor, forKey: "voice.pillPosition")
    }

    func close() { playing?.cancel(); UserDefaults.standard.removePersistentDomain(forName: suite) }

    // MARK: States

    func pick(_ scene: PillInspectionScene) {
        playing?.cancel()
        self.scene = scene
        state = scene.state()
        run += 1
        let shown = state
        scene.after?(shown)
        playing = Task { await Self.speak(shown) }
    }

    /// Rest, push-to-talk, hands-free, words appearing, writing, pasted, rest: with the real moves in between.
    func play() {
        playing?.cancel()
        scene = nil
        state = RecordingState()
        run += 1
        let state = state
        playing = Task {
            let voice = Task { await Self.speak(state) }
            defer { voice.cancel() }
            func wait(_ seconds: Double) async -> Bool { (try? await Task.sleep(for: .seconds(seconds))) != nil }
            let words = "So the plan for tomorrow is to send Ana the draft first and then book the studio for the whole afternoon".split(separator: " ")
            while !Task.isCancelled {
                guard await wait(1) else { return }
                state.pendingRecordingStart = true
                guard await wait(0.15) else { return }
                state.pendingRecordingStart = false
                state.isRecording = true
                guard await wait(1.4) else { return }
                state.isLocked = true
                guard await wait(1.6) else { return }
                var said = 0
                while said < words.count {
                    said = min(words.count, said + 1 + said % 3)
                    PillLivePolishSignal.post(text: words.prefix(said).joined(separator: " "))
                    guard await wait(0.45) else { return }
                }
                guard await wait(0.7) else { return }
                state.isRecording = false
                state.isLocked = false
                state.transcribingCount = 1
                guard await wait(1.8) else { return }
                state.transcribingCount = 0
                state.showingUndoPasteToast = true
                state.undoPasteToastShownAt = Date()
                guard await wait(1.8) else { return }
                state.showingUndoPasteToast = false
            }
        }
    }

    /// A made-up voice: the bars need a level that moves the way speech does.
    private static func speak(_ state: RecordingState) async {
        var beat = 0.0
        while !Task.isCancelled {
            beat += 1
            if state.isRecording { state.barLevel = Float(max(0, 0.42 + 0.34 * sin(beat * 0.37) * cos(beat * 0.11) + 0.12 * sin(beat * 0.9))) }
            try? await Task.sleep(for: .milliseconds(33))
        }
    }

    // MARK: Values

    private func use(_ next: PillTuning.Trial, remember: Bool = true) {
        guard next != trial else { return }
        if remember { past.append(trial); if past.count > 200 { past.removeFirst() } }
        trial = next
        if showsSaved { showsSaved = false }
        PillTuningWatch.shared.apply(next)
        message = ""
    }

    func set(_ token: PillToken, _ value: Double) {
        var next = trial
        let rounded = (value * 1000).rounded() / 1000
        next.numbers[token.rawValue] = abs(rounded - token.spec.value) < 0.0005 ? nil : rounded
        use(next)
    }

    func set(_ word: PillWord, _ text: String) {
        var next = trial
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        next.words[word.rawValue] = clean.isEmpty || clean == word.spec.text ? nil : clean
        use(next)
    }

    func undo() { if let last = past.popLast() { use(last, remember: false) } }
    func reset() { use(PillTuning.Trial()) }
    /// `scripts/pill set` or another agent changed the file.
    func follow() { if !showsSaved, PillTuning.trial != trial { past.append(trial); trial = PillTuning.trial } }

    func save() {
        guard let script = ProcessInfo.processInfo.environment["FLOW_PILL_SCRIPT"] else { message = "Open the Studio with scripts/pill studio"; return }
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        task.arguments = [script, "save"]
        task.standardOutput = pipe
        task.standardError = pipe
        do { try task.run() } catch { message = "Could not save"; return }
        let said = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        task.waitUntilExit()
        message = said.split(separator: "\n").last.map(String.init) ?? ""
        // The saved values are in the source now; this copy was built before them, so it keeps showing the trial.
    }
}

private struct PillStudioView: View {
    @State private var model = PillStudioModel()
    @State private var search = ""

    private var scenes: [PillInspectionScene] { PillInspectionScene.all }

    var body: some View {
        HStack(spacing: 0) {
            states.frame(width: 230)
            line
            stage.frame(maxWidth: .infinity, maxHeight: .infinity)
            line
            values.frame(width: 350)
        }
        .foregroundStyle(.white.opacity(0.9))
        .font(.flowBar(12, weight: .medium))
        .background(Color(white: 0.09))
        .onChange(of: PillTuningWatch.shared.revision) { model.follow() }
        .onDisappear { model.close() }
    }

    private var line: some View { Rectangle().fill(.white.opacity(0.07)).frame(width: 1) }

    private var states: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                row("A Whole Dictation", on: model.scene == nil) { model.play() }
                ForEach(scenes, id: \.name) { scene in
                    row(Self.title(scene.name), on: model.scene?.name == scene.name) { model.pick(scene) }.help(scene.name)
                }
            }
            .padding(10)
        }
    }

    /// "09-hands-free" becomes "Hands Free".
    private static func title(_ name: String) -> String {
        name.drop { $0.isNumber || $0 == "-" }.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    private func row(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 9).frame(height: 25)
                .background(.white.opacity(on ? 0.13 : 0), in: .rect(cornerRadius: 7)).contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private var stage: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 0)
            PillInspectionStage.view(state: model.state, hooks: model.scene?.hooks ?? PillInspectionHooks(mic: .laptop, micName: "MacBook"),
                                     dock: model.dock, backdrop: model.backdrop, defaults: model.defaults)
                .id("\(model.run)-\(model.dock.rawValue)-\(model.backdrop.rawValue)")
                .clipShape(.rect(cornerRadius: 14))
            choices(PillSkin.all.map { ($0.id, $0.name) }, now: model.skin) { model.skin = $0 }
            choices(PillInspectionBackdrop.allCases.map { ($0.rawValue, $0.rawValue.capitalized) }, now: model.backdrop.rawValue) {
                model.backdrop = PillInspectionBackdrop(rawValue: $0) ?? .dark
            }
            choices(PillDockEdge.allCases.map { ($0.rawValue, Self.dockName($0.rawValue)) }, now: model.dock.rawValue) {
                model.dock = PillDockEdge(rawValue: $0) ?? .bottom
            }
            Spacer(minLength: 0)
        }
        .padding(20)
    }

    private static func dockName(_ raw: String) -> String {
        raw.reduce(into: "") { out, c in if c.isUppercase { out += " " }; out.append(c) }.capitalized
    }

    private func choices(_ all: [(String, String)], now: String, pick: @escaping (String) -> Void) -> some View {
        HStack(spacing: 4) {
            ForEach(all, id: \.0) { id, name in
                Button { pick(id) } label: {
                    Text(name).padding(.horizontal, 10).frame(height: 24)
                        .background(.white.opacity(id == now ? 0.16 : 0.05), in: .capsule).contentShape(.capsule)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var values: some View {
        VStack(spacing: 0) {
            TextField("Find a Value", text: $search).textFieldStyle(.plain).padding(.horizontal, 10).frame(height: 28)
                .background(.white.opacity(0.07), in: .rect(cornerRadius: 8)).padding(12)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(PillTokenGroup.allCases, id: \.self) { group in
                        let rows = PillToken.allCases.filter { $0.spec.group == group && found($0.name + " " + $0.spec.help) }
                        if !rows.isEmpty {
                            VStack(alignment: .leading, spacing: 7) {
                                Text(group.rawValue).font(.flowBar(13, weight: .semibold)).foregroundStyle(.white)
                                ForEach(rows, id: \.self) { PillStudioNumber(token: $0, trial: model.trial, set: model.set) }
                            }
                        }
                    }
                    let words = PillWord.allCases.filter { found($0.name + " " + $0.spec.help + " " + $0.spec.text) }
                    if !words.isEmpty {
                        VStack(alignment: .leading, spacing: 7) {
                            Text("Sentences").font(.flowBar(13, weight: .semibold)).foregroundStyle(.white)
                            ForEach(words, id: \.self) { PillStudioSentence(word: $0, trial: model.trial, set: model.set) }
                        }
                    }
                }
                .padding(.horizontal, 14).padding(.bottom, 14)
            }
            HStack(spacing: 6) {
                act("Save", strong: true, on: !model.trial.isEmpty) { model.save() }
                act("Undo", on: !model.past.isEmpty) { model.undo() }.keyboardShortcut("z")
                act("Reset", on: !model.trial.isEmpty) { model.reset() }
                act(model.showsSaved ? "Showing Saved" : "Compare", on: !model.trial.isEmpty) { model.showsSaved.toggle() }
                Spacer(minLength: 0)
            }
            .padding(12)
            if !model.message.isEmpty {
                Text(model.message).foregroundStyle(.white.opacity(0.6)).lineLimit(2).padding([.horizontal, .bottom], 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func found(_ text: String) -> Bool { search.isEmpty || text.localizedCaseInsensitiveContains(search) }

    private func act(_ title: String, strong: Bool = false, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).padding(.horizontal, 11).frame(height: 26)
                .foregroundStyle(strong ? .black : .white.opacity(0.9))
                .background(.white.opacity(strong ? 0.94 : 0.10), in: .capsule).contentShape(.capsule)
        }
        .buttonStyle(.plain).opacity(on ? 1 : 0.35).disabled(!on)
    }
}

/// One number: its name, a slider over the range that still looks right, and the number itself. A click on a changed
/// number puts it back.
private struct PillStudioNumber: View {
    let token: PillToken
    let trial: PillTuning.Trial
    let set: (PillToken, Double) -> Void

    var body: some View {
        let spec = token.spec, value = trial.value(token), changed = trial.numbers[token.rawValue] != nil
        HStack(spacing: 8) {
            Text(Self.title(token.name)).lineLimit(1).foregroundStyle(.white.opacity(changed ? 1 : 0.62)).frame(width: 118, alignment: .leading)
            Slider(value: Binding(get: { value }, set: { set(token, $0) }), in: spec.range).controlSize(.mini).tint(.white.opacity(0.7))
            Button { set(token, spec.value) } label: {
                Text(value.formatted(.number.precision(.fractionLength(0...3)))).monospacedDigit()
                    .foregroundStyle(.white.opacity(changed ? 1 : 0.62)).frame(width: 46, alignment: .trailing).contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
        .help(spec.help + " (" + token.name + ")")
    }

    private static func title(_ name: String) -> String {
        name.reduce(into: "") { out, c in if c.isUppercase { out += " " }; out.append(out.isEmpty ? Character(c.uppercased()) : c) }
    }
}

private struct PillStudioSentence: View {
    let word: PillWord
    let trial: PillTuning.Trial
    let set: (PillWord, String) -> Void
    @State private var text = ""

    var body: some View {
        TextField(word.spec.text, text: $text).textFieldStyle(.plain).padding(.horizontal, 9).frame(height: 26)
            .background(.white.opacity(0.06), in: .rect(cornerRadius: 7))
            .onAppear { text = trial.text(word) }
            .onChange(of: trial.text(word)) { _, now in if now != text { text = now } }
            .onSubmit { set(word, text) }
            .help(word.spec.help)
    }
}
#endif

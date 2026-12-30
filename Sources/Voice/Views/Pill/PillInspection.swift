import SwiftUI
import AppKit

/// Offscreen inspection only: pins the idle bar open or a tooltip in place.
struct PillInspectionHooks: Equatable {
    var idleExpanded = false
    var tip: String?
    /// Hands-free just began (the tip that says how to stop).
    var justLocked = false
    /// The Changes card open, on its Original side, with one change hovered (its tooltip shown).
    var changesOpen = false
    var changesOriginal = false
    var changesHover: Int?
    /// A fixed glow frame for the working faces (progress renders).
    var glow: PillGlowFrame?
    /// The resting pill tucked away, and a top dock hanging under a camera notch.
    var tucked = false
    var underNotch = false
    var speechWarming = false
    var livePolishText: String?
    /// The microphone that is recording, and its name being news.
    var mic: PillMicKind?
    var micName: String?
    var micNews = false
}

private struct PillInspectionKey: EnvironmentKey {
    static let defaultValue = PillInspectionHooks()
}

extension EnvironmentValues {
    var pillInspection: PillInspectionHooks {
        get { self[PillInspectionKey.self] }
        set { self[PillInspectionKey.self] = newValue }
    }
}

#if DEBUG
/// `Flow --render-pill-inspection DIR` renders the real `OverlayPillView` on a stand-in screen:
///   DIR/<skin>-<dock>/<state>.png   every state on the bottom and left docks, key states elsewhere
///   DIR/transitions/<skin>-<name>.png   frame strips through each change
/// Glass skins refract a still of the stand-in screen, as they refract the live screen.
/// FLOW_INSPECTION_SKIN / FLOW_INSPECTION_DOCK narrow the run, FLOW_INSPECTION_WAIT (seconds) lets
/// content fades finish, FLOW_INSPECTION_STRIPS=0 / FLOW_INSPECTION_STATES=0 skip a part.
/// FLOW_INSPECTION_SHEET=1 also writes DIR/sheet.png: close-ups of every state it drew, on one page.
/// The easy way to run all this is `scripts/pill render` and `scripts/pill studio`.
@MainActor
func renderPillInspection(to directory: URL) async throws {
    let env = ProcessInfo.processInfo.environment
    let wait = Double(env["FLOW_INSPECTION_WAIT"] ?? "") ?? 0.6
    let skins = env["FLOW_INSPECTION_SKIN"].map { id in PillSkin.all.filter { $0.id == id } } ?? PillSkin.all
    let docks: [PillDockEdge] = env["FLOW_INSPECTION_DOCK"].map { [PillDockEdge.from(anchor: $0)] } ?? PillDockEdge.allCases
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    PillTuning.load()
    var close: [(name: String, picture: CGImage)] = []
    let telemetry = Telemetry.isSuppressed
    Telemetry.isSuppressed = true
    defer { Telemetry.isSuppressed = telemetry }

    if let hold = env["FLOW_INSPECTION_HOLD"], let scene = PillInspectionScene.all.first(where: { $0.name == hold }) {
        let seconds = Double(env["FLOW_INSPECTION_HOLD_SECONDS"] ?? "") ?? 20
        let suite = "flow.inspection." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(skins.first?.id ?? "liquid", forKey: "pillSkin")
        let held = scene.state()
        let pill = OverlayPillView(state: held, onTap: {}, onPolish: { _ in }, onCancel: {}, onConfirm: {},
                                   onUndoCancel: {}, onUndoPaste: {}, onStopMeeting: {})
            .environment(\.pillInspection, scene.hooks)
            .defaultAppStorage(defaults)
            .frame(width: PillLayout.panelSize.width, height: PillLayout.panelSize.height)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: 0, y: 0), size: PillLayout.panelSize),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        window.isOpaque = false
        window.ignoresMouseEvents = true
        window.alphaValue = 0
        window.level = .normal
        window.contentView = NSHostingView(rootView: pill)
        window.orderBack(nil)
        if let then = env["FLOW_INSPECTION_HOLD_THEN"] {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                var beat = 0.0
                while then == "voice", !Task.isCancelled {
                    beat += 1
                    held.barLevel = Float(0.45 + 0.3 * sin(beat * 0.37) * cos(beat * 0.11))
                    try? await Task.sleep(for: .milliseconds(33))
                }
                if then == "polish" { held.isPolishingSelection = true } else { held.isRecording = false; held.transcribingCount = 1 }
            }
        }
        print("HOLDING \(hold) pid \(ProcessInfo.processInfo.processIdentifier) for \(seconds)s")
        fflush(stdout)
        try await Task.sleep(for: .seconds(seconds))
        window.close()
        return
    }

    if let film = env["FLOW_INSPECTION_FILM"] {
        try await PillFilm.run(film, to: directory, skins: skins, actor: PillFilmPlayer.self)
        return
    }

    if env["FLOW_INSPECTION_STRIPS"] != "0" && env["FLOW_INSPECTION_ONLY"] == nil {
        let strips = directory.appendingPathComponent("transitions", isDirectory: true)
        try FileManager.default.createDirectory(at: strips, withIntermediateDirectories: true)
        for skin in skins {
            for transition in PillTransitionStrip.all {
                let data = try await PillTransitionStrip.render(transition, skin: skin)
                try data.write(to: strips.appendingPathComponent("\(skin.id)-\(transition.name).png"), options: .atomic)
            }
        }
    }
    if env["FLOW_INSPECTION_STATES"] == "0" { return }

    let keyScenes: Set<String> = ["01-resting", "03-ready", "04-ready-tip", "07-listening", "09-hands-free", "13-polishing",
                                  "17-pasted", "19-line-error", "23-mic-news", "10-hands-free-tip", "12-thinking", "14-polished", "16-cancelled", "18-error", "35-changes-medium",
                                  "25-card-microphone", "27-card-cancelled", "30-meeting", "33-meeting-caught",
                                  "45-tucked"]
    for skin in skins {
        for dock in docks {
            let folder = directory.appendingPathComponent("\(skin.id)-\(dock.rawValue)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let every = dock == .bottom || dock == .left
            // FLOW_INSPECTION_ONLY=34,35: only scenes whose names start with one of these.
            let only = env["FLOW_INSPECTION_ONLY"]?.split(separator: ",").map(String.init)
            for scene in PillInspectionScene.all where only.map({ $0.contains { scene.name.hasPrefix($0) } })
                ?? (every || keyScenes.contains(scene.name)) {
                for backdrop in scene.backdrops(glass: skin.isGlass) {
                    let suite = "flow.inspection." + UUID().uuidString
                    let defaults = UserDefaults(suiteName: suite)!
                    defer { defaults.removePersistentDomain(forName: suite) }
                    defaults.set(dock.anchor, forKey: "voice.pillPosition")
                    defaults.set(skin.id, forKey: "pillSkin")
                    let state = scene.state()
                    let image = try await PillInspectionStage.render(state: state, scene: scene, dock: dock,
                                                                     backdrop: backdrop, defaults: defaults, wait: wait)
                    let suffix = backdrop == scene.backdrop || env["FLOW_INSPECTION_BACKDROP"] != nil ? "" : "-" + backdrop.rawValue
                    try image.write(to: folder.appendingPathComponent(scene.name + suffix + ".png"), options: .atomic)
                    if env["FLOW_INSPECTION_SHEET"] != nil, let picture = PillInspectionSheet.closeUp(image, dock: dock, scene: scene.name) {
                        let from = [skins.count > 1 ? skin.name : "", docks.count > 1 ? dock.rawValue : ""].filter { !$0.isEmpty }
                        close.append((([scene.name + suffix] + from).joined(separator: " · "), picture))
                    }
                }
            }
        }
    }
    if env["FLOW_INSPECTION_SHEET"] != nil { try PillInspectionSheet.write(close, to: directory.appendingPathComponent("sheet.png")) }
}

/// Close-ups of many states on one page, to look at them together.
@MainActor
enum PillInspectionSheet {
    /// The part of the stand-in screen the pill is on, in points.
    static func area(_ dock: PillDockEdge, scene: String) -> CGRect {
        let screen = PillInspectionStage.screen, tall = ["card", "changes"].contains { scene.contains($0) }
        guard !dock.isSide else { return CGRect(origin: .zero, size: screen) }
        let size = CGSize(width: 440, height: tall ? 270 : 96)
        return CGRect(x: (screen.width - size.width) * dock.pin.x, y: (screen.height - size.height) * dock.pin.y, width: size.width, height: size.height)
    }

    static func closeUp(_ png: Data, dock: PillDockEdge, scene: String) -> CGImage? {
        guard let whole = NSBitmapImageRep(data: png)?.cgImage else { return nil }
        let area = area(dock, scene: scene), k = CGFloat(whole.width) / PillInspectionStage.screen.width
        return whole.cropping(to: CGRect(x: area.minX * k, y: area.minY * k, width: area.width * k, height: area.height * k))
    }

    static func write(_ pictures: [(name: String, picture: CGImage)], to url: URL) throws {
        guard !pictures.isEmpty else { return }
        let columns = pictures.count > 3 ? 2 : 1
        let rows = stride(from: 0, to: pictures.count, by: columns).map { Array(pictures[$0..<min($0 + columns, pictures.count)]) }
        let page = VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .top, spacing: 14) {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, item in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.name).font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.7))
                            Image(decorative: item.picture, scale: 2)
                        }
                    }
                }
            }
        }
        .padding(16).background(Color(white: 0.13)).environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: page)
        renderer.scale = 2
        guard let image = renderer.cgImage, let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try data.write(to: url, options: .atomic)
    }
}

/// The stand-in screens behind the pill.
enum PillInspectionBackdrop: String, CaseIterable {
    /// A dark desktop with a soft wallpaper.
    case dark
    /// A light app window: text and a grid.
    case light
    /// A busy, colourful page.
    case busy

    @ViewBuilder func view(size: CGSize) -> some View {
        switch self {
        case .dark:
            ZStack {
                LinearGradient(colors: [Color(red: 0.20, green: 0.22, blue: 0.27), Color(red: 0.08, green: 0.09, blue: 0.11)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                PillInspectionText(color: .white.opacity(0.10))
            }
        case .light:
            ZStack {
                Color(white: 0.97)
                PillInspectionGrid(color: .black.opacity(0.06))
                PillInspectionText(color: .black.opacity(0.55))
            }
        case .busy:
            ZStack {
                LinearGradient(colors: [Color(red: 0.98, green: 0.45, blue: 0.30), Color(red: 0.42, green: 0.25, blue: 0.85),
                                        Color(red: 0.10, green: 0.65, blue: 0.85)], startPoint: .topLeading, endPoint: .bottomTrailing)
                ForEach(0..<7, id: \.self) { i in
                    Circle().fill([Color.yellow, .pink, .mint, .orange, .blue, .white, .green][i].opacity(0.75))
                        .frame(width: CGFloat(60 + i * 22), height: CGFloat(60 + i * 22))
                        .offset(x: CGFloat(i * 97 % 520) - 240, y: CGFloat(i * 61 % 300) - 120)
                        .blur(radius: 1)
                }
                PillInspectionText(color: .white.opacity(0.85))
            }
        }
    }
}

private struct PillInspectionText: View {
    let color: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(0..<16, id: \.self) { i in
                Text(["The quick brown fox jumps over the lazy dog, again and again.",
                      "Notes from Thursday: send the draft, book the studio, call Ana.",
                      "Q4 numbers look steady; the new edit is in the shared folder."][i % 3])
                    .font(.system(size: 13, weight: i % 4 == 0 ? .semibold : .regular))
                    .foregroundStyle(color)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct PillInspectionGrid: View {
    let color: Color
    var body: some View {
        Canvas { context, size in
            var path = Path()
            stride(from: 0, through: size.width, by: 24).forEach { x in path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: size.height)) }
            stride(from: 0, through: size.height, by: 24).forEach { y in path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: size.width, y: y)) }
            context.stroke(path, with: .color(color), lineWidth: 1)
        }
    }
}

/// One state to render: how to set up the engine flags, and any pinned hover or tooltip.
struct PillInspectionScene {
    let name: String
    var hooks = PillInspectionHooks()
    var backdrop: PillInspectionBackdrop = .dark
    var after: (@MainActor (RecordingState) -> Void)?
    let state: @MainActor () -> RecordingState

    static let levels: [Float] = (0..<32).map { Float(0.15 + 0.45 * abs(sin(Double($0) * 0.4))) }

    /// Glass is shown over all three screens; flat skins over the scene's own.
    func backdrops(glass: Bool) -> [PillInspectionBackdrop] {
        // FLOW_INSPECTION_BACKDROP=light: every scene over that screen instead of its own.
        if let wanted = PillInspectionBackdrop(rawValue: ProcessInfo.processInfo.environment["FLOW_INSPECTION_BACKDROP"] ?? "") { return [wanted] }
        return glass && backdrop == .dark ? [.dark, .light, .busy] : [backdrop]
    }

    @MainActor static func make(_ configure: (RecordingState) -> Void = { _ in }) -> RecordingState {
        let state = RecordingState()
        state.audioLevels = levels
        configure(state)
        return state
    }

    /// Every kind of microphone sign, with a made-up but typical short name.
    static let micKinds: [(PillMicKind, String)] = [(.laptop, "MacBook"), (.desk, "AT2040"), (.earbuds, "AirPods"), (.phone, "iPhone"), (.virtual, "Clean Mic")]

    @MainActor static var all: [PillInspectionScene] {
        [
            .init(name: "01-resting") { make() },
            // Hidden at rest: the pill has faded away at its dock.
            .init(name: "45-tucked", hooks: .init(tucked: true)) { make() },
            .init(name: "02-resting-light", backdrop: .light) { make() },
            .init(name: "03-ready", hooks: .init(idleExpanded: true)) { make() },
            .init(name: "04-ready-tip", hooks: .init(idleExpanded: true, tip: "dictate")) { make() },
            .init(name: "05-ready-tip-wand", hooks: .init(idleExpanded: true, tip: "wand")) { make() },
            .init(name: "06-starting") { make { $0.pendingRecordingStart = true } },
            .init(name: "07-listening", hooks: .init(mic: .laptop, micName: "MacBook")) { make { $0.isRecording = true; $0.barLevel = 0.55 } },
            .init(name: "08-listening-light", hooks: .init(mic: .desk, micName: "AT2040"), backdrop: .light) { make { $0.isRecording = true; $0.barLevel = 0.55 } },
            .init(name: "09-hands-free", hooks: .init(mic: .laptop, micName: "MacBook")) { make { $0.isRecording = true; $0.isLocked = true; $0.barLevel = 0.4 } },
            .init(name: "10-hands-free-tip", hooks: .init(tip: "handsFree", mic: .laptop, micName: "MacBook")) {
                make { $0.isRecording = true; $0.isLocked = true; $0.barLevel = 0.3 }
            },
            .init(name: "12-thinking") { make { $0.transcribingCount = 1 } },
            .init(name: "13-polishing") {
                make {
                    $0.isPolishingSelection = true
                    $0.polishWorkStage = .checkingDraft
                    $0.polishWorkEstimate = .init(stageStartedAt: .now - .seconds(2), finishAt: .now + .seconds(3), range: 0.5...0.9)
                }
            },
            .init(name: "13-normal", hooks: .init(glow: .init(fill: 0.68, sheen: 0.45, flash: 0, strength: 1))) { make { $0.isPolishingSelection = true } },
            .init(name: "13-potato", hooks: .init(glow: .init(fill: 0.68, sheen: 0.45, flash: 0, strength: 1))) { make { $0.polishMode = .potato; $0.isPolishingSelection = true } },
            .init(name: "14-potato") { make { $0.polishDiff = PolishDiff(original: "a", polished: "b", mode: .potato) } },
            .init(name: "14-polished") { make { $0.polishDiff = PolishDiff(original: "a", polished: "b") } },
            .init(name: "15-cleaned-up") { make { $0.polishDiff = PolishDiff(original: "a", polished: "b", autoCleanup: true) } },
            .init(name: "16-cancelled") { make { $0.showingCancelledToast = true; $0.cancelToastShownAt = Date() } },
            .init(name: "17-pasted") { make { $0.showingUndoPasteToast = true; $0.undoPasteToastShownAt = Date() } },
            .init(name: "18-error") { make { $0.showingErrorPill = true } },
            .init(name: "18-error-with-reason") {
                make {
                    $0.showingErrorPill = true
                    $0.flowNotice = FlowPillNotice.wispr(forToast: "Couldn't read selected text. Select text to polish.")
                }
            },
            .init(name: "46-warming", hooks: .init(speechWarming: true)) { make { $0.transcribingCount = 1 } },
            .init(name: "47-live-polish", hooks: .init(livePolishText: "so the plan for tomorrow is to send Ana the draft first, then book the studio")) {
                make { $0.isRecording = true; $0.barLevel = 0.5 }
            },
            .init(name: "48-live-polish-hands-free", hooks: .init(livePolishText: "Send the draft first, then book the studio")) {
                make { $0.isRecording = true; $0.isLocked = true; $0.barLevel = 0.3 }
            },
            .init(name: "19-line-error") {
                make { $0.flowNotice = FlowPillNotice.wispr(forToast: "Couldn't read selected text. Select text to polish.") }
            },
            .init(name: "20-line-info") { make { $0.flowNotice = FlowPillNotice.wispr(forToast: "Already looks great") } },
            .init(name: "21-line-warning") {
                make { $0.flowNotice = FlowPillNotice.wispr(forToast: "You have <1 minute left before you reach the 20 minute limit!") }
            },
            .init(name: "22-line-preparing") { make { $0.flowNotice = FlowPillNotice.speechNotReady(.loading) } },
            .init(name: "23-mic-news", hooks: .init(mic: .desk, micName: "AT2040", micNews: true)) { make { $0.isRecording = true; $0.barLevel = 0.45 } },
            .init(name: "24-polishing-with-line") {
                make {
                    $0.isPolishingSelection = true
                    $0.flowNotice = FlowPillNotice.wispr(forToast: "Selection changed. Select the text again.")
                }
            },
            .init(name: "25-card-microphone") {
                make { $0.flowNotice = FlowPillNotice(kind: .microphone, message: "Microphone not responding. Check your microphone and permissions.") }
            },
            .init(name: "26-card-paste") {
                make { $0.flowNotice = FlowPillNotice.pasteRecovery("Please send the notes when you’re ready.") }
            },
            .init(name: "27-card-cancelled") {
                make {
                    $0.flowNotice = FlowPillNotice(kind: .cancelled, message: "You can still get it back.",
                                                   title: "Transcript cancelled", status: .alert, timeout: 8)
                }
            },
            .init(name: "28-card-tip") {
                make {
                    $0.flowNotice = FlowPillNotice(kind: .general, message: "Double tap fn to start hands-free mode.",
                                                   title: "Switch to hands-free mode", status: .info, timeout: 6, badge: "Tip")
                }
            },
            .init(name: "29-card-permission") { make { $0.flowNotice = FlowPillNotice.permission(.accessibility) } },
            .init(name: "30-meeting") { make { $0.isCapturingMeeting = true } },
            .init(name: "30-meeting-warning") {
                make { $0.isCapturingMeeting = true; $0.meetingAutoCaught = true; $0.meetingCanDismiss = true
                    $0.meetingCaptureProblem = MeetingAudioWarnings.Source.both.warning }
            },
            .init(name: "31-meeting-tip", hooks: .init(tip: "meeting")) { make { $0.isCapturingMeeting = true } },
            .init(name: "33-meeting-caught") { make { $0.isCapturingMeeting = true; $0.meetingAutoCaught = true; $0.meetingCanDismiss = true } },
            .init(name: "32-meeting-and-hands-free") {
                make { $0.isCapturingMeeting = true; $0.isRecording = true; $0.isLocked = true; $0.barLevel = 0.3 }
            },
            .init(name: "33-hidden-for-an-hour", after: { _ in
                NotificationCenter.default.post(name: Notification.Name("flow.barHiddenCard"), object: nil, userInfo: ["show": true])
            }) { make() },
            // The glow bar: dictation processing and Opt+1 polishing at 15, 50 and 90 %, and the finish flash.
            .init(name: "42-glow-dictation-15", hooks: .init(glow: .init(fill: 0.15, sheen: 0.35, flash: 0, strength: 1))) {
                make { $0.transcribingCount = 1 }
            },
            .init(name: "42-glow-dictation-50", hooks: .init(glow: .init(fill: 0.5, sheen: 0.55, flash: 0, strength: 1))) {
                make { $0.transcribingCount = 1 }
            },
            .init(name: "42-glow-dictation-90", hooks: .init(glow: .init(fill: 0.9, sheen: 0.7, flash: 0, strength: 1))) {
                make { $0.transcribingCount = 1 }
            },
            .init(name: "43-glow-polish-15", hooks: .init(glow: .init(fill: 0.15, sheen: 0.35, flash: 0, strength: 1))) {
                make { $0.isPolishingSelection = true }
            },
            .init(name: "43-glow-polish-50", hooks: .init(glow: .init(fill: 0.5, sheen: 0.55, flash: 0, strength: 1))) {
                make { $0.isPolishingSelection = true }
            },
            .init(name: "43-glow-polish-90", hooks: .init(glow: .init(fill: 0.9, sheen: 0.7, flash: 0, strength: 1))) {
                make { $0.isPolishingSelection = true }
            },
            .init(name: "44-glow-done-flash", hooks: .init(glow: .init(fill: 1, sheen: 0.8, flash: 0.85, strength: 1))) {
                make { $0.isPolishingSelection = true }
            },
            .init(name: "34-changes-short", hooks: .init(changesOpen: true)) { make { $0.polishDiff = Self.shortDiff } },
            .init(name: "35-changes-medium", hooks: .init(changesOpen: true)) { make { $0.polishDiff = Self.mediumDiff } },
            .init(name: "36-changes-real", hooks: .init(changesOpen: true)) { make { $0.polishDiff = Self.realDiff } },
            .init(name: "37-changes-long", hooks: .init(changesOpen: true)) { make { $0.polishDiff = Self.longDiff } },
            .init(name: "38-changes-tooltip", hooks: .init(changesOpen: true, changesHover: 3)) { make { $0.polishDiff = Self.realDiff } },
            .init(name: "39-changes-tooltip-top", hooks: .init(changesOpen: true, changesHover: 0)) { make { $0.polishDiff = Self.realDiff } },
            .init(name: "40-changes-original", hooks: .init(changesOpen: true, changesOriginal: true)) { make { $0.polishDiff = Self.realDiff } },
            .init(name: "41-changes-cleanup", hooks: .init(changesOpen: true)) { make { $0.polishDiff = Self.cleanupDiff } },
        ] + micKinds.flatMap { kind, name in
            [PillInspectionScene(name: "49-mic-" + kind.rawValue, hooks: .init(mic: kind, micName: name)) { make { $0.isRecording = true; $0.barLevel = 0.55 } },
             PillInspectionScene(name: "49-news-" + kind.rawValue, hooks: .init(mic: kind, micName: name, micNews: true)) { make { $0.isRecording = true; $0.barLevel = 0.55 } }]
        }
    }

    // Text for the Changes card.
    static let shortDiff = PolishDiff(original: "can you send me the file tmrw", polished: "Can you send me the file tomorrow?",
                                      model: "Ornith 9B")
    static let mediumDiff: PolishDiff = {
        var diff = PolishDiff(
            original: "hey so i checked the edit and its looking good but the second clip is to long, can we cut it down abit before friday",
            polished: "Hey, so I checked the edit and it's looking good, but the second clip is too long. Can we cut it down a bit before Friday?")
        diff.parts = [PolishPart("Ornith 9B", 5), PolishPart("rules", 2), PolishPart("held back", 1, held: true)]
        return diff
    }()
    static let realDiff = PolishDiff(
        original: "ok well finalise everything an dmake sure its installed anp erpoerly optimzied etc etc etc and make sure thatwe're not loading like thousand deicinomodels acorss all apps at ondce or whatever",
        polished: "Ok well finalise everything and make sure it's installed and properly optimized etc etc etc and make sure that we're not loading like thousand decision models across all apps at once or whatever")
    static let longDiff = PolishDiff(
        original: "so for the spring sale i think we shoud start with the email blast first because its cheaper to make and we can test subject lines quick, then once we know which one wins we move to the social posts. also the pricing page needs a new title its to long right now and nobody reads it. lets also check the faq section because half of the answers are from last year and the links look old. and can someone ask kavo if the new boxes arrived because we need fresh photos for all of this, ideally this week so we dont lose another weekend",
        polished: "So for the spring sale, I think we should start with the email blast first because it's cheaper to make and we can test subject lines quickly. Then, once we know which one wins, we move to the social posts. Also, the pricing page needs a new title; it's too long right now and nobody reads it. Let's also check the FAQ section, because half of the answers are from last year and the links look old. And can someone ask Kavo if the new boxes arrived? We need fresh photos for all of this, ideally this week, so we don't lose another weekend.")
    static let cleanupDiff = PolishDiff(
        original: "um so basically i was thinking we could uh move the call to thursday if that works for everyone",
        polished: "I was thinking we could move the call to Thursday, if that works for everyone.", autoCleanup: true)
}

/// Draws one scene on a stand-in screen: the panel sits where the panel would sit for that dock,
/// and a glass skin refracts the part of the screen the panel covers.
@MainActor
enum PillInspectionStage {
    static let screen = CGSize(width: 620, height: 400)

    static let menuBar: CGFloat = 24

    /// The camera notch in it, above the top-centre dock.
    static var menuBarNotch: some View {
        UnevenRoundedRectangle(bottomLeadingRadius: 8, bottomTrailingRadius: 8, style: .continuous)
            .fill(Color.black).frame(width: 150, height: menuBar)
    }

    /// A stand-in menu bar.
    static var menuBarView: some View {
        ZStack(alignment: .top) {
            Rectangle().fill(Color(white: 0.16, opacity: 0.92)).frame(width: screen.width, height: menuBar)
            HStack(spacing: 14) {
                ForEach(["Flow", "File", "Edit", "View"], id: \.self) { Text($0) }
                Spacer()
                Text("Fri 27 Nov  16:20")
            }
            .font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.85))
            .padding(.horizontal, 12).frame(width: screen.width, height: menuBar)
        }
        .frame(width: screen.width, height: menuBar)
    }

    static func render(state: RecordingState, scene: PillInspectionScene, dock: PillDockEdge,
                       backdrop: PillInspectionBackdrop, defaults: UserDefaults, wait: Double) async throws -> Data {
        let content = view(state: state, hooks: scene.hooks, dock: dock, backdrop: backdrop, defaults: defaults)
            .transaction { $0.disablesAnimations = true }
        return try await snapshot(content, size: screen, wait: wait) { scene.after?(state) }
    }

    /// The real pill on the stand-in screen (the Studio shows it live, a render takes its picture).
    static func view(state: RecordingState, hooks shown: PillInspectionHooks, dock: PillDockEdge,
                     backdrop: PillInspectionBackdrop, defaults: UserDefaults) -> some View {
        let panelSize = PillLayout.panelSize
        // Top docks hang under a stand-in menu bar; top centre also under a camera notch.
        let top = dock.pin.y == 0 && !dock.isSide
        let visible = CGRect(x: 0, y: 0, width: screen.width, height: screen.height - (top ? menuBar : 0))
        var origin = PillLayout.panelOrigin(dock: dock, sideFraction: 0.5, visible: visible, bottomY: 0)
        var hooks = shown
        // FLOW_INSPECTION_PLAIN=1: a screen without a notch.
        let notch = dock == .top && ProcessInfo.processInfo.environment["FLOW_INSPECTION_PLAIN"] != "1"
        let placement = PillPlacement()
        if notch {
            hooks.underNotch = true
            placement.notchWidth = 150
            placement.notchRadius = 8
            origin.y += 8
        }
        // NS coordinates (bottom-left) to the canvas (top-left).
        let panelRect = CGRect(x: origin.x, y: screen.height - origin.y - panelSize.height,
                               width: panelSize.width, height: panelSize.height)
        let still = PillBackdropFrame.still(backdrop.view(size: screen).offset(x: -panelRect.minX, y: -panelRect.minY)
                                                .frame(width: screen.width, height: screen.height, alignment: .topLeading),
                                            size: panelSize)
        let pill = OverlayPillView(state: state, onTap: {}, onPolish: { _ in }, onCancel: {}, onConfirm: {},
                                   onUndoCancel: {}, onUndoPaste: {}, onStopMeeting: {}, placement: placement)
            .environment(\.pillInspection, hooks)
            .environment(\.pillRendersOffscreen, true)
            .environment(\.pillBackdrop, still)
            .defaultAppStorage(defaults)
            .frame(width: panelSize.width, height: panelSize.height)
        return ZStack(alignment: .topLeading) {
            backdrop.view(size: screen).frame(width: screen.width, height: screen.height)
            // The pill's window floats above the menu bar.
            if top { menuBarView }
            // The window clips the pill at the panel's edges, as the real window does.
            pill.frame(width: panelSize.width, height: panelSize.height).clipped()
                .offset(x: panelRect.minX, y: panelRect.minY)
            // The notch itself has no pixels: whatever the pill draws there is not seen.
            if notch { menuBarNotch.frame(width: screen.width) }
        }
        .frame(width: screen.width, height: screen.height, alignment: .topLeading)
        .clipped()
        .environment(\.colorScheme, .dark)
    }

    /// Renders with SwiftUI's own renderer (the window snapshot path drops Metal shader effects).
    /// The view is first hosted for `wait` seconds so appear-time work and fades settle.
    static func snapshot<V: View>(_ content: V, size: CGSize, wait: Double, after: () -> Void = {}) async throws -> Data {
        let panel = NSPanel(contentRect: NSRect(x: -10000, y: -10000, width: size.width, height: size.height),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        let host = NSHostingView(rootView: content)
        host.frame = NSRect(origin: .zero, size: size)
        panel.contentView = host
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil); panel.close() }
        try await Task.sleep(for: .seconds(0.12))
        after()
        try await Task.sleep(for: .seconds(wait))
        let renderer = ImageRenderer(content: content.frame(width: size.width, height: size.height))
        renderer.scale = CGFloat(Double(ProcessInfo.processInfo.environment["FLOW_INSPECTION_SCALE"] ?? "") ?? 2)
        guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff), let data = bitmap.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        NotificationCenter.default.post(name: Notification.Name("flow.barHiddenCard"), object: nil, userInfo: ["show": false])
        return data
    }
}

/// Frame strips of the key transitions, at 0, 15, 30, 50 and 100% of the time each takes.
@MainActor
private struct PillTransitionStrip {
    let name: String
    let from: PillLookInput
    let to: PillLookInput
    var dock: PillDockEdge = .bottom

    static var all: [PillTransitionStrip] {
        func input(_ phase: PillPhase, _ dock: PillDockEdge = .bottom, _ change: (inout PillLookInput) -> Void = { _ in }) -> PillLookInput {
            var value = PillLookInput(phase: phase)
            value.dock = dock
            change(&value)
            return value
        }
        let selectText = FlowPillNotice.wispr(forToast: "Couldn't read selected text. Select text to polish.")
        let micCard = FlowPillNotice(kind: .microphone, message: "Microphone not responding. Check your microphone and permissions.")
        let cancelCard = FlowPillNotice(kind: .cancelled, message: "You can still get it back.",
                                        title: "Transcript cancelled", status: .alert, timeout: 8)
        return [
            .init(name: "01-resting-ready", from: input(.idle), to: input(.idle) { $0.hovered = true }),
            .init(name: "02-ready-tip", from: input(.idle) { $0.hovered = true },
                  to: input(.idle) { $0.hovered = true; $0.hoveredSegment = .dictate; $0.tipVisible = true }),
            .init(name: "03-ready-listening", from: input(.idle) { $0.hovered = true }, to: input(.recording)),
            .init(name: "04-listening-handsfree", from: input(.recording), to: input(.locked)),
            .init(name: "05-handsfree-thinking", from: input(.locked), to: input(.transcribing)),
            .init(name: "06-thinking-pasted", from: input(.transcribing), to: input(.undoPaste)),
            .init(name: "07-pasted-resting", from: input(.undoPaste), to: input(.idle)),
            .init(name: "08-listening-card", from: input(.recording), to: input(.idle) { $0.notice = micCard }),
            .init(name: "09-card-card", from: input(.idle) { $0.notice = micCard }, to: input(.idle) { $0.notice = cancelCard }),
            .init(name: "10-card-resting", from: input(.idle) { $0.notice = cancelCard }, to: input(.idle)),
            .init(name: "11-resting-line", from: input(.idle), to: input(.idle) { $0.notice = selectText }),
            .init(name: "12-polishing-polished",
                  from: input(.polishingSelection) { $0.polishTitle = "Checking" }, to: input(.polishDone)),
            .init(name: "13-left-ready", from: input(.idle, .left), to: input(.idle, .left) { $0.hovered = true }, dock: .left),
            .init(name: "14-left-handsfree-card", from: input(.locked, .left), to: input(.idle, .left) { $0.notice = micCard }, dock: .left),
            .init(name: "15-topright-listening", from: input(.idle, .topRight), to: input(.locked, .topRight), dock: .topRight),
            .init(name: "16-polished-changes", from: input(.polishDone),
                  to: input(.polishDone) { $0.changes = PillInspectionScene.realDiff }),
            .init(name: "17-changes-polished", from: input(.polishDone) { $0.changes = PillInspectionScene.realDiff },
                  to: input(.idle)),
            .init(name: "18-listening-warming", from: input(.recording), to: input(.warming)),
            .init(name: "19-warming-pasted", from: input(.warming), to: input(.undoPaste)),
            .init(name: "20-listening-livepolish", from: input(.recording),
                  to: input(.recording) { $0.livePolishText = "Send the draft first, then book the studio" }),
            .init(name: "21-error-line", from: input(.idle) { $0.showingError = true; $0.notice = selectText },
                  to: input(.idle) { $0.notice = selectText }),
        ]
    }

    static let fractions: [Double] = [0, 0.15, 0.3, 0.5, 1]

    static func render(_ strip: PillTransitionStrip, skin: PillSkin) async throws -> Data {
        let bounds = PillLayout.panelSize
        let a = PillLookBuilder.look(strip.from, skin: skin)
        let b = PillLookBuilder.look(strip.to, skin: skin)
        let ga = PillLayoutEngine.geometry(a, dock: strip.dock, in: bounds, skin: skin)
        let gb = PillLayoutEngine.geometry(b, dock: strip.dock, in: bounds, skin: skin)
        let motion = PillTransitions.spring(from: strip.from.phase, to: strip.to.phase, face: b.face, motion: skin.motion)
        let motor = PillMotor()
        motor.aim(a, geometry: ga, dock: strip.dock, spring: motion.spring, at: 0)
        motor.aim(b, geometry: gb, dock: strip.dock, spring: motion.spring, head: motion.head, at: 1)
        let duration = motor.settlesAt - 1
        // Each frame shows the part of the panel the pill uses, at full size.
        func area(_ g: PillGeometry) -> CGRect {
            PillSlot.allCases.reduce(CGRect.null) { r, slot in
                let f = g.slot(slot)
                return f.presence > 0 || slot == .body ? r.union(f.rect) : r
            }
        }
        let focus = area(ga).union(area(gb)).insetBy(dx: -28, dy: -22).intersection(CGRect(origin: .zero, size: bounds))
        let cell = focus.size
        let still = PillBackdropFrame.still(PillInspectionBackdrop.busy.view(size: bounds), size: bounds)
        let live = PillLiveValues(levels: PillInspectionScene.levels, barLevel: 0.45)
        let frames = HStack(spacing: 2) {
            ForEach(Array(fractions.enumerated()), id: \.offset) { _, fraction in
                let frame = motor.frame(at: 1 + fraction * duration)
                ZStack(alignment: .topLeading) {
                    (skin.isGlass ? AnyView(PillInspectionBackdrop.busy.view(size: bounds)) : AnyView(PillInspectionBackdrop.dark.view(size: bounds)))
                        .frame(width: bounds.width, height: bounds.height)
                    PillFrameView(frame: frame, live: live, actions: PillActions(), pointer: PillPointer())
                    Text("\(Int(fraction * 100))%").font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white).padding(3).background(Color.black.opacity(0.55))
                        .offset(x: focus.minX + 4, y: focus.minY + 4)
                }
                .frame(width: bounds.width, height: bounds.height, alignment: .topLeading)
                .environment(\.pillBackdrop, still)
                .offset(x: -focus.minX, y: -focus.minY)
                .frame(width: cell.width, height: cell.height, alignment: .topLeading)
                .clipped()
            }
        }
        .environment(\.pillSkin, skin.adapted(toBackdropLuma: skin.isGlass ? still?.luma : nil))
        .environment(\.pillRendersOffscreen, true)
        .environment(\.colorScheme, .dark)
        .transaction { $0.disablesAnimations = true }
        let size = CGSize(width: cell.width * CGFloat(fractions.count) + 2 * CGFloat(fractions.count - 1), height: cell.height)
        return try await PillInspectionStage.snapshot(frames, size: size, wait: 0.3)
    }
}
#endif

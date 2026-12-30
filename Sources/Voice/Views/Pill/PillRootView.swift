import SwiftUI
import AppKit

// MARK: - The pill
//
// The panel hosts this view. It gathers the engine's state and the pointer into a
// `PillLookInput`, asks `PillLookBuilder` for the look, lays the look out from the dock's pinned
// point (`PillLayoutEngine`) and hands both to `PillMotionView`, whose motor takes the pill there from
// wherever it is. `PillTransitions` picks the spring.

struct OverlayPillView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.pillInspection) private var inspection
    @Environment(\.pillBackdrop) private var backdrop
    @Bindable var state: RecordingState
    @AppStorage("voice.pillPosition") private var anchor = "bottomCenter"
    @AppStorage("pillSkin") private var storedSkin = "glass"
    @AppStorage("flow.lastPolishLevel") private var lastPolishLevel = "medium"
    /// Diagnostic chip with the last polish engine. Off by default.
    @AppStorage("voice.showEnginePill") private var showEnginePill = false

    var onTap: (() -> Void)?
    /// Polish closure carries the cleanup level: "light" / "medium" / "heavy".
    var onPolish: ((String) -> Void)?
    var onCancel: (() -> Void)?
    var onConfirm: (() -> Void)?
    var onUndoCancel: (() -> Void)?
    var onUndoPaste: (() -> Void)?
    var onStopMeeting: (() -> Void)?
    var onPhaseChange: ((PillPhase) -> Void)?
    /// The clickable area in the hosting view's top-left coordinates.
    var onHitAreaChange: ((CGRect) -> Void)?
    /// The live capture behind the panel (glass skins). Offscreen renders pass a still instead.
    var backdropSource: PillBackdrop?
    /// Tucked at rest and under a notch: set by the panel (`PillIdleTuck`, `PillTopDock`).
    var placement = PillPlacement()
    @State private var callHover = false

    /// The phase shown before the current render: decides how the next change moves.
    @State private var shownPhase: PillPhase = .idle
    /// The phase the pill actually drew last (the held working phase while its glow finishes), so the
    /// move out of a held face springs instead of snapping.
    @State private var drawnPhase: PillPhase = .idle
    // Idle hover: open while the pointer is on the pill (or a menu from it is open), with the
    // 100 ms hold of `FlowPillMachine`.
    @State private var hoverMachine = FlowPillMachine()
    @State private var hoverSources: Set<String> = []
    @State private var hoveredSegment: PillReadySegment?
    @State private var tipShown = false
    @State private var tipTask: Task<Void, Never>?
    @State private var collapseTask: Task<Void, Never>?
    /// Hands-free just began: the tip says how to stop for a moment, later only on hover.
    @State private var justLocked = false
    @State private var lockTipTask: Task<Void, Never>?
    @State private var hiddenForHour = false
    @State private var pointer = PillPointer()
    /// When the running meeting started (first seen), for the meeting face's elapsed timer.
    @State private var meetingSince: Date?
    /// Real progress from the polish engine (`PillPolishSignal`), reset for each polish.
    @State private var polishState = PillPolishState()
    /// The work the glow bar follows (dictation cleanup or Opt+1), and the working phase kept on screen
    /// for the bar's last sweep and flash after the work ends.
    @State private var glow: PillGlowTrack?
    @State private var heldPhase: PillPhase?
    @State private var holdTask: Task<Void, Never>?
    /// Moving to another screen or place: 1 while away, a few points past its own edge; 0 once it is there.
    @State private var away: CGFloat = 0
    @State private var engineToast: EngineToastSnapshot?
    @State private var engineToastShownAt: Date?
    @State private var engineToastDismissTask: Task<Void, Never>?
    @State private var engineToastDetailsOpen = false
    @State private var lastObservedEngine: String?
    /// The finished polish whose Changes card is open (the pill grows into it), and its Original toggle.
    @State private var changesOpenID: UUID?
    @State private var changesOriginal = false
    @State private var livePolishText: String?

    private var currentBackdrop: PillBackdropFrame? { backdropSource?.frame ?? backdrop }
    private var skin: PillSkin {
        let base = PillSkin.named(storedSkin)
        // Under a camera notch the pill is the notch, opening: the hardware's black in every state.
        if underNotch { return base.underNotch() }
        // The first frame can arrive while a result is already visible. Choose ink
        // synchronously, including for stand-in screens with no display ID.
        let first = backdropDisplayID == nil || backdropDisplayID != currentBackdrop?.displayID
        let bright = PillInk.bright(brightBehind, luma: currentBackdrop?.luma,
                                    busy: !first && phase != .idle && phase != .polishDone)
        return base.adapted(toBackdropLuma: bright ? 1 : 0)
    }
    private var underNotch: Bool { dock == .top && (placement.underNotch || inspection.underNotch) }
    /// The held light-or-dark choice for glass skins (see `PillInk`).
    @State private var brightBehind = false
    @State private var backdropDisplayID: CGDirectDisplayID?
    private var dock: PillDockEdge { placement.dock ?? PillDockEdge.from(anchor: anchor) }
    private var open: Bool { hoverMachine.state == .ready }

    private var phase: PillPhase {
        PillPhaseResolver.phase(
            isRecording: state.isRecording && !state.isShortcutProvisional,
            isLocked: state.isLocked,
            pendingStart: state.pendingRecordingStart && !state.isShortcutProvisional,
            isTranscribing: state.isTranscribing,
            isPolishingSelection: state.isPolishingSelection,
            showingCancelled: state.showingCancelledToast,
            showingUndoPaste: state.showingUndoPasteToast,
            showingPolishDone: state.polishDiff != nil,
            // Read only while a dictation waits, so rest never observes it.
            warming: inspection.speechWarming || PillWarmGate.shared.speechWarming)
    }

    /// What is drawn also decides what can be clicked.
    private var shownWorkPhase: PillPhase { phase == .idle || phase == .polishDone ? (heldPhase ?? phase) : phase }

    private var input: PillLookInput {
        var input = PillLookInput()
        let phase = shownWorkPhase
        input.phase = phase
        input.dock = dock
        input.hovered = open || inspection.idleExpanded
        input.hoveredSegment = hoveredSegment ?? inspection.tip.flatMap(PillReadySegment.init(rawValue:))
        input.tipVisible = tipShown || inspection.tip != nil
        input.lockTipVisible = phase == .locked && (justLocked || inspection.justLocked)
        input.notice = state.flowNotice
        if phase == .recording || phase == .locked {
            let mic = PillMic.shared
            input.mic = inspection.mic ?? mic.current?.kind
            input.micName = inspection.micName ?? mic.current?.name
            input.micHint = inspection.micNews ? inspection.micName : mic.news
            input.bodyHovered = hoverSources.contains("body")
        }
        input.showingError = state.showingErrorPill
        input.hiddenForHour = hiddenForHour
        input.meeting = state.isCapturingMeeting
        input.meetingPaused = state.isPaused
        input.meetingDismissable = state.meetingCanDismiss
        input.meetingDetected = state.isMeetingAppActive
        if phase == .polishingSelection {
            input.polishMode = state.polishMode
            input.polishTitle = state.polishMode.title(stage: state.polishWorkStage, loading: polishState.loadingModel)
        }
        if phase == .polishDone { input.polishMode = state.polishDiff?.mode ?? .normal }
        input.autoCleanup = state.polishDiff?.autoCleanup ?? false
        if let diff = state.polishDiff, changesOpenID == diff.id || inspection.changesOpen {
            input.changes = diff
            input.changesOriginal = changesOriginal || inspection.changesOriginal
        }
        input.wandLabel = IdleWandMenu.items.first { $0.level == lastPolishLevel }?.label ?? "Polish"
        input.tucked = placement.tucked || inspection.tucked
        input.underNotch = underNotch
        input.notchRadius = placement.notchRadius
        input.notchWidth = placement.notchWidth
        input.reduceMotion = reduceMotion
        if phase == .recording || phase == .locked {
            input.livePolishText = inspection.livePolishText ?? livePolishText
        }
        return input
    }

    var body: some View {
        // A trial value changed (`scripts/pill set`, the Studio): draw with it.
        let _ = PillTuningWatch.shared.revision
        let call = FlowVoiceCall.shared
        let liveCall = call.active && phase == .idle && !state.isCapturingMeeting
        let look = PillLookBuilder.look(input, skin: skin)
        let motion = PillTransitions.spring(from: drawnPhase, to: shownWorkPhase, face: look.face, motion: skin.motion)
        GeometryReader { geo in
            let lifted = pointer.location != nil && !look.face.isResting && !look.face.isCard
            let lift = reduceMotion ? 1 : (pointer.pressed && lifted ? skin.motion.pressSink : lifted ? skin.motion.hoverLift : 1)
            let geometry = PillLayoutEngine.geometry(look, dock: dock, in: geo.size, skin: skin)
            if liveCall {
                let expanded = callHover || NSWorkspace.shared.isVoiceOverEnabled
                let size = expanded ? FlowVoiceFace.controls : FlowVoiceFace.resting
                let origin = CGPoint(x:6 + dock.pin.x * (geo.size.width-size.width-12),
                                     y:6 + dock.pin.y * (geo.size.height-size.height-12))
                let area = CGRect(origin:origin,size:size)
                FlowVoiceFace(call:call, controlsVisible:expanded)
                    .onHover { inside in
                        withAnimation(reduceMotion ? nil : .easeOut(duration:0.14)) { callHover = inside }
                    }
                    .position(x:area.midX,y:area.midY)
                    .onDisappear { callHover = false }
                    .onChange(of:area,initial:true) { _, rect in onHitAreaChange?(rect) }
                    .transition(.opacity.combined(with:.scale(scale:0.86,anchor:dock.pin)))
            } else {
            PillMotionView(look: look, geometry: geometry, dock: dock, spring: motion.spring, head: motion.head,
                           live: live, actions: actions, pointer: pointer)
                .contentShape(Rectangle())
                .opacity(look.opacity)
                .animation(reduceMotion ? nil : .easeInOut(duration: look.face == .tucked ? 0.4 : 0.16), value: look.opacity)
                .offset(x: away * PillScreenSwitch.travel(dock).width, y: away * PillScreenSwitch.travel(dock).height)
                .scaleEffect(lift, anchor: dock.pin)
                // A press sinks at once; only the release eases back.
                .animation(reduceMotion || pointer.pressed ? nil : skin.motion.hover, value: lift)
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let location):
                        let inside = PillLayoutEngine.hitArea(geometry).insetBy(dx: -2, dy: -2).contains(location)
                        setPointerLocation(inside ? location : nil)
                        setHover("body", inside)
                    case .ended:
                        setPointerLocation(nil)
                        setHover("body", false)
                    }
                }
                .simultaneousGesture(DragGesture(minimumDistance: 0)
                    .onChanged { _ in if !pointer.pressed { pointer.pressed = true } }
                    .onEnded { _ in pointer.pressed = false })
                .onChange(of: PillLayoutEngine.hitArea(geometry), initial: true) { _, area in
                    onHitAreaChange?(area)
                }
                .onChange(of: state.isCapturingMeeting, initial: true) { _, on in meetingSince = on ? (meetingSince ?? Date()) : nil }
            }
        }
        .animation(reduceMotion ? nil : .spring(duration:0.32,bounce:0),value:liveCall)
        .onChange(of:liveCall,initial:true) { _, active in onPhaseChange?(active ? .locked : phase) }
        .overlay(alignment: .top) { engineToastView }
        .opacity(placement.fullscreenSuppressed ? 0 : 1)
        .accessibilityHidden(placement.fullscreenSuppressed)
        .environment(\.pillSkin, skin)
        .environment(\.pillBackdrop, currentBackdrop)
        .onAppear {
            shownPhase = phase
            drawnPhase = shownWorkPhase
            onPhaseChange?(phase)
            lastObservedEngine = PolishStatus.shared.lastEngine
        }
        .onChange(of: currentBackdrop?.displayID, initial: true) { _, id in
            guard let id, backdropDisplayID != id else { return }
            backdropDisplayID = id
            brightBehind = PillInk.bright(false, luma: currentBackdrop?.luma, busy: false)
        }
        .onChange(of: currentBackdrop?.luma, initial: true) { _, luma in
            brightBehind = PillInk.bright(brightBehind, luma: luma, busy: phase != .idle)
        }
        .onChange(of: phase) { _, next in
            // Back at rest: take the screen behind as it is now.
            if next == .idle { brightBehind = PillInk.bright(brightBehind, luma: currentBackdrop?.luma, busy: false) }
        }
        .onChange(of: phase) { _, next in phaseChanged(to: next) }
        .onChange(of: shownWorkPhase) { _, drawn in drawnPhase = drawn }
        .onChange(of: state.flowNotice) { _, _ in onPhaseChange?(phase) }
        .onChange(of: state.isCapturingMeeting) { _, _ in onPhaseChange?(phase) }
        // One-line notices leave by themselves; cards run their own timer.
        .task(id: state.flowNotice?.id) {
            guard let notice = state.flowNotice, !notice.isCard else { return }
            try? await Task.sleep(for: .seconds(notice.timeout ?? 3))
            if !Task.isCancelled, state.flowNotice?.id == notice.id { state.flowNotice = nil }
        }
        .task(id: phase == .recording || phase == .locked) {
            if phase == .recording || phase == .locked { await PillMicWatch.follow(level: { state.barLevel }) }
            else { PillMic.shared.rest() }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("flow.barHiddenCard"))) { note in
            hiddenForHour = note.userInfo?["show"] as? Bool ?? false
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("flow.pillPointerChanged"))) { note in
            setHover("panel", note.userInfo?["inside"] as? Bool ?? false)
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("flow.pillPointerExited"))) { _ in
            hoverSources = hoverSources.intersection(["menu"])
            pointer = PillPointer()
            feedHover()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("flow.pillMenu"))) { note in
            let menuOpen = note.userInfo?["open"] as? Bool ?? false
            if menuOpen { clearTip() }
            setHover("menu", menuOpen)
        }
        .onChange(of: reduceMotion) { _, reduced in
            if reduced { resetScreenMorph(); cancelCompletionHold() }
        }
        .onReceive(NotificationCenter.default.publisher(for: PillScreenSwitch.notification)) { note in
            let direction = note.userInfo?[PillScreenSwitch.phaseKey] as? String
            guard !reduceMotion, direction != "reset" else {
                resetScreenMorph()
                return
            }
            if direction == "out" {
                // A pointer hovering on the old screen cannot open the new screen's tip.
                pointer = PillPointer()
                hoverSources = hoverSources.intersection(["menu"])
                clearTip()
                feedHover()
                withAnimation(.easeIn(duration: PillScreenSwitch.outSeconds)) { away = 1 }
            } else if direction == "in" {
                withAnimation(.easeOut(duration: PillScreenSwitch.inSeconds)) { away = 0 }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: PillPolishSignal.notification)) { note in
            guard phase == .polishingSelection, state.polishMode == .normal else { return }
            let signal = PillPolishSignal(notification: note)
            polishState.apply(signal)
            if var track = glow, track.kind == .polish, !track.isComplete {
                let now = Date.timeIntervalSinceReferenceDate
                track.setLoading(signal.loadingModel, at: now)
                if let fraction = signal.fraction { track.report(fraction: fraction, at: now) }
                glow = track
            }
        }
        .environment(\.pillPolish, polishState)
        .environment(\.pillGlow, glow)
        .environment(\.pillGlowFreeze, inspection.glow)
        .onReceive(NotificationCenter.default.publisher(for: .voicePolishComplete)) { _ in presentEngineToast() }
        // Ignored unless the flag is on and a recording runs; each recording starts empty (see `phaseChanged`).
        .onReceive(NotificationCenter.default.publisher(for: PillLivePolishSignal.notification)) { note in
            guard PillLivePolishSignal.flagEnabled, phase == .recording || phase == .locked else { return }
            let text = PillLivePolishSignal(notification: note).text
            if text != livePolishText { livePolishText = text.isEmpty ? nil : text }
        }
        .onChange(of: PolishStatus.shared.lastEngine) { _, newValue in
            if newValue != lastObservedEngine { lastObservedEngine = newValue; presentEngineToast() }
        }
    }

    // MARK: State changes

    private func resetScreenMorph() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { away = 0 }
    }

    private func cancelCompletionHold() {
        holdTask?.cancel()
        holdTask = nil
        heldPhase = nil
        if glow?.isComplete == true { glow = nil }
    }

    private func phaseChanged(to next: PillPhase) {
        Telemetry.log("pill.phase", properties: ["phase": "\(next)", "from": "\(shownPhase)"])
        let previous = shownPhase
        shownPhase = next
        if next != .recording && next != .locked { livePolishText = nil }
        if next.keepsPillVisible {
            collapseTask?.cancel()
        }
        if heldPhase != nil && next != .idle && next != .polishDone { cancelCompletionHold() }
        // Each polish starts its fill from nothing; a finished one leaves no progress behind.
        if (next == .polishingSelection) != (previous == .polishingSelection) { polishState = PillPolishState() }
        updateGlow(from: previous, to: next)
        // Recording started or stopped: one tap each (the system plays it only on a trackpad).
        let recordingNow: (PillPhase) -> Bool = { [.recording, .locked].contains($0) }
        if recordingNow(next) != recordingNow(previous) {
            if recordingNow(next) { PillHaptics.start() } else { PillHaptics.done() }
        }
        if previous == .recording && next == .locked { PillHaptics.lock() }
        if next != .idle {
            _ = hoverMachine.send(.backend(.resting))
            clearTip()
            postHover()
        }
        lockTipTask?.cancel()
        justLocked = next == .locked
        if justLocked {
            lockTipTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(PillRules.lockTipSeconds))
                if !Task.isCancelled { justLocked = false }
            }
        }
        // Starting a dictation dismisses any notice, so the listening pill is always seen.
        if [.starting, .recording, .locked].contains(next), state.flowNotice != nil { state.flowNotice = nil }
        onPhaseChange?(next)
    }

    /// Starts the glow when work starts; when it ends well, sweeps it to full with a flash and keeps the
    /// working face for `PillGlowTrack.holdSeconds` before the pill moves on. Cancels and errors drop it.
    private func updateGlow(from previous: PillPhase, to next: PillPhase) {
        let now = Date.timeIntervalSinceReferenceDate
        let working: (PillPhase) -> Bool = { $0 == .transcribing || $0 == .polishingSelection }
        if working(next) {
            holdTask?.cancel()
            heldPhase = nil
            if next == .transcribing, glow?.kind != .dictation || glow?.isComplete == true {
                glow = PillGlowTrack(kind: .dictation, start: now,
                                     expected: PillWorkTiming.dictationSeconds(audioSeconds: state.lastRecordingSeconds))
            } else if next == .polishingSelection, glow?.kind != .polish || glow?.isComplete == true {
                var track = PillGlowTrack(kind: .polish, start: now,
                                          expected: PillWorkTiming.polishSeconds(words: state.polishWords))
                track.setLoading(polishState.loadingModel, at: now)
                glow = track
            }
            return
        }
        guard working(previous), var track = glow, !track.isComplete else {
            if !working(previous) && heldPhase == nil { glow = nil }
            if [.starting, .recording, .locked].contains(next) { holdTask?.cancel(); heldPhase = nil; glow = nil }
            return
        }
        // Only a good ending gets the sweep: a dictation that lands, or a polish with a result to show.
        // A polish that goes straight back to rest changed nothing or failed.
        let landed = previous == .polishingSelection ? next == .polishDone : next == .idle
        guard landed, !state.showingErrorPill, !reduceMotion else {
            glow = nil
            heldPhase = nil
            return
        }
        track.complete(at: now)
        glow = track
        heldPhase = previous
        holdTask?.cancel()
        holdTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(PillGlowTrack.holdSeconds))
            guard !Task.isCancelled else { return }
            heldPhase = nil
            glow = nil
        }
    }

    // MARK: Hover

    private func setHover(_ source: String, _ inside: Bool) {
        // Most pointer moves change nothing: skip the state write so SwiftUI does not re-render.
        let changed = inside ? hoverSources.insert(source).inserted : hoverSources.remove(source) != nil
        guard changed else { return }
        feedHover()
    }

    /// The pointer's place for the glass highlight. A move under 4 pt is not written: every write
    /// re-renders the pill, and a 4 pt step is below what the soft highlight shows.
    private func setPointerLocation(_ location: CGPoint?) {
        guard let location else {
            if pointer.location != nil { pointer.location = nil }
            return
        }
        if let current = pointer.location, abs(current.x - location.x) < 4, abs(current.y - location.y) < 4 { return }
        pointer.location = location
    }

    private func feedHover() {
        guard phase == .idle else { return }
        send(hoverSources.isEmpty ? .pointerExited : .pointerEntered)
    }

    private func send(_ event: FlowPillEvent) {
        let wasOpen = open
        for effect in hoverMachine.send(event) {
            if case .scheduleCollapse(let generation, let ms) = effect {
                // One timer at a time: a newer change replaces the pending one instead of queueing behind it.
                collapseTask?.cancel()
                collapseTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(ms))
                    guard !Task.isCancelled else { return }
                    send(.collapseElapsed(generation))
                }
            }
        }
        if wasOpen != open {
            if !open { clearTip() }
            PillDebugLog.write("hover.open=\(open)")
            postHover()
        }
    }

    private func postHover() {
        NotificationCenter.default.post(name: Notification.Name("voice.pillIdleHover"), object: nil,
                                        userInfo: ["expanded": open])
    }

    private func hoverSegment(_ segment: PillReadySegment?) {
        tipTask?.cancel()
        if segment == nil {
            // Leaving one button for the next keeps the tip; leaving the pill clears it.
            tipTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(60))
                guard !Task.isCancelled else { return }
                clearTip()
            }
            return
        }
        hoveredSegment = segment
        if tipShown || hoverSources.contains("menu") { return }
        let delay = segment == .dictate ? skin.motion.tooltipDelayMilliseconds : skin.motion.pickerTooltipDelayMilliseconds
        tipTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(delay))
            guard !Task.isCancelled, hoveredSegment == segment, open else { return }
            tipShown = true
        }
    }

    private func clearTip() {
        tipTask?.cancel()
        tipShown = false
        hoveredSegment = nil
    }

    // MARK: Actions

    private var live: PillLiveValues {
        // The bars read it themselves, through `meter`.
        return PillLiveValues(levels: state.isCapturingMeeting ? state.audioLevels : [], barLevel: 0,
                              lastPolishLevel: lastPolishLevel, meetingStartedAt: meetingSince,
                              meetingProblem: state.meetingCaptureProblem, meter: { state.barLevel }, micName: PillMic.shared.current?.name)
    }

    private var actions: PillActions {
        var a = PillActions()
        a.dictate = { clearTip(); onTap?() }
        a.polish = { level in clearTip(); onPolish?(level) }
        a.polishOptions = {
            clearTip()
            FlowPolishMenu.show(current: lastPolishLevel) { level in
                lastPolishLevel = level
                onPolish?(level)
            }
        }
        a.newNote = { clearTip(); NotificationCenter.default.post(name: .voiceStartMeetingManual, object: nil) }
        a.cancel = { PillHaptics.press(); onCancel?() }
        a.finish = { if phase == .recording || phase == .locked { PillHaptics.press(); onConfirm?() } }
        // The pill itself grows into the Changes card; no window.
        a.openChanges = {
            guard let diff = state.polishDiff else { return }
            PillHaptics.press()
            changesOriginal = false
            changesOpenID = diff.id
        }
        let openDiff = state.polishDiff?.id
        a.closeChanges = {
            guard changesOpenID != nil else { return }
            changesOpenID = nil
            changesOriginal = false
            if let openDiff, state.polishDiff?.id == openDiff { state.polishDiff = nil }
        }
        a.toggleChangesOriginal = {
            changesOriginal.toggle()
            if changesOriginal, state.polishDiff?.mode == .normal, let id = state.polishDiff?.id {
                FlowRunLog.followup(id: id.uuidString, kind: "opt1", followup: "original-shown")
            }
        }
        a.undoCancel = { onUndoCancel?() }
        a.undoPaste = { onUndoPaste?() }
        a.hideChanges = { state.polishDiff = nil }
        a.undoHide = { NotificationCenter.default.post(name: Notification.Name("flow.undoBarHide"), object: nil) }
        a.stopMeeting = { PillHaptics.press(); onStopMeeting?() }
        a.discardMeeting = { PillHaptics.press(); NotificationCenter.default.post(name: .voiceDiscardMeetingRequested, object: nil) }
        a.openMeeting = {
            NotificationCenter.default.post(name: .voiceOpenMeetingFromNotification, object: nil,
                                            userInfo: ["meetingId": state.activeMeetingId?.uuidString ?? ""])
        }
        let shown = state.flowNotice?.id
        a.dismissNotice = { if state.flowNotice?.id == shown { state.flowNotice = nil } }
        a.copyRecovery = { id in
            guard state.flowNotice?.id == id, let text = state.flowNotice?.recoveryText else { return false }
            return DictationPasteboard.write(text)
        }
        a.hoverSegment = { hoverSegment($0) }
        return a
    }

    // MARK: Engine diagnostics (voice.showEnginePill)

    @ViewBuilder private var engineToastView: some View {
        if let snapshot = engineToast, let shownAt = engineToastShownAt {
            EnginePolishToast(snapshot: snapshot, shownAt: shownAt, detailsOpen: $engineToastDetailsOpen, onTap: {
                engineToastDismissTask?.cancel()
                engineToastDismissTask = nil
                engineToastDetailsOpen.toggle()
            })
            .transition(.opacity)
        }
        if showEnginePill { EnginePolishDebugChip().allowsHitTesting(false) }
    }

    private func presentEngineToast() {
        guard showEnginePill else { return }
        let status = PolishStatus.shared
        guard let engine = status.lastEngine, !engine.isEmpty else { return }
        let latencyMs: Int = {
            if status.lastLatencyMs > 0 { return status.lastLatencyMs }
            if engine.hasPrefix("cloud:groq") { return GroqPolisher.shared.lastLatencyMs }
            if engine.hasPrefix("cloud:") { return CerebrasPolisher.shared.lastLatencyMs }
            if engine.hasPrefix("local:") { return Qwen3Polisher.shared.lastLatencyMs }
            return 0
        }()
        withAnimation(.easeOut(duration: 0.22)) {
            engineToast = EngineToastSnapshot(engine: engine, latencyMs: latencyMs, reason: status.lastReason,
                                              inputWordCount: status.lastInputWordCount,
                                              outputWordCount: status.lastOutputWordCount,
                                              fallbackCount: status.lastFallbackCount,
                                              sanitizerRejected: status.lastSanitizerRejected)
            engineToastShownAt = Date()
            engineToastDetailsOpen = false
        }
        engineToastDismissTask?.cancel()
        engineToastDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(PillTiming.engineToastSeconds))
            if Task.isCancelled || engineToastDetailsOpen { return }
            withAnimation(.easeIn(duration: 0.3)) { engineToast = nil; engineToastShownAt = nil }
        }
    }
}

// The call owns no transcript or audio in Flow. Only a short-lived status
// heartbeat crosses the app boundary. An exited PURE cannot strand the pill.
@MainActor @Observable
final class FlowVoiceCall: NSObject {
    static let shared = FlowVoiceCall()
    var id = ""
    var label = ""
    var symbols = [String]()
    var count = 0
    var started = false
    var level = 0.0
    var hue = 0.976
    var saturation = 0.88
    var canInterrupt = false
    var accent: Color { Color(hue:hue,saturation:saturation,brightness:0.98) }
    var muted = false
    var sharing = false
    var since = Date()
    @ObservationIgnored private var last = Date.distantPast
    // Visibility only. The session token and expiry timer follow PURE even
    // while the call is hidden, so returning to another app is instant.
    private var mode = "away"
    private var pureFrontmost = false
    var active: Bool { !id.isEmpty && (mode == "always" || (mode == "away" && !pureFrontmost)) }

    @objc private func foregroundChanged(_ note:Notification) {
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        pureFrontmost = (app ?? NSWorkspace.shared.frontmostApplication)?.bundleIdentifier == "local.jordan.pcmonitor.sender"
    }

    override init() {
        super.init()
        pureFrontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "local.jordan.pcmonitor.sender"
        NSWorkspace.shared.notificationCenter.addObserver(self,selector:#selector(foregroundChanged(_:)),
            name:NSWorkspace.didActivateApplicationNotification,object:nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(receive(_:)), name: .init("local.jordan.pure.call.status"), object:nil, suspensionBehavior:.deliverImmediately)
    }

    @objc private func receive(_ note: Notification) {
        guard let info = note.userInfo as? [String:String], let token = info["id"], UUID(uuidString:token) != nil else { return }
        guard info["active"] == "1" else { if token == id { id = "" }; return }
        let preference = info["pillMode"] ?? "away"
        let nextMode = preference == "never" || preference == "always" ? preference : "away"
        if mode != nextMode { mode = nextMode }
        let starting = id != token
        if id != token {
            id = token
            started = false
            symbols = []
            count = 0
        }
        if !started && info["ready"] == "1" {
            since = Date(timeIntervalSince1970:Double(info["start"] ?? "") ?? Date().timeIntervalSince1970)
            started = true
        }
        if let h=Double(info["hue"] ?? ""), (0...1).contains(h), h != hue { hue=h }
        if let sat=Double(info["sat"] ?? ""), (0...1).contains(sat), sat != saturation { saturation=sat }
        let canStop=info["canStop"] == "1"
        if canInterrupt != canStop { canInterrupt=canStop }
        let icons = ["research":"globe", "page":"safari", "memory":"brain", "calendar":"calendar",
                     "block":"calendar", "brief":"calendar", "maps":"map", "task":"checklist", "tasks":"checklist",
                     "computer":"cursorarrow", "files":"folder", "media":"play.rectangle", "person":"person",
                     "waiting":"bubble.left", "pi":"terminal", "project":"folder", "terminal":"terminal", "draft":"square.and.pencil", "source":"link",
                     "screen":"display", "image":"photo","video":"film","document":"doc.text"]
        let keys = (info["tools"] ?? "").prefix(128).split(separator:",")
        let updated = Array(keys.compactMap { icons[String($0)] }.prefix(2))
        if symbols != updated { symbols = updated }
        if count != keys.count { count = keys.count }
        let next = String((info["label"] ?? "Connecting").prefix(17))
        if next != label { label = next }
        let volume = min(1,max(0,Double(info["level"] ?? "") ?? 0))
        if abs(level-volume) > 0.02 { level = volume }
        let mute = info["muted"] == "1", screen = info["sharing"] == "1"
        if muted != mute { muted = mute }
        if sharing != screen { sharing = screen }
        last = Date()
        if starting {
            // Prime the dictionary mirror even before the first dictation after login.
            Task.detached(priority: .utility) { _ = AutoDictionary.shared.currentRevision }
            Task { @MainActor in
                while self.id == token {
                    try? await Task.sleep(for:.seconds(1))
                    if self.id == token && Date().timeIntervalSince(self.last) > 4 { self.id = "" }
                }
            }
        }
    }

    func action(_ name: String) {
        DistributedNotificationCenter.default().postNotificationName(.init("local.jordan.pure.call.control"),object:nil,userInfo:["id":id,"action":name],deliverImmediately:true)
    }
}

// Only deliberate interaction changes size. The dock pin stays fixed.
private struct FlowVoiceFace: View {
    static let resting = CGSize(width:86,height:22)
    static let controls = CGSize(width:110,height:28)
    let call: FlowVoiceCall
    @Environment(\.accessibilityReduceMotion) private var reduce
    let controlsVisible: Bool

    var body: some View {
        ZStack {
            FlowCallGlass(call:call, dimmed:controlsVisible)
            if controlsVisible {
                HStack(spacing:0) {
                    control("mute",call.muted ? "mic.slash.fill" : "mic.fill",call.muted ? "Unmute" : "Mute")
                        .disabled(!call.started)
                    control("details",call.sharing ? "rectangle.on.rectangle" : "bubble.left","Open Chat and activity")
                    control("interrupt","stop.fill","Stop reply")
                        .disabled(!call.canInterrupt)
                        .opacity(call.canInterrupt ? 1 : 0.32)
                    control("stop","phone.down.fill","End call")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .transition(.opacity)
            } else {
                HStack(spacing:0) {
                    if call.muted { Image(systemName:"mic.slash.fill") }
                    Spacer()
                    if call.sharing { Image(systemName:"rectangle.on.rectangle.fill") }
                }
                .font(.system(size:10,weight:.medium))
                .foregroundStyle(.white)
                .padding(.horizontal,10)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            }
        }
        .frame(width:controlsVisible ? Self.controls.width : Self.resting.width,
               height:controlsVisible ? Self.controls.height : Self.resting.height)
        .contentShape(Capsule())
        .animation(reduce ? nil : .easeOut(duration:0.14),value:controlsVisible)
        .contextMenu {
            Button("Open Chat") { call.action("details") }
            Button(call.sharing ? "Stop sharing" : "Share a window or display") { call.action("screen") }
            if call.canInterrupt { Button("Stop reply") { call.action("interrupt") } }
            Button("End call") { call.action("stop") }
        }
        .accessibilityElement(children:.contain)
        .accessibilityLabel("PURE voice call")
        .accessibilityValue(call.label)
        .shadow(color:.black.opacity(0.18),radius:3,y:1)
    }

    private func control(_ action:String,_ icon:String,_ title:String) -> some View {
        Button { call.action(action) } label: {
            Image(systemName:icon)
                .font(.system(size:10.5,weight:.semibold))
                .frame(width:23,height:21)
                .background(action == "stop" ? Color(red:0.85,green:0.1,blue:0.22) : .clear,in:Capsule())
                .frame(width:25,height:28)
                .contentShape(Rectangle())
        }.help(title).accessibilityLabel(title)
    }
}

private struct FlowCallGlass: View {
    let call: FlowVoiceCall
    let dimmed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var response = 0.0
    @State private var entered = Date()

    var body: some View {
        let still = reduce || call.muted || dimmed
        let strength = still ? 0 : response
        let accent = call.muted ? Color.gray : call.accent
        let warm = Color(hue:(call.hue+0.062).truncatingRemainder(dividingBy:1),
                         saturation:call.saturation*0.60,brightness:1)
        let fixed = solid || contrast == .increased
        ZStack {
            Capsule().fill(Color(white:0.045).opacity(fixed ? 1 : (dimmed ? 0.74 : (call.sharing || call.muted ? 0.53 : 0.32))))
            TimelineView(.animation(minimumInterval:response > 0.1 ? 1/30.0 : 1/15.0,paused:still)) { tick in
                FlowCallLight(accent:accent, highlight:call.muted ? .gray : warm,
                              time:reduce ? 0 : tick.date.timeIntervalSince(entered), strength:strength)
            }
            .opacity(dimmed ? 0.13 : (call.muted ? 0.20 : 0.83))
            Capsule().fill(LinearGradient(stops:[
                .init(color:.white.opacity(0.14),location:0),
                .init(color:.clear,location:0.25),
                .init(color:.clear,location:0.77),
                .init(color:.white.opacity(0.08),location:1)
            ],startPoint:.top,endPoint:.bottom))
            Capsule().strokeBorder(LinearGradient(colors:[.white.opacity(0.48),.white.opacity(0.12),
                accent.opacity(0.28),.white.opacity(0.45)],startPoint:.topLeading,endPoint:.bottomTrailing),
                lineWidth:contrast == .increased ? 1.2 : 0.65)
        }
        .clipShape(Capsule()).allowsHitTesting(false)
        .onChange(of:call.level,initial:true) { _, value in
            withAnimation(still ? nil : .easeOut(duration:value > response ? 0.09 : 0.35)) {
                response = min(1,max(0,value))
            }
        }
    }
}

private struct FlowCallLight: View, Animatable {
    let accent: Color
    let highlight: Color
    let time: Double
    var strength: Double
    nonisolated var animatableData: Double {
        get { strength }
        set { strength = newValue }
    }

    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            let t = time * 1.5
            let center = w * (0.50 + 0.11 * sin(t*0.67))
            let energy = sqrt(max(0,strength))
            ctx.blendMode = .screen
            func bloom(_ x:Double,_ y:Double,_ radius:Double,_ scale:Double,_ color:Color) {
                var layer = ctx
                layer.translateBy(x:x,y:y)
                layer.scaleBy(x:1,y:scale)
                let rect = CGRect(x:-radius,y:-radius,width:2*radius,height:2*radius)
                layer.fill(Path(ellipseIn:rect),with:.radialGradient(Gradient(colors:[color,.clear]),
                           center:.zero,startRadius:0,endRadius:radius))
            }
            bloom(center-16,h*0.84,42+11*energy,0.44,accent.opacity(0.65))
            bloom(center+14,h*0.26,30+17*energy,0.55,highlight.opacity(0.36))
            bloom(center,h*0.55,26+16*energy,0.28,highlight.opacity(0.56))
            let sheen = GraphicsContext.Shading.linearGradient(Gradient(colors:[
                .clear,accent.opacity(0.87),.white,highlight.opacity(0.8),.clear
            ]),startPoint:CGPoint(x:center-43,y:0),endPoint:CGPoint(x:center+43,y:0))
            var curve = Path()
            for step in 0...64 {
                let x = w*Double(step)/64
                let u = (x-center)/w
                let envelope = exp(-12*u*u)
                let wave = sin(11*u+t)*0.63 + sin(19*u-t*1.52)*0.37
                let y = h*0.51 + envelope*(1.6+7.0*energy)*wave
                let point = CGPoint(x:x,y:y)
                if step == 0 { curve.move(to:point) } else { curve.addLine(to:point) }
            }
            var halo = ctx
            halo.addFilter(.blur(radius:2.7))
            halo.opacity = 0.8
            halo.stroke(curve,with:sheen,lineWidth:3.2+3.4*energy)
            ctx.stroke(curve,with:sheen,lineWidth:0.78+0.6*energy)
        }
    }
}

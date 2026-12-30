// The floating dictation pill's window.
//
// OverlayPanel owns placement (active screen, Dock edge, side docks), the click-through policy
// and moving the pill. What the pill draws lives in Views/Pill/:
//   PillSkin.swift          every colour, size, font, waveform and motion value (skins)
//   PillStateMachine.swift  PillPhase, how flags resolve to a phase, every transition
//   PillRootView.swift      OverlayPillView: body, attached lines and cards
//   PillSurfaces.swift      capture surface, status pills, one-line notices, tooltip
//   PillIdleBar.swift       the resting sliver, the ready pill and its buttons
//   PillNotices.swift       cards and notice wording
//   PillPrimitives.swift    waveform, spinner, glyphs, hit-area and attachment helpers

import SwiftUI
import AppKit
import CoreVideo
import ApplicationServices
import os

// MARK: - Pure pill logic (unit-tested in PillOverlayLogicTests)

/// Timing constants for the pill. The toast durations must match the
/// dismiss timers in VoiceApp.swift (`showCancelledToast`, `showUndoPasteToast`)
/// or the draining bar disagrees with the toast's real lifetime.
enum PillTiming {
    /// Delay before collapsing to idle so a short processing flash stays visible.
    static let idleSettleDelay: TimeInterval = 0   // Wispr rests the moment status goes idle
    static let cancelToastSeconds: TimeInterval = 3.0
    static let undoPasteToastSeconds: TimeInterval = 3.5
    static let engineToastSeconds: TimeInterval = 2.0
    /// Animated frame moves (reposition, screen change). Zero with Reduce Motion.
    static func frameMoveDuration(heightChanged: Bool, reduceMotion: Bool) -> TimeInterval {
        reduceMotion ? 0 : (heightChanged ? 0.18 : 0.008)
    }
}
/// Where the pill's panel sits on a screen. The panel is pinned at the dock's place (an edge or a
/// corner) and stays inside the usable screen area, so nothing it shows reaches another display.
enum PillLayout {
    /// One size for every state: room for the widest card, its shadow, and buds beside the pill.
    static let panelSize = CGSize(width: 460, height: 300)
    /// Space between the panel and the screen edge (or the Dock) on the pinned side.
    static let edgeGap: CGFloat = 2
    /// Widest one-line notice next to a side dock.
    static let sideAttachMaxWidth: CGFloat = 300
    /// Widest card on a side dock.
    static let sideCardMaxWidth: CGFloat = 400

    static func clampedFraction(_ raw: CGFloat?) -> CGFloat {
        guard let raw, raw.isFinite else { return 0.5 }
        return min(1, max(0, raw))
    }

    /// Bottom-left origin of the panel. `bottomY` is where the usable area starts above the Dock;
    /// `sideFraction` places left and right docks along their edge.
    static func panelOrigin(dock: PillDockEdge, sideFraction: CGFloat?, visible: CGRect, bottomY: CGFloat,
                            size: CGSize = panelSize) -> CGPoint {
        let pin = dock.pin
        var x: CGFloat
        switch pin.x {
        case 0: x = visible.minX + edgeGap
        case 1: x = visible.maxX - size.width - edgeGap
        default: x = visible.midX - size.width / 2
        }
        var y: CGFloat
        switch pin.y {
        case 1: y = max(visible.minY, bottomY) + edgeGap
        // Top docks hang from the menu bar (or notch) edge itself: the panel's top is that edge, so the pill
        // never draws over the menu bar and what slides past the edge goes out of sight behind it.
        case 0: y = visible.maxY - size.height
        default: y = visible.minY + clampedFraction(sideFraction) * visible.height - size.height / 2
        }
        x = min(max(visible.minX, visible.maxX - size.width), max(visible.minX, x))
        y = min(max(visible.minY, visible.maxY - size.height), max(visible.minY, y))
        return CGPoint(x: x, y: y)
    }
}

extension PillLayout {
    /// The usable area for the pill on a screen: the visible frame, kept below the camera notch when the
    /// menu bar hides (then the visible frame reaches the top of a notched screen).
    static func usableFrame(visible: CGRect, frame: CGRect, notchInset: CGFloat) -> CGRect {
        guard notchInset > 0 else { return visible }
        let top = min(visible.maxY, frame.maxY - notchInset)
        return CGRect(x: visible.minX, y: visible.minY, width: visible.width, height: max(0, top - visible.minY))
    }

    /// An origin on whole device pixels of a screen with `scale` (2 on Retina, 1 on most external displays),
    /// so the pill's hairlines stay crisp after moving between screens of different scaling.
    static func pixelAligned(_ point: CGPoint, scale: CGFloat) -> CGPoint {
        let s = max(1, scale)
        return CGPoint(x: (point.x * s).rounded() / s, y: (point.y * s).rounded() / s)
    }
}

/// One way to go somewhere else, for another screen and another place, at rest and while it works: the window
/// fades out while the pill goes a few points past its own edge, and at the new place it comes back in from that
/// place's edge (`OverlayPillView` moves on these notices). It never slides across the screen.
enum PillScreenSwitch {
    static let notification = Notification.Name("flow.pillScreenSwitch")
    static let phaseKey = "phase"
    // Most of the transition belongs to the destination. Keep the dock edge pinned.
    static let outSeconds = 0.045
    static let inSeconds = 0.095

    /// Toward the edge the pill is docked on: that is where it goes and where it comes from.
    static func travel(_ dock: PillDockEdge) -> CGSize {
        if dock.isSide { return CGSize(width: dock.pin.x == 0 ? -5 : 5, height: 0) }
        return CGSize(width: 0, height: dock.pin.y == 0 ? -5 : 5)
    }
}

/// Which screen the pill lives on. It follows the pointer: a new screen wins once the pointer has stayed
/// on it for `dwell` (70 ms), so a quick pass across a screen edge does not move the pill. Going back to
/// the screen it just left, within `cooldown` of a switch, needs `returnDwell`, so a pointer resting on a
/// boundary cannot make it ping-pong. Pure: screens are display ids, time is seconds.
struct PillScreenFollower: Equatable {
    static let dwell: TimeInterval = 0.07
    static let returnDwell: TimeInterval = 0.12
    static let cooldown: TimeInterval = 0.8

    private(set) var current: Int?
    private(set) var previous: Int?
    private(set) var switchedAt: TimeInterval = -.infinity
    private(set) var candidate: Int?
    private(set) var candidateSince: TimeInterval = 0

    /// The index of the screen frame holding `point` (AppKit's rule: left and bottom edges inclusive of
    /// the pixel row inside, right and top edges as `NSMouseInRect` treats them).
    static func screenIndex(for point: CGPoint, frames: [CGRect]) -> Int? {
        if let hit = frames.firstIndex(where: { point.x >= $0.minX && point.x < $0.maxX && point.y > $0.minY && point.y <= $0.maxY }) {
            return hit
        }
        // Exactly on an outer edge (or in a gap between screens): the nearest screen.
        return frames.indices.min { a, b in distance(point, frames[a]) < distance(point, frames[b]) }
    }

    private static func distance(_ p: CGPoint, _ r: CGRect) -> CGFloat {
        let dx = max(r.minX - p.x, 0, p.x - r.maxX)
        let dy = max(r.minY - p.y, 0, p.y - r.maxY)
        return hypot(dx, dy)
    }

    /// How long the pointer must stay on `screen` before the pill follows it.
    func requiredDwell(for screen: Int, at now: TimeInterval) -> TimeInterval {
        screen == previous && now - switchedAt < Self.cooldown ? Self.returnDwell : Self.dwell
    }

    /// Clear a pending crossing as soon as the pointer returns. The first movement
    /// on the next visit must earn a fresh dwell, even if the pointer then stops.
    mutating func returnedToCurrentScreen() {
        candidate = nil
    }

    /// Feed where the pointer is. Returns the screen to switch to now, or nil to stay.
    mutating func observe(pointerScreen: Int?, at now: TimeInterval) -> Int? {
        guard let screen = pointerScreen else { candidate = nil; return nil }
        guard let current else { force(screen, at: now); return screen }
        if screen == current { candidate = nil; return nil }
        if candidate != screen { candidate = screen; candidateSince = now }
        guard now - candidateSince >= requiredDwell(for: screen, at: now) else { return nil }
        previous = current
        self.current = screen
        switchedAt = now
        candidate = nil
        return screen
    }

    /// Seconds until a waiting candidate can be decided, or nil when nothing waits.
    func pendingDelay(at now: TimeInterval) -> TimeInterval? {
        guard let candidate else { return nil }
        return max(0, requiredDwell(for: candidate, at: now) - (now - candidateSince))
    }

    /// Put the pill on `screen` at once (first placement, a drop after a drag, a screen going away).
    mutating func force(_ screen: Int, at now: TimeInterval) {
        if current != screen { previous = current; switchedAt = now }
        current = screen
        candidate = nil
    }
}

/// Click-through: the panel takes clicks only on what the pill draws (`OverlayPillView` reports
/// it). Everything else falls through to the app underneath.
enum PillHitBand {
    /// The strip of menu bar on either side of a notch: the pill hangs lower, but its window and halo reach up there.
    static func belongsToMenuBar(_ mouse: CGPoint, notch: CGRect?, menuBarBottom: CGFloat?) -> Bool {
        guard let notch, let menuBarBottom else { return false }
        return mouse.y >= menuBarBottom && (mouse.x < notch.minX || mouse.x > notch.maxX)
    }

    /// The open idle pill (its clickable resting target), shared with the skins.
    static let idlePillSize = CGSize(width: PillSkin.standard.metrics.readyLength, height: PillSkin.standard.metrics.thickness)
    static let pickerButtonSize: CGFloat = PillSkin.standard.metrics.pickerSize
    static let pickerGap: CGFloat = PillSkin.standard.metrics.pickerGap
    /// Room around the resting sliver that still opens it, and around the open pill that keeps it open.
    static let restingHalo: CGFloat = 12
    static let openHalo: CGFloat = 12

    /// A clickable area (top-left coordinates) as a bottom-based band with a margin, or nil when
    /// nothing was measured.
    static func measured(_ area: CGRect, boundsHeight: CGFloat, margin: CGFloat = 4) -> CGRect? {
        guard !area.isNull, !area.isEmpty, area.width.isFinite, area.height.isFinite else { return nil }
        let grown = area.insetBy(dx: -margin, dy: -margin)
        return CGRect(x: grown.minX, y: boundsHeight - grown.maxY, width: grown.width, height: grown.height)
    }

    static func bottomPoint(_ point: CGPoint, height: CGFloat, flipped: Bool) -> CGPoint {
        flipped ? CGPoint(x: point.x, y: height - point.y) : point
    }
}

class OverlayPanel: NSPanel {
    private let recordingState: RecordingState
    private let observesSystemChanges: Bool
    /// What is behind the panel, for glass skins.
    let backdrop = PillBackdrop()
    /// Tucked at rest, and hanging under a camera notch: read by the pill view.
    let placement = PillPlacement()

    var onTap: (() -> Void)?
    /// Polish closure carries the cleanup level: "light" / "medium" / "heavy".
    var onPolish: ((String) -> Void)?
    var onCancel: (() -> Void)?
    var onConfirm: (() -> Void)?
    var onUndoCancel: (() -> Void)?
    var onUndoPaste: (() -> Void)?
    var canUndoDictation: (() -> Bool)?
    var onUndoDictation: (() -> Void)?
    /// Called when the companion meeting dot is tapped during dictation,
    /// or when any meeting-stop affordance in the pill fires.
    var onStopMeeting: (() -> Void)?

    // Mouse-motion callbacks only update the input band. They never perform
    // active-screen selection, AX reads, or keyboard monitoring.

    /// User pref: hide pill from screen capture / screen recording.
    @objc dynamic private var hidePillFromScreenCapture: Bool {
        UserDefaults.standard.bool(forKey: "hidePillFromScreenCapture")
    }

    /// Debug toggle — painted red border + verbose logging.
    private var debugEnabled: Bool {
        UserDefaults.standard.bool(forKey: "voicePillDebug")
    }

    /// User-selected horizontal anchor: "bottomLeft" | "bottomCenter" | "bottomRight".
    /// Read live from UserDefaults so changes via the settings picker take effect
    /// immediately (we observe didChangeNotification and reposition).
    private var pillAnchor: String {
        UserDefaults.standard.string(forKey: "voice.pillPosition") ?? "bottomCenter"
    }

    /// True while the pill is being moved (`runPillMove`): the window keeps receiving events.
    fileprivate var pillDragActive = false

    // MARK: - Active-screen tracking

    /// Recent app-activation screen (set when another app activates). Mouse + key-window
    /// signals are polled live in resolveActiveScreen().
    private var lastAppActivationScreen: NSScreen?
    private var lastAppActivationAt: TimeInterval = 0

    /// Which screen the pill is on: follows the pointer with a short dwell and a guard against ping-pong.
    private var screenFollower = PillScreenFollower()
    /// The frame of the screen the pill is on, so a pointer move costs one rect test until it leaves.
    private var followedScreenFrame: CGRect = .null
    private var screenCheckScheduled = false
    /// Bumped by every screen switch, so an older switch's fade-in never lands after a newer one.
    private var screenSwitchGeneration = 0
    /// The frame a running switch is heading for: the same move asked again does not restart it.
    private var switchingTo: NSRect?

    /// True while the idle pill shows its hover bar. Posted by IdlePill so the
    /// hit-test band can grow to cover the bar and shrink back to just the bar.
    var idleExpanded = false

    // MARK: - DisplayLink

    private var displayLink: CVDisplayLink?
    private var currentTargetFrame: NSRect = .zero
    private var lastDockHiddenLogged: Bool? = nil

    // Display-link frame counter: dispatches to the main thread every `linkDivisor` refreshes.
    private var displayLinkFrameCounter: Int = 0
    /// Set on the main thread each tick: true while the pill rests with nothing happening.
    private var displayLinkIdle = false
    /// Frames per callback dispatch: 1 (every refresh) while the pill is active, 15 (about 4 Hz at 60 Hz)
    /// only once it has rested. Written on the main thread, read on the display-link thread, hence the lock.
    private let linkDivisor = OSAllocatedUnfairLock(initialState: 15)
    /// The link stays at full refresh until this time. Every change the eye should see at once pushes it out.
    private var fullRateUntil: TimeInterval = 0
    private let fullRateLinger: TimeInterval = 1.0
    /// Main-thread display-link ticks so far (a measurement seam for the tests).
    private(set) var tickCount = 0
    /// How far beyond the clickable pill the pointer still counts as near (full-rate link, instant reaction).
    private let pointerNearHalo: CGFloat = 80

    /// Set true by phase-change notifications so the display link does a full
    /// target-frame check on the next tick even while idle. Cleared after the check.
    private var needsReposition: Bool = false

    // Cached dock top edge — re-read at most every 3s (AX call is expensive at vsync rate).
    private var cachedDockTopEdge: CGFloat? = nil
    private weak var cachedDockScreen: NSScreen?
    private var dockEdgeCachedAt: TimeInterval = 0
    private let dockEdgeCacheTTL: TimeInterval = 3.0

    // Cached screen list — refreshed only on NSApplication.didChangeScreenParametersNotification.
    // NSScreen.screens is a property that allocates a new array every call; calling it multiple
    // times per display-link tick at 30 Hz produces measurable churn. One cached copy covers
    // resolveActiveScreen(), computeTargetFrame(), and the intersects-any-screen guard.
    private var cachedScreens: [NSScreen] = NSScreen.screens

    /// Periodic re-assert of front-most order while recording. Other apps
    /// occasionally push panels back even at high window levels — a cheap
    /// 5s tick keeps the pill on top without burning cycles when idle.
    private var topmostReassertTimer: Timer?

    /// Periodic poll (every 3 s) that detects meeting apps even when the user
    /// navigates to Meet/Zoom/Teams inside an already-frontmost browser window.
    /// App-activation notifications only fire on an app switch, so we need this
    /// to catch in-browser navigation (Chrome → new tab → meet.google.com).
    private var meetingPollTimer: Timer?
    private var observesCapturePreference = false

    /// Inspection panels use the real pointer policy without polling other apps or moving onscreen.
    init(recordingState: RecordingState, observesSystemChanges: Bool = true) {
        self.recordingState = recordingState
        self.observesSystemChanges = observesSystemChanges

        let contentRect = NSRect(x: 0, y: 0, width: 180, height: 56)

        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        configure(positionOnScreen: observesSystemChanges)
        setupContent()
        observePillNotifications()
        if observesSystemChanges {
            observeScreenChanges()
            seedActiveScreenSignals()
        }
    }

    private func configure(positionOnScreen: Bool) {
        // CGShieldingWindowLevel sits above .screenSaver and is the highest
        // documented window level — used by the lock screen / shielding UIs.
        // Empirically beats other floating panels in Slack / Notion / VS Code
        // that occasionally render at .screenSaver themselves.
        level = NSWindow.Level(Int(CGShieldingWindowLevel()))
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
        // The pointer policy enables only the band containing real controls.
        ignoresMouseEvents = true

        collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenNone,
            .stationary,
            .ignoresCycle
        ]
        animationBehavior = .utilityWindow

        applyScreenCapturePolicy()
        if positionOnScreen { repositionImmediate(animated: false) }
    }

    // MARK: - Topmost re-assert

    /// Start the 5s tick that re-issues orderFrontRegardless. Only ticks while
    /// the pill is in `recording` or `locked` — idle/transcribing/cancelled
    /// don't need the reassert. The tick self-cancels when state leaves
    /// recording/locked, so callers can fire-and-forget on phase change.
    func beginTopmostReassert() {
        guard topmostReassertTimer == nil else { return }
        topmostReassertTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            if self.recordingState.isRecording || self.recordingState.isLocked {
                self.showActivePill()
            } else {
                timer.invalidate()
                self.topmostReassertTimer = nil
            }
        }
    }

    func endTopmostReassert() {
        topmostReassertTimer?.invalidate()
        topmostReassertTimer = nil
    }

    // MARK: - Meeting detection poll

    /// Start the 5 s poll. Fires immediately so the first detection doesn't
    /// wait a full interval. Called once from `observeScreenChanges()`.
    ///
    /// 5 s vs the previous 3 s: the AX window-title check (used to detect Google Meet / Zoom inside a browser tab)
    /// dispatches to a background queue so it never blocks the main thread, but the GCD scheduling and background
    /// work still consume CPU + power ~20 times per minute. At 5 s that drops to 12 times per minute.
    private func startMeetingPollTimer() {
        guard meetingPollTimer == nil else { return }
        meetingPollTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            self.pollMeetingDetection()
        }
        // First check right now, don't wait 5 s.
        pollMeetingDetection()
    }

    /// Keep the pill's meeting tint in sync with the current app.
    private func pollMeetingDetection() {
        guard BackgroundActivityGate.meetingDetectionEnabled,
              let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
        let pid = app.processIdentifier
        let bundleID = app.bundleIdentifier
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self, BackgroundActivityGate.meetingDetectionEnabled else { return }
            let (isMeeting, _) = self.detectMeetingForBundle(bundleID, pid: pid)
            DispatchQueue.main.async { [weak self] in
                guard let self, BackgroundActivityGate.meetingDetectionEnabled,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                self.recordingState.applyMeetingPoll(isMeeting: isMeeting)
            }
        }
    }

    /// Background-safe meeting detection. Does the bundle-ID match (fast) and,
    /// if `pid` belongs to a known browser, the AX window-title check (slow).
    /// Returns (isMeeting, sourceBundleID).
    nonisolated private func detectMeetingForBundle(_ bundleID: String?, pid: pid_t) -> (Bool, String?) {
        let meetBundleIDs: Set<String> = [
            "com.google.meet",
            "us.zoom.xos",
            "com.microsoft.teams2",
            "com.microsoft.teams",
            "com.apple.FaceTime",
            "com.cisco.webex.meetings",
        ]
        if let bundleID, meetBundleIDs.contains(bundleID) {
            return (true, bundleID)
        }
        let browserBundles: Set<String> = [
            "com.google.Chrome",
            "com.apple.Safari",
            "company.thebrowser.Browser",
            "org.mozilla.firefox",
            "com.microsoft.edgemac",
            "com.brave.Browser",
        ]
        guard let bundleID, browserBundles.contains(bundleID), AXIsProcessTrusted() else {
            return (false, nil)
        }
        let axApp = AXUIElementCreateApplication(pid)
        var windowValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &windowValue) == .success,
              let window = windowValue else { return (false, nil) }
        var titleValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &titleValue) == .success,
              let title = titleValue as? String else { return (false, nil) }
        let meetKeywords = ["Google Meet", "meet.google.com", "Zoom Meeting", "Microsoft Teams"]
        return (meetKeywords.contains(where: { title.contains($0) }) ? (true, bundleID) : (false, nil))
    }

    private func applyScreenCapturePolicy() {
        sharingType = hidePillFromScreenCapture ? .none : .readWrite
    }

    /// A phase or notice changed: recompute which part of the window takes clicks right away
    /// (not at the next pointer tick, which let a click land on transparent canvas in between).
    private func applyClickThroughPolicy(phase: PillPhase) {
        needsReposition = true
        wakeDisplayLink()
        if phase != .idle { idleExpanded = false; displayLinkIdle = false }
        setFullscreenSuppressed(fullscreenOnPillDisplay)
        showActivePill()
        switch phase {
        case .starting, .recording, .locked: beginTopmostReassert()
        default: endTopmostReassert()
        }
        updatePointerPolicy()
        refreshTuck()
        updateBackdrop()
        // Also pick up a display crossing that happened between pointer callbacks.
        if isVisible, !pillDragActive, !followedScreenFrame.isNull, !followedScreenFrame.contains(NSEvent.mouseLocation) {
            followPointerScreen()
        }
    }

    private var showsCaptureActivity: Bool {
        FlowVoiceCall.shared.active || resolvedPhase.keepsPillVisible || recordingState.isCapturingMeeting
    }

    private func showActivePill() {
        guard showsCaptureActivity, !pillDragActive else { return }
        let needsRecovery = !isVisible || alphaValue < 0.99 || switchingTo != nil
        if needsRecovery {
            // A pending idle fade must finish before it can move or hide the live pill.
            screenSwitchGeneration += 1
            switchingTo = nil
            resetScreenMorph()
            repositionImmediate(animated: false)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                self.animator().alphaValue = 1
            }
            alphaValue = 1
        }
        orderFrontRegardless()
    }

    /// Frames a second of the live glass backdrop while the pill is open or working.
    static let liveBackdropFps = PillBackdropPolicy.activeFps

    /// Glass follows the background while visible, and stops streaming when the pill tucks away.
    /// Flat skins and a hidden pill run nothing. Rules live in `PillBackdropPolicy`.
    private func updateBackdrop() {
        let skin = PillSkin.named(UserDefaults.standard.string(forKey: "pillSkin"))
        let resting = isIdlePhase && !idleExpanded && recordingState.flowNotice == nil
        let glass = skin.readsScreen
        if glass { backdrop.prepareForDisplay(of: self) }
        // Hidden by the readiness gate: keep one frame of the backdrop ready (no stream), so the pill's glass is
        // complete on its first visible frame.
        if gateHidden, glass, isVisible {
            if backdrop.frame == nil || backdrop.frameAge > PillBackdropPolicy.staleAfter { backdrop.snapshot(window: self) }
            else { backdrop.hold() }
            return
        }
        let shown = isVisible && !pillDragActive && !placement.fullscreenSuppressed && (hiddenUntil == nil || hideCardShowing) && !gateHidden
        switch PillBackdropPolicy.mode(isGlass: glass, isShown: shown,
                                       resting: resting, hasFrame: backdrop.frame != nil,
                                       frameAge: backdrop.frameAge, tucked: placement.tucked) {
        case .off: backdrop.stop()
        case .live: backdrop.follow(window: self, fps: PillBackdropPolicy.fps(resting: resting,
                                                                              tintOpacity: skin.glassTintOpacity))
        case .hold: backdrop.hold()
        case .snapshot: backdrop.snapshot(window: self)
        }
    }

    // MARK: - Notifications

    private func observeScreenChanges() {
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(handleScreenParametersChanged),
                       name: NSApplication.didChangeScreenParametersNotification, object: nil)

        let wc = NSWorkspace.shared.notificationCenter
        wc.addObserver(self, selector: #selector(handleSpaceChanged),
                       name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        wc.addObserver(self, selector: #selector(handleAppActivation(_:)),
                       name: NSWorkspace.didActivateApplicationNotification, object: nil)
        wc.addObserver(self, selector: #selector(handleAppHideUnhide),
                       name: NSWorkspace.didHideApplicationNotification, object: nil)
        wc.addObserver(self, selector: #selector(handleAppHideUnhide),
                       name: NSWorkspace.didUnhideApplicationNotification, object: nil)

        // Fullscreen transitions on ANY window.
        nc.addObserver(self, selector: #selector(handleFullscreenChange),
                       name: NSWindow.didEnterFullScreenNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleFullscreenChange),
                       name: NSWindow.didExitFullScreenNotification, object: nil)

        UserDefaults.standard.addObserver(self,
                                          forKeyPath: "hidePillFromScreenCapture",
                                          options: [.new],
                                          context: nil)
        observesCapturePreference = true

        // Start polling for meeting apps (catches in-browser navigation without
        // an app-switch notification, e.g. Chrome → meet.google.com tab).
        startMeetingPollTimer()

        // Reposition when the user changes "voice.pillPosition" in Settings.
        // UserDefaults.didChangeNotification fires for ANY default change — we
        // accept that cost (it's cheap) rather than KVO each individual key.
        nc.addObserver(self,
                       selector: #selector(handlePillAnchorChanged),
                       name: UserDefaults.didChangeNotification,
                       object: nil)

        // The panel docks at eight places (PillDockEdge), chosen by dragging the pill.
    }

    private func observePillNotifications() {
        let nc = NotificationCenter.default
        nc.addObserver(self,
                       selector: #selector(handleIdleHover(_:)),
                       name: Notification.Name("voice.pillIdleHover"),
                       object: nil)
    }

    @objc private func handleIdleHover(_ note: Notification) {
        idleExpanded = (note.userInfo?["expanded"] as? Bool) ?? false
        wakeDisplayLink()
        if let lastPointerLocation { updatePointerPolicy(at: lastPointerLocation) }
        refreshTuck(restart: true)
        updateBackdrop()
    }

    // MARK: Hiding at rest (PillIdleTuck)

    /// The notch above a top-centre pill on the current screen (screen coordinates), for the wake zone.
    private var currentNotch: CGRect?
    /// The place the last target frame belongs to; the pill hears of it when the panel is there (`place(at:)`).
    private var nextPlace: (dock: PillDockEdge, notch: CGRect?)?
    private var tuckTimer: DispatchWorkItem?
    private var lastTuckEnabled = PillIdleTuck.enabled()

    private var tuckEligible: Bool {
        PillIdleTuck.enabled() && PillIdleTuck.eligible(
            idle: isIdlePhase, hovered: idleExpanded || pointerWasInsideIdleHotArea,
            notice: recordingState.flowNotice != nil, meeting: recordingState.isCapturingMeeting,
            error: recordingState.showingErrorPill, hidden: hiddenUntil != nil || hideCardShowing,
            dragging: pillDragActive)
    }

    /// Tucks the resting pill after `PillIdleTuck.delay` at rest; anything else brings it back at once.
    /// `restart` (hover, a wake) starts the wait again.
    private func refreshTuck(restart: Bool = false) {
        guard tuckEligible else {
            tuckTimer?.cancel(); tuckTimer = nil
            setTucked(false)
            return
        }
        if restart { setTucked(false); tuckTimer?.cancel(); tuckTimer = nil }
        guard !placement.tucked, tuckTimer == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.tuckTimer = nil
            if self.tuckEligible { self.setTucked(true) }
        }
        tuckTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + PillIdleTuck.delay(), execute: work)
    }

    private func setTucked(_ tucked: Bool) {
        guard placement.tucked != tucked else { return }
        placement.tucked = tucked
        PillDebugLog.write("tuck \(tucked)")
        updateBackdrop()
    }

    /// Where the pointer wakes the tucked pill (screen coordinates), or nil while it is not tucked.
    private var tuckWakeZone: CGRect? {
        guard placement.tucked, isVisible, let screen = cachedScreens.first(where: { $0.frame.intersects(frame) }) else { return nil }
        return PillIdleTuck.wakeZone(dock: PillDockEdge.from(anchor: pillAnchor), panel: frame, screen: screen.frame,
                                     notch: currentNotch)
    }

    @objc private func handlePillAnchorChanged() {
        // Cheap early-out: only reposition if we're not in the middle of a drag.
        guard !pillDragActive else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.repositionImmediate(animated: true)
            let enabled = PillIdleTuck.enabled()
            if enabled != self.lastTuckEnabled { self.lastTuckEnabled = enabled; self.refreshTuck(restart: true) }
            self.updateBackdrop()
        }
    }

    // MARK: Bar menu (right-click)

    /// While set, the bar is hidden and lets every click through. Dictating brings it back.
    private var hiddenUntil: Date?

    /// Asked whether dictation would work right now (speech model loaded or loadable, microphone and
    /// accessibility allowed, Wispr Flow not holding the key). Until it says yes the resting pill stays
    /// invisible; a key press still shows the quiet not-ready notice. Nil means always ready (previews, inspection).
    var dictationReady: (() -> Bool)?
    /// True while the gate above is hiding the resting pill.
    private var gateHidden = false

    private func computeGateHidden() -> Bool {
        guard let dictationReady else { return false }
        if showsCaptureActivity || recordingState.flowNotice != nil || hideCardShowing || pillDragActive { return false }
        return !dictationReady()
    }

    /// The model or a permission changed: hide or show the resting pill at once.
    func refreshReadiness() {
        updatePointerPolicy()
        updateBackdrop()
    }

    /// Wispr's bar menu, in its order: Hide for 1 hour, Settings, Microphone, Transcript history,
    /// Paste last transcript. (Its reminder entries have no Flow equivalent.)
    func makeBarMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ action: Selector, to target: NSMenu = menu) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            target.addItem(item)
        }
        add("Hide for 1 hour", #selector(menuHide))
        add("Voice settings", #selector(menuSettings))
        let micItem = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
        let mics = NSMenu()
        let chosen = UserDefaults.standard.string(forKey: MicrophonePreference.key) ?? ""
        let auto = NSMenuItem(title: "Automatic", action: #selector(menuChooseMic(_:)), keyEquivalent: "")
        auto.target = self; auto.representedObject = ""; auto.state = chosen.isEmpty ? .on : .off
        mics.addItem(auto)
        for input in MicrophonePreference.inputs() {
            let item = NSMenuItem(title: input.name, action: #selector(menuChooseMic(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = input.uid; item.state = input.uid == chosen ? .on : .off
            mics.addItem(item)
        }
        micItem.submenu = mics
        menu.addItem(micItem)
        add("Dictation history", #selector(menuHistory))
        add("Paste last dictation", #selector(menuPasteLast))
        if canUndoDictation?() == true { add("Undo last dictation", #selector(menuUndoDictation)) }
        let drawings = DrawCapture.shared.lastDrawingCount
        if drawings > 0 { add(drawings == 1 ? "Copy last drawing" : "Copy last \(drawings) drawings", #selector(menuCopyDrawing)) }
        return menu
    }

    @objc private func menuChooseMic(_ sender: NSMenuItem) {
        let uid = sender.representedObject as? String ?? ""
        if uid.isEmpty { UserDefaults.standard.removeObject(forKey: MicrophonePreference.key) }
        else { UserDefaults.standard.set(uid, forKey: MicrophonePreference.key) }
    }

    @objc private func menuPasteLast() {
        NotificationCenter.default.post(name: .voicePasteLastTranscriptPressed, object: nil)
    }
    @objc private func menuUndoDictation() { onUndoDictation?() }
    @objc private func menuCopyDrawing() { DrawCapture.shared.copyLast() }
    @objc private func menuHistory() {
        NotificationCenter.default.post(name: Notification.Name("flow.openHistory"), object: nil)
    }
    @objc private func menuSettings() {
        NotificationCenter.default.post(name: Notification.Name("flow.openSettings"), object: nil)
    }
    private var hideCardShowing = false
    private var undoHideObserver: NSObjectProtocol?
    @objc private func menuHide() {
        hiddenUntil = Date().addingTimeInterval(3600)
        idleExpanded = false
        hideCardShowing = true
        refreshTuck()
        undoHideObserver.map(NotificationCenter.default.removeObserver)
        undoHideObserver = NotificationCenter.default.addObserver(forName: Notification.Name("flow.undoBarHide"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.undoHide() }
        }
        NotificationCenter.default.post(name: Notification.Name("flow.pillPointerExited"), object: nil)
        NotificationCenter.default.post(name: Notification.Name("flow.barHiddenCard"), object: nil, userInfo: ["show": true])
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.hideCardShowing else { return }
            self.hideCardShowing = false
            NotificationCenter.default.post(name: Notification.Name("flow.barHiddenCard"), object: nil, userInfo: ["show": false])
            guard self.hiddenUntil != nil else { return }
            if self.showsCaptureActivity {
                self.hiddenUntil = nil
                self.showActivePill()
                return
            }
            NSAnimationContext.runAnimationGroup { ctx in ctx.duration = 0.1; self.animator().alphaValue = 0 }
        }
    }
    func undoHide() {
        hideCardShowing = false
        hiddenUntil = nil
        alphaValue = 1
        refreshTuck(restart: true)
        NotificationCenter.default.post(name: Notification.Name("flow.barHiddenCard"), object: nil, userInfo: ["show": false])
    }

    /// The pill can be moved whenever it is showing something to grab. Notices are not movable.
    /// Wispr lets notices be dragged too (their buttons still click: a move needs 5 pt of travel).
    var canStartPillMove: Bool { true }

    /// Hide the pill, run the drop-zone overlay, then dock on the chosen edge.
    func runPillMove() {
        pillDragActive = true
        idleExpanded = false
        refreshTuck()
        NotificationCenter.default.post(name: Notification.Name("flow.pillPointerExited"), object: nil)
        let previousAlpha = alphaValue
        NotificationCenter.default.post(name: PillScreenSwitch.notification, object: nil, userInfo: [PillScreenSwitch.phaseKey: "out"])
        alphaValue = 0
        dragDock = nil
        let snapSampler = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sampleDragDock() }
        }
        RunLoop.main.add(snapSampler, forMode: .eventTracking)
        let dropped = PillDragSession.run(from: self)
        snapSampler.invalidate()
        dragDock = nil
        PillDebugLog.write("move dropped=\(dropped?.rawValue ?? "cancelled")")
        let finish = { [weak self] in
            guard let self else { return }
            if let dropped {
                UserDefaults.standard.set(dropped.anchor, forKey: "voice.pillPosition")
                UserDefaults.standard.set(0.5, forKey: "voice.pillSideFraction")
                if let screen = self.cachedScreens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) {
                    self.screenFollower.force(Self.displayID(screen), at: CACurrentMediaTime())
                    self.followedScreenFrame = screen.frame
                }
            }
            self.pillDragActive = false
            self.repositionImmediate(animated: false)
            // It comes up out of its new edge as the ghost lands.
            if previousAlpha > 0.99 { self.arrive() } else { self.resetScreenMorph(); self.alphaValue = previousAlpha }
            self.refreshTuck(restart: true)
        }
        // The pill reappears on its new edge as the ghost lands.
        DispatchQueue.main.asyncAfter(deadline: .now() + (dropped == nil ? 0 : 0.3), execute: finish)
    }

    override func observeValue(forKeyPath keyPath: String?,
                               of object: Any?,
                               change: [NSKeyValueChangeKey: Any]?,
                               context: UnsafeMutableRawPointer?) {
        if keyPath == "hidePillFromScreenCapture" {
            applyScreenCapturePolicy()
        }
    }

    @objc private func handleScreenParametersChanged() {
        DispatchQueue.main.async { [weak self] in
            self?.cachedScreens = NSScreen.screens  // refresh screen list cache
            self?.backdrop.resetDisplays()
            self?.cachedDockTopEdge = nil           // force re-read after screen change
            self?.restartDisplayLink()
            self?.repositionImmediate(animated: true)
        }
    }

    @objc private func handleSpaceChanged() {
        refreshFullscreenVisibility(force: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.refreshFullscreenVisibility(force: true)
        }
        // Settle delay — space transitions animate ~0.5s.
        DispatchQueue.main.async { [weak self] in
            self?.orderFrontRegardless()
            self?.repositionImmediate(animated: false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.orderFrontRegardless()
            self?.repositionImmediate(animated: true)
        }
    }

    @objc private func handleFullscreenChange() {
        refreshFullscreenVisibility(force: true)
        DispatchQueue.main.async { [weak self] in
            self?.repositionImmediate(animated: false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.repositionImmediate(animated: true)
        }
    }

    @objc private func handleAppActivation(_ note: Notification) {
        refreshFullscreenVisibility(force: true)
        // Record which screen the activated app sits on.
        let now = CACurrentMediaTime()
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
            if let screen = screenForFrontmostWindow(of: app) {
                lastAppActivationScreen = screen
                lastAppActivationAt = now
            }
        }
        pollMeetingDetection()
        DispatchQueue.main.async { [weak self] in
            self?.repositionImmediate(animated: true)
        }
    }

    @objc private func handleAppHideUnhide() {
        DispatchQueue.main.async { [weak self] in
            self?.repositionImmediate(animated: true)
        }
    }

    // MARK: - Full-screen visibility

    private var fullscreenCheckInFlight = false
    private var fullscreenCheckedAt: CFTimeInterval = 0
    private var fullscreenObservedPID: pid_t?
    private var fullscreenOnPillDisplay = false

    /// AX belongs to the other app and may be slow, so never query it on the UI thread.
    /// A periodic check catches window changes inside one app as well as Space changes.
    private func refreshFullscreenVisibility(force: Bool = false) {
        guard observesSystemChanges else { return }
        let now = CACurrentMediaTime()
        guard !fullscreenCheckInFlight, force || now - fullscreenCheckedAt >= 1 else { return }
        fullscreenCheckedAt = now
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication else {
            fullscreenObservedPID = nil
            setFullscreenSuppressed(false)
            return
        }
        let pid = app.processIdentifier
        if fullscreenObservedPID != pid {
            fullscreenObservedPID = pid
            setFullscreenSuppressed(false)
        }
        fullscreenCheckInFlight = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let fullScreen = Self.frontWindowIsFullscreen(pid: pid)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.fullscreenCheckInFlight = false
                guard let front = NSWorkspace.shared.frontmostApplication,
                      front.processIdentifier == pid else {
                    self.refreshFullscreenVisibility(force: true)
                    return
                }
                // A busy app can time out briefly. Keep the last result for that app
                // rather than flashing the pill over its full-screen window.
                guard let fullScreen else { return }
                let appScreen = fullScreen ? self.screenForFrontmostWindow(of: front) : nil
                let panelPoint = NSPoint(x: self.frame.midX, y: self.frame.midY)
                let panelScreen = self.cachedScreens.first { NSMouseInRect(panelPoint, $0.frame, false) }
                self.setFullscreenSuppressed(PillFullscreenPolicy.hide(fullScreen: fullScreen,
                    appScreen: appScreen.map(Self.displayID), panelScreen: panelScreen.map(Self.displayID)))
            }
        }
    }

    nonisolated private static func frontWindowIsFullscreen(pid: pid_t) -> Bool? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var value: CFTypeRef?
        let focused = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value)
        if focused == .cannotComplete { return nil }
        guard focused == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
        let window = value as! AXUIElement
        AXUIElementSetMessagingTimeout(window, 0.2)
        var fullscreen: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &fullscreen)
        if result == .cannotComplete { return nil }
        guard result == .success else { return false }
        return (fullscreen as? Bool) == true
    }

    private func setFullscreenSuppressed(_ sharesFullscreen: Bool) {
        fullscreenOnPillDisplay = sharesFullscreen
        let hidden = PillFullscreenPolicy.suppresses(sharesFullscreen: sharesFullscreen, showingActivity: showsCaptureActivity)
        guard placement.fullscreenSuppressed != hidden else { return }
        placement.fullscreenSuppressed = hidden
        if hidden {
            ignoresMouseEvents = true
            pointerWasInsideBand = false
            pointerWasInsideIdleHotArea = false
            NotificationCenter.default.post(name: Notification.Name("flow.pillPointerExited"), object: nil)
        } else {
            refreshTuck(restart: true)
            updatePointerPolicy()
        }
        updateBackdrop()
    }

    // MARK: - Signal seeding

    /// Polls NSEvent.mouseLocation on demand — cheap, no global monitor needed.
    /// Uses `cachedScreens` to avoid allocating a new array per call.
    private func currentMouseScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return cachedScreens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
    }

    private func seedActiveScreenSignals() {
        // App activation seed — keeps the first computeTargetFrame from picking
        // a stale screen on launch. Mouse + key-window are polled live each tick.
        if let s = NSScreen.main {
            lastAppActivationScreen = s
            lastAppActivationAt = CACurrentMediaTime()
        }
    }

    /// Frontmost window of a given app via CGWindowList (layer 0, ordered).
    private func screenForFrontmostWindow(of app: NSRunningApplication) -> NSScreen? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let info = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let pid = app.processIdentifier
        for w in info {
            guard let wpid = w[kCGWindowOwnerPID as String] as? Int32, wpid == pid else { continue }
            guard let layer = w[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let bounds = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            let x = bounds["X"] ?? 0
            let y = bounds["Y"] ?? 0
            let width = bounds["Width"] ?? 0
            let height = bounds["Height"] ?? 0
            // CG coords are top-left origin in the global display space.
            // Convert to NS coords (bottom-left) by flipping against the
            // total screen-space height.
            let primary = cachedScreens.first?.frame ?? .zero
            let nsY = primary.maxY - (y + height)
            let center = CGPoint(x: x + width / 2, y: nsY + height / 2)
            if let s = cachedScreens.first(where: { NSMouseInRect(center, $0.frame, false) }) {
                return s
            }
        }
        return nil
    }

    // MARK: - Active screen resolution

    static func displayID(_ screen: NSScreen) -> Int {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue ?? screen.hash
    }

    /// The screen the pill is on. Wispr follows the cursor only, not the app that became active;
    /// `PillScreenFollower` adds the dwell and the ping-pong guard.
    private func resolveActiveScreen() -> NSScreen? {
        let now = CACurrentMediaTime()
        let attached = cachedScreens
        if !pillDragActive {
            let pointer = NSEvent.mouseLocation
            let mouse = followedScreenFrame.contains(pointer) ? screenFollower.current
                : PillScreenFollower.screenIndex(for: pointer, frames: attached.map(\.frame))
                    .map { Self.displayID(attached[$0]) }
            _ = screenFollower.observe(pointerScreen: mouse, at: now)
        }
        if let id = screenFollower.current, let screen = attached.first(where: { Self.displayID($0) == id }) {
            followedScreenFrame = screen.frame
            return screen
        }
        // The followed screen went away (unplugged, lid closed): the pointer's screen, else the main one.
        guard let chosen = currentMouseScreen() ?? NSScreen.main ?? cachedScreens.first ?? NSScreen.screens.first else {
            return nil
        }
        screenFollower.force(Self.displayID(chosen), at: now)
        followedScreenFrame = chosen.frame
        return chosen
    }

    /// A pointer move left the pill's screen: decide now, or check again once the dwell has passed.
    private func followPointerScreen(at pointer: NSPoint = NSEvent.mouseLocation) {
        guard !pillDragActive else { return }
        let now = CACurrentMediaTime()
        let attached = cachedScreens
        let mouse = PillScreenFollower.screenIndex(for: pointer, frames: attached.map(\.frame))
            .map { Self.displayID(attached[$0]) }
        let before = screenFollower.current
        if let to = screenFollower.observe(pointerScreen: mouse, at: now), to != before {
            if let screen = attached.first(where: { Self.displayID($0) == to }) { followedScreenFrame = screen.frame }
            if let target = computeTargetFrame() { moveToScreen(target) }
            return
        }
        if let delay = screenFollower.pendingDelay(at: now), !screenCheckScheduled {
            screenCheckScheduled = true
            if !placement.tucked, !placement.fullscreenSuppressed, !gateHidden, hiddenUntil == nil,
               let mouse, let screen = attached.first(where: { Self.displayID($0) == mouse }),
               let crop = computeTargetFrame(forPreview: screen) {
                backdrop.anticipate(screen: screen, rect: crop)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.002) { [weak self] in
                guard let self else { return }
                self.screenCheckScheduled = false
                guard self.isVisible, !self.pillDragActive else {
                    self.screenFollower.returnedToCurrentScreen()
                    return
                }
                // Sample even if the last pointer event was coalesced on the way back.
                self.followPointerScreen()
            }
        }
    }

    private func resetScreenMorph() {
        NotificationCenter.default.post(name: PillScreenSwitch.notification, object: nil,
                                        userInfo: [PillScreenSwitch.phaseKey: "reset"])
    }

    /// The panel at a frame, and what the pill has to know about that place, in one step: it never draws one
    /// place's layout at another.
    private func place(at target: NSRect) {
        if frame != target { setFrame(target, display: true) }
        applyPlacement()
    }

    private func applyPlacement() {
        guard let next = nextPlace else { return }
        if placement.dock != next.dock { placement.dock = next.dock }
        if placement.underNotch != (next.notch != nil) { placement.underNotch = next.notch != nil }
        currentNotch = next.notch
        guard let notch = next.notch else { return }
        let radius = PillTopDock.notchRadius(height: notch.height)
        if placement.notchRadius != radius { placement.notchRadius = radius }
        if placement.notchWidth != notch.width { placement.notchWidth = notch.width }
    }

    /// The pill comes in at the place it is at now.
    private func arrive() {
        NotificationCenter.default.post(name: PillScreenSwitch.notification, object: nil,
                                        userInfo: [PillScreenSwitch.phaseKey: "in"])
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = PillScreenSwitch.inSeconds
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.animator().alphaValue = 1
        }
    }

    /// Moves the panel to another screen or another place: out in 45 ms, in at the new one in 95 ms.
    private func moveToScreen(_ target: NSRect) {
        guard !pillDragActive, switchingTo != target else { return }
        if switchingTo != nil, hiddenUntil == nil, !gateHidden {
            // Already on its way out: it comes in at the newer place.
            switchingTo = target
            currentTargetFrame = target
            return
        }
        screenSwitchGeneration += 1
        let generation = screenSwitchGeneration
        currentTargetFrame = target
        // Reduce Motion keeps the fade; the pill leaves out the few points of travel. One that is still coming in
        // turns round from where it is.
        let animate = isVisible && alphaValue > 0.05 && hiddenUntil == nil && !gateHidden
        guard animate else {
            // A switch still fading when this one lands has lost its fade-in (the generation moved on):
            // bring the pill back at once, or it would stay invisible on the new screen.
            let interrupted = isVisible && hiddenUntil == nil && !gateHidden && alphaValue < 0.99
            if switchingTo != nil || interrupted { resetScreenMorph() }
            switchingTo = nil
            place(at: target)
            if interrupted {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0
                    self.animator().alphaValue = 1
                }
                alphaValue = 1
            }
            orderFrontRegardless()
            updateBackdrop()
            return
        }
        switchingTo = target
        NotificationCenter.default.post(name: PillScreenSwitch.notification, object: nil, userInfo: [PillScreenSwitch.phaseKey: "out"])
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = PillScreenSwitch.outSeconds
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            self.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, generation == self.screenSwitchGeneration else { return }
                self.switchingTo = nil
                self.place(at: self.currentTargetFrame)
                self.orderFrontRegardless()
                self.updateBackdrop()
                self.arrive()
            }
        })
    }

    // MARK: - Dock detection

    /// Try Accessibility API for the Dock's actual frame. Returns the top
    /// edge of the dock in NS coords, or nil if AX denied / Dock hidden.
    private func dockTopEdge(on screen: NSScreen) -> CGFloat? {
        // Find Dock process.
        guard let dock = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.apple.dock"
        ).first else { return nil }

        let axApp = AXUIElementCreateApplication(dock.processIdentifier)
        var children: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXChildrenAttribute as CFString, &children) == .success,
              let kids = children as? [AXUIElement] else { return nil }

        // Look for the dock list (first child usually).
        for kid in kids {
            var posValue: CFTypeRef?
            var sizeValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(kid, kAXPositionAttribute as CFString, &posValue) == .success,
                  AXUIElementCopyAttributeValue(kid, kAXSizeAttribute as CFString, &sizeValue) == .success else {
                continue
            }
            var pos = CGPoint.zero
            var size = CGSize.zero
            guard let pv = posValue, CFGetTypeID(pv) == AXValueGetTypeID(),
                  let sv = sizeValue, CFGetTypeID(sv) == AXValueGetTypeID() else { continue }
            let axPos = unsafeBitCast(pv, to: AXValue.self)
            let axSize = unsafeBitCast(sv, to: AXValue.self)
            AXValueGetValue(axPos, .cgPoint, &pos)
            AXValueGetValue(axSize, .cgSize, &size)

            if size.width <= 0 || size.height <= 0 { continue }

            // Convert CG (top-left) → NS (bottom-left) using primary screen height.
            let primaryFrame = NSScreen.screens.first?.frame ?? screen.frame
            let nsBottom = primaryFrame.maxY - (pos.y + size.height)
            let nsTop = nsBottom + size.height

            // Only consider if the dock is on the same screen.
            let dockRect = NSRect(x: pos.x, y: nsBottom, width: size.width, height: size.height)
            if screen.frame.intersects(dockRect) {
                return nsTop
            }
        }
        return nil
    }

    // MARK: - Target frame computation

    private func computeTargetFrame(forPreview preview: NSScreen? = nil) -> NSRect? {
        guard let screen = preview ?? resolveActiveScreen() else { return nil }
        // One panel size for every state, pinned at the dock's place; the pill is pinned inside it
        // at the same point, so it never slides while it changes shape.
        let dockHidden = screen.visibleFrame.size == screen.frame.size
        // The Dock's top edge (AX, cached for 3 s), or the usable area's bottom.
        var bottomY = screen.visibleFrame.minY
        if !dockHidden {
            let now = CACurrentMediaTime()
            if cachedDockScreen !== screen || cachedDockTopEdge == nil || (now - dockEdgeCachedAt) > dockEdgeCacheTTL {
                cachedDockScreen = screen
                cachedDockTopEdge = dockTopEdge(on: screen)
                dockEdgeCachedAt = now
            }
            if let dockTop = cachedDockTopEdge { bottomY = dockTop }
        } else {
            cachedDockTopEdge = nil
        }
        let storedFraction: CGFloat? = UserDefaults.standard.object(forKey: "voice.pillSideFraction") == nil
            ? nil : CGFloat(UserDefaults.standard.double(forKey: "voice.pillSideFraction"))
        let notch: CGFloat
        if #available(macOS 12.0, *) { notch = screen.safeAreaInsets.top } else { notch = 0 }
        let usable = PillLayout.usableFrame(visible: screen.visibleFrame, frame: screen.frame, notchInset: notch)
        let dock = PillDockEdge.from(anchor: pillAnchor)
        var rawOrigin = PillLayout.panelOrigin(dock: dock, sideFraction: storedFraction, visible: usable, bottomY: bottomY)
        // A top-centre pill on a MacBook hangs from the camera notch: centred on it, and it may tuck into it.
        let notchRect = PillTopDock.notchRect(frame: screen.frame, safeTop: notch,
                                              left: screen.auxiliaryTopLeftArea, right: screen.auxiliaryTopRightArea)
        let under = dock == .top ? notchRect : nil
        if let under {
            rawOrigin.x = min(max(usable.minX, under.midX - PillLayout.panelSize.width / 2),
                              usable.maxX - PillLayout.panelSize.width)
            // Hang from the notch's own bottom edge (the menu bar can end a point or two lower), and reach up behind
            // its rounded corners, so the notch and the pill are one black shape.
            rawOrigin.y = under.minY - PillLayout.panelSize.height + PillTopDock.notchRadius(height: under.height)
        }
        if preview == nil { nextPlace = (dock, under) }
        let origin = PillLayout.pixelAligned(rawOrigin, scale: screen.backingScaleFactor)
        if debugEnabled, lastDockHiddenLogged != dockHidden {
            print("[VOICE/dbg] screen=\(screen.localizedName) dockHidden=\(dockHidden) origin=\(origin)")
            lastDockHiddenLogged = dockHidden
        }
        return NSRect(origin: origin, size: PillLayout.panelSize)
    }

    /// True when the pill is in the idle phase — mirrors `rawPhase` from OverlayPillView
    /// but computed directly from RecordingState so the panel can check it without
    /// touching any SwiftUI state. Used to throttle the display link at idle AND
    /// to shrink the hit-test band so the idle dot doesn't intercept clicks
    /// across a wide invisible strip.
    var isIdlePhase: Bool {
        // A one-line notice floats beside the pill; the pill underneath is still the resting bar.
        if recordingState.isCapturingMeeting || recordingState.flowNotice?.isCard == true || hideCardShowing { return false }
        return resolvedPhase == .idle && !FlowVoiceCall.shared.active
    }

    private var resolvedPhase: PillPhase {
        PillPhaseResolver.phase(
            isRecording: recordingState.isRecording,
            isLocked: recordingState.isLocked,
            pendingStart: recordingState.pendingRecordingStart,
            isTranscribing: recordingState.isTranscribing,
            isPolishingSelection: recordingState.isPolishingSelection,
            showingCancelled: recordingState.showingCancelledToast,
            showingUndoPaste: recordingState.showingUndoPasteToast,
            showingPolishDone: recordingState.polishDiff != nil
        )
    }

    /// Immediate reposition — used for notifications. Bypasses display-link
    /// throttle and animates if requested.
    private func repositionImmediate(animated: Bool) {
        // Signal the display link to do a full frame check on the next tick
        // even if we're currently throttled (idle rate). This covers cases
        // like space-change or screen-parameter-change where the pill needs
        // to snap to a new position even while idle.
        needsReposition = true
        guard let target = computeTargetFrame() else { return }

        let intersectsAnyScreen = cachedScreens.contains { $0.frame.intersects(target) }
        guard intersectsAnyScreen else {
            if debugEnabled { print("[VOICE/dbg] target offscreen, skip: \(target)") }
            return
        }

        // Another screen: out there, in here.
        let fromScreen = cachedScreens.first { $0.frame.intersects(frame) }
        let toScreen = cachedScreens.first { $0.frame.intersects(target) }
        if let fromScreen, let toScreen, fromScreen !== toScreen, isVisible {
            moveToScreen(target)
            return
        }

        // The bar never slides across the screen: a long way on the same screen (another edge, a space or screen
        // change) goes the way a change of screen goes. A small correction is simply made.
        _ = animated
        let far = hypot(target.midX - frame.midX, target.minY - frame.minY) > 40
        if far, isVisible, alphaValue > 0.99 || switchingTo != nil {
            moveToScreen(target)
            return
        }
        currentTargetFrame = target
        place(at: target)

        // Re-lift window order after every reposition — some apps temporarily
        // push panels back even at .screenSaver level when they activate.
        orderFrontRegardless()
        updateBackdrop()
    }

    /// Display-link tick — called on vsync. Compares target to current frame,
    /// animates if delta exceeds 0.5pt.
    ///
    /// Frame mutation is deferred to the next runloop tick to ensure we never
    /// call setFrame from inside a CA transaction commit. The display link
    /// dispatches us to main, but main can land mid-transaction during a
    /// SwiftUI re-render — directly calling setFrame from there crashes with
    /// `_postWindowNeedsUpdateConstraints` on macOS 26.
    fileprivate func displayLinkTick() {
        tickCount &+= 1
        displayLinkIdle = isIdlePhase && !idleExpanded
        // Full refresh whenever anything is happening (recording, working, hover, a recent change).
        // The link drops to about 4 Hz only after `fullRateLinger` of true rest.
        let rest = displayLinkIdle && CACurrentMediaTime() >= fullRateUntil
        linkDivisor.withLock { $0 = rest ? 15 : 1 }
        // At rest the display link itself still woke the process at the screen's refresh rate (about 120 times a
        // second on ProMotion) just to be divided down.
        if rest, displayLink != nil || fallbackTimer != nil { parkDisplayLink() }
        // The pointer monitors deliver every move, so the tick only backstops them when they are missing.
        if !pointerMonitorsInstalled { updatePointerPolicy() }
        // IDLE EARLY-EXIT: the CVDisplayLink callback already throttles dispatch
        // to ~4Hz when idle. But if we're here AND idle, do a cheap short-circuit:
        // if the frame hasn't moved, skip all the downstream work immediately.
        // This costs one frame-comparison per 4Hz tick instead of the full
        // resolveActiveScreen + computeTargetFrame path.
        if isIdlePhase {
            let forced = needsReposition
            needsReposition = false
            let cur = self.frame
            // Only run the full target computation if we don't already know the frame is current.
            // currentTargetFrame is updated by repositionImmediate so it tracks the last known good position.
            let cached = currentTargetFrame
            if !forced && cached != .zero &&
               abs(cached.minX - cur.minX) < 0.5 &&
               abs(cached.minY - cur.minY) < 0.5 &&
               abs(cached.height - cur.height) < 0.5 {
                return
            }
        } else {
            needsReposition = false
        }

        guard let target = computeTargetFrame() else { return }
        let cur = self.frame
        let dx = abs(target.minX - cur.minX)
        let dy = abs(target.minY - cur.minY)
        let dh = abs(target.height - cur.height)
        if dx < 0.5 && dy < 0.5 && dh < 0.5 {
            if switchingTo == nil { applyPlacement() }
            return
        }

        let intersectsAnyScreen = cachedScreens.contains { $0.frame.intersects(target) }
        guard intersectsAnyScreen else { return }

        currentTargetFrame = target

        let duration = PillTiming.frameMoveDuration(
            heightChanged: dh > 1,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
        DispatchQueue.main.asyncAfter(deadline: .now()) { [weak self] in
            guard let self else { return }
            // Re-check the target — by the time this fires the screen / state
            // may have moved on. Recomputing is cheap (dock edge is cached).
            guard let now = self.computeTargetFrame() else { return }
            let stillNeedsMove =
                abs(now.minX - self.frame.minX) >= 0.5 ||
                abs(now.minY - self.frame.minY) >= 0.5 ||
                abs(now.height - self.frame.height) >= 0.5
            guard stillNeedsMove else { return }
            // Wispr hides the bar and shows it again on the new display; it never slides across.
            let fromScreen = self.cachedScreens.first { $0.frame.intersects(self.frame) }
            let toScreen = self.cachedScreens.first { $0.frame.intersects(now) }
            let far = hypot(now.midX - self.frame.midX, now.minY - self.frame.minY) > 40
            if let fromScreen, let toScreen, fromScreen !== toScreen || far {
                self.moveToScreen(now)
                return
            }
            self.applyPlacement()

            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = duration
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                ctx.allowsImplicitAnimation = true
                self.animator().setFrame(now, display: true)
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated { self?.updateBackdrop() }
            }
        }
    }

    // MARK: - CVDisplayLink

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        var link: CVDisplayLink?
        let err = CVDisplayLinkCreateWithActiveCGDisplays(&link)
        guard err == kCVReturnSuccess, let link else {
            if fallbackTimer == nil { print("[VOICE] No display link (\(err)): using a timer until a display wakes") }
            startFallbackTimer()
            return
        }
        displayLink = link
        fallbackTimer?.invalidate(); fallbackTimer = nil

        let opaque = Unmanaged.passUnretained(self).toOpaque()
        CVDisplayLinkSetOutputCallback(link, { (_, _, _, _, _, ctx) -> CVReturn in
            guard let ctx else { return kCVReturnSuccess }
            let panel = Unmanaged<OverlayPanel>.fromOpaque(ctx).takeUnretainedValue()
            panel.displayLinkFrameCounter &+= 1
            // Every refresh while the pill is active; ~4 Hz only while it rests (see displayLinkTick).
            let every = panel.linkDivisor.withLock { $0 }
            guard panel.displayLinkFrameCounter % every == 0 else { return kCVReturnSuccess }
            // Keep cheap input-region checks responsive. The main-thread
            // tick still skips expensive positioning/AX work while idle.
            DispatchQueue.main.async { panel.displayLinkTick() }
            return kCVReturnSuccess
        }, opaque)

        // Bind to the current active display.
        if let screen = NSScreen.main,
           let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 {
            CVDisplayLinkSetCurrentCGDisplay(link, CGDirectDisplayID(displayID))
        }

        CVDisplayLinkStart(link)
    }

    private func stopDisplayLink() {
        if let link = displayLink {
            CVDisplayLinkStop(link)
            displayLink = nil
        }
        fallbackTimer?.invalidate(); fallbackTimer = nil
    }

    private func restartDisplayLink() {
        stopDisplayLink()
        startDisplayLink()
    }

    /// While no display is awake there is no display link to be had.
    private var fallbackTimer: Timer?
    private func startFallbackTimer() {
        guard fallbackTimer == nil else { return }
        var ticks = 0
        fallbackTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            ticks += 1
            if ticks % 30 == 0 { self?.startDisplayLink() }
            self?.displayLinkTick()
        }
    }

    // MARK: - Content / lifecycle

    private var pointerWasInsideBand = false
    private var pointerWasInsideIdleHotArea = false
    private var lastPointerLocation: NSPoint?
    /// Common entry for pointer events and the polling backstop.
    func handlePointerMotion(at mouse: NSPoint) {
        // The pointer left the pill's screen: follow it (one rect test per move until then).
        if isVisible, !pillDragActive, !followedScreenFrame.isNull {
            if !followedScreenFrame.contains(mouse) {
                followPointerScreen(at: mouse)
            } else if screenFollower.candidate != nil {
                backdrop.cancelPreview()
                screenFollower.returnedToCurrentScreen()
            }
        }
        // A tucked pill wakes when the pointer comes to its place (or the menu bar or notch above a top dock).
        if placement.tucked, let zone = tuckWakeZone, zone.contains(mouse) {
            refreshTuck(restart: true)
        }
        // Most movement is nowhere near the pill. Do not read observed state,
        // convert view coordinates, or inspect screens on that path.
        guard isVisible, pointerWasInsideBand || pillDragActive || frame.contains(mouse) else { return }
        updatePointerPolicy(at: mouse)
    }
    /// Where the window takes clicks, measured from the bottom of the hosting view: what the pill
    /// draws, with a halo while idle so the pointer can find and keep the small pill.
    func interactiveBand(in bounds: CGSize) -> CGRect {
        let margin: CGFloat = isIdlePhase ? (idleExpanded ? PillHitBand.openHalo : PillHitBand.restingHalo) : 4
        return PillHitBand.measured(measuredHitArea, boundsHeight: bounds.height, margin: margin) ?? .zero
    }

    /// Clickable views' union in the hosting view's top-left coordinates (`OverlayPillView`).
    private var measuredHitArea = CGRect.null
    func updateMeasuredHitArea(_ area: CGRect) {
        guard area != measuredHitArea else { return }
        measuredHitArea = area
        updatePointerPolicy()
    }
    func updatePointerPolicy(at mouse: NSPoint = NSEvent.mouseLocation) {
        guard isVisible, let view = contentView else { return }
        if placement.fullscreenSuppressed {
            if !ignoresMouseEvents { ignoresMouseEvents = true }
            return
        }
        lastPointerLocation = mouse
        let gate = computeGateHidden()
        if gate != gateHidden {
            gateHidden = gate
            if !gate, hiddenUntil == nil { alphaValue = 1 }
            updateBackdrop()
        }
        if gate {
            if !ignoresMouseEvents { ignoresMouseEvents = true }
            if alphaValue != 0 { alphaValue = 0 }
            return
        }
        if let until = hiddenUntil, !hideCardShowing {
            if Date() < until && isIdlePhase {
                if !ignoresMouseEvents { ignoresMouseEvents = true }
                if alphaValue != 0 { alphaValue = 0 }
                return
            }
            hiddenUntil = nil
            alphaValue = 1
        }
        let interactive = FlowVoiceCall.shared.active || hideCardShowing || recordingState.flowNotice != nil || recordingState.isCapturingMeeting
            || recordingState.isRecording || recordingState.isLocked || recordingState.showingCancelledToast
            || recordingState.showingUndoPasteToast || recordingState.polishDiff != nil || isIdlePhase
        let local = view.convert(convertPoint(fromScreen: mouse), from: nil)
        let point = PillHitBand.bottomPoint(local, height: view.bounds.height, flipped: view.isFlipped)
        // During a drag the pill moves away from the cursor, so the band check
        // alone would make the window click-through mid-drag and lose the mouse-up.
        // On a side dock the transparent window reaches past the screen edge. Wispr's bar lives
        // inside its display, so the pointer on a neighbouring display never opens or holds it.
        let pillPoint = NSPoint(x: frame.midX, y: frame.midY)
        let pillScreen = cachedScreens.first { NSMouseInRect(pillPoint, $0.frame, false) }
        let onPillScreen = pillScreen.map { NSMouseInRect(mouse, $0.frame, false) } ?? true
        // Under a notch the window reaches up beside it; the menu bar keeps its clicks there.
        let menuBar = PillHitBand.belongsToMenuBar(mouse, notch: currentNotch, menuBarBottom: pillScreen?.visibleFrame.maxY)
        let inside = pillDragActive
            || (interactive && onPillScreen && !menuBar && interactiveBand(in: view.bounds.size).contains(point))
        // Near the pill the link runs at full rate, so the pill reacts within a frame of the pointer.
        let band = interactiveBand(in: view.bounds.size)
        if onPillScreen, band != .zero, band.insetBy(dx: -pointerNearHalo, dy: -pointerNearHalo).contains(point) {
            noteNearPointer()
        }
        // WindowServer, not just NSView hit testing, must ignore transparent
        // canvas outside the controls so clicks reach the app underneath.
        if ignoresMouseEvents == inside {
            ignoresMouseEvents = !inside
            PillDebugLog.write("policy inside=\(inside) interactive=\(interactive) idle=\(isIdlePhase) point=\(point) band=\(interactiveBand(in: view.bounds.size)) bounds=\(view.bounds.size)")
        }
        let leftBand = pointerWasInsideBand && !inside
        pointerWasInsideBand = inside
        let insideIdleHotArea = interactive && onPillScreen && !menuBar && isIdlePhase && interactiveBand(in: view.bounds.size).contains(point)
        if pointerWasInsideIdleHotArea != insideIdleHotArea {
            pointerWasInsideIdleHotArea = insideIdleHotArea
            refreshTuck(restart: true)
            PillDebugLog.write("hover.area inside=\(insideIdleHotArea)")
            NotificationCenter.default.post(name: Notification.Name("flow.pillPointerChanged"), object: nil,
                                            userInfo: ["inside": insideIdleHotArea])
        }
        if leftBand {
            NotificationCenter.default.post(name: Notification.Name("flow.pillPointerExited"), object: nil)
        }
    }

    private func setupContent() {
        let hostingView = PillHostingView(
            rootView: OverlayPillView(
                state: recordingState,
                onTap: { [weak self] in self?.onTap?() },
                onPolish: { [weak self] level in self?.onPolish?(level) },
                onCancel: { [weak self] in self?.onCancel?() },
                onConfirm: { [weak self] in self?.onConfirm?() },
                onUndoCancel: { [weak self] in self?.onUndoCancel?() },
                onUndoPaste: { [weak self] in self?.onUndoPaste?() },
                onStopMeeting: { [weak self] in self?.onStopMeeting?() },
                onPhaseChange: { [weak self] phase in
                    self?.applyClickThroughPolicy(phase: phase)
                },
                onHitAreaChange: { [weak self] area in
                    self?.updateMeasuredHitArea(area)
                },
                backdropSource: backdrop,
                placement: placement
            )
        )

        if debugEnabled {
            hostingView.wantsLayer = true
            hostingView.layer?.borderColor = NSColor.red.cgColor
            hostingView.layer?.borderWidth = 1
        }

        contentView = hostingView
    }

    /// Motion events make the click-through panel receptive before the next click.
    /// The timer remains a backstop for missed releases and stationary state changes.
    private var pointerTimer: Timer?
    /// Last pointer position the 30 fps backstop timer acted on.
    private var timerPointerMark: NSPoint?
    private var globalPointerMonitor: Any?
    private var localPointerMonitor: Any?

    private var pointerMonitorsInstalled: Bool { globalPointerMonitor != nil && localPointerMonitor != nil }

    /// The pointer is near the pill: run the display link at full rate now, not at the next tick.
    private func noteNearPointer() {
        wakeDisplayLink()
    }

    /// Full refresh now and for `fullRateLinger` after. The divisor is set here, not left to the next tick,
    /// because a resting link ticks only every 15 frames and would delay the reaction by up to 250 ms.
    private func wakeDisplayLink() {
        fullRateUntil = CACurrentMediaTime() + fullRateLinger
        linkDivisor.withLock { $0 = 1 }
        if restTimer != nil {
            restTimer?.invalidate(); restTimer = nil
            startDisplayLink()
        }
    }

    /// The resting pill's only clock while the display link is parked.
    private var restTimer: Timer?
    private func parkDisplayLink() {
        stopDisplayLink()
        restTimer?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            if !self.isIdlePhase || self.idleExpanded || CACurrentMediaTime() < self.fullRateUntil {
                self.restTimer?.invalidate(); self.restTimer = nil
                self.startDisplayLink()
            } else {
                self.displayLinkTick()
            }
        }
        timer.tolerance = 0.25
        RunLoop.main.add(timer, forMode: .common)
        restTimer = timer
    }

    /// Dock the dragged pill would land on, sampled while the drag loop runs (its events never reach
    /// the monitors). Changing dock is a snap and gets a tap.
    private var dragDock: PillDockEdge?
    private func sampleDragDock() {
        let mouse = NSEvent.mouseLocation
        guard let screen = cachedScreens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) else { return }
        let area = screen.visibleFrame
        let dock = PillDockEdge.nearest(to: CGPoint(x: mouse.x - area.minX, y: area.maxY - mouse.y), in: area.size)
        if let dragDock, dragDock != dock { PillHaptics.dockSnap() }
        dragDock = dock
    }

    private func startPointerMonitoring() {
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        if globalPointerMonitor == nil {
            globalPointerMonitor = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] _ in
                MainActor.assumeIsolated { self?.handlePointerMotion(at: NSEvent.mouseLocation) }
            }
        }
        if localPointerMonitor == nil {
            acceptsMouseMovedEvents = true
            localPointerMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
                MainActor.assumeIsolated { self?.handlePointerMotion(at: NSEvent.mouseLocation) }
                return event
            }
        }
    }

    func showPersistent() {
        repositionImmediate(animated: false)
        orderFrontRegardless()
        PillBackdrop.warm()
        startDisplayLink()
        startPointerMonitoring()
        refreshTuck()
        refreshFullscreenVisibility(force: true)
        if pointerTimer == nil {
            // With both monitors the pointer is handled on every move; the timer only backstops missed events.
            let interval = pointerMonitorsInstalled ? 0.5 : 1.0 / 30.0
            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Runs before the still-pointer shortcut below so a stall is caught even when nothing else is
                    // happening.
                    self.backdrop.watchStall(window: self)
                    if !self.pointerMonitorsInstalled {
                        // 30 fps backstop only while the pointer moves or a dictation is live. State changes still
                        // land via monitors, toasts and the 0.5 s installed-monitor path.
                        let mouse = NSEvent.mouseLocation
                        let busy = self.recordingState.isRecording || self.recordingState.isCapturingMeeting
                            || FlowVoiceCall.shared.active
                        if mouse == self.timerPointerMark, !busy { return }
                        self.timerPointerMark = mouse
                    }
                    self.refreshFullscreenVisibility()
                    self.updatePointerPolicy()
                }
            }
            timer.tolerance = 0.01
            RunLoop.main.add(timer, forMode: .common)
            pointerTimer = timer
        }
        if debugEnabled {
            let f = self.frame
            print("[VOICE/dbg] Pill positioned at x=\(Int(f.minX)) y=\(Int(f.minY)) on \(resolveActiveScreen()?.localizedName ?? "no screen")")
        }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    deinit {
        stopDisplayLink()
        restTimer?.invalidate()
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        pointerTimer?.invalidate()
        if let globalPointerMonitor { NSEvent.removeMonitor(globalPointerMonitor) }
        if let localPointerMonitor { NSEvent.removeMonitor(localPointerMonitor) }
        topmostReassertTimer?.invalidate()
        topmostReassertTimer = nil
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        if observesCapturePreference {
            UserDefaults.standard.removeObserver(self, forKeyPath: "hidePillFromScreenCapture")
        }
    }
}

/// A full-screen window suppresses only a pill on the same display.
enum PillFullscreenPolicy {
    static func suppresses(sharesFullscreen: Bool, showingActivity: Bool) -> Bool {
        sharesFullscreen && !showingActivity
    }

    static func hide(fullScreen: Bool, appScreen: Int?, panelScreen: Int?) -> Bool {
        guard fullScreen, let appScreen, let panelScreen else { return false }
        return appScreen == panelScreen
    }
}

// MARK: - Pill diagnostics

/// Off by default. `defaults write com.fortun8te.flow voicePillDebug -bool true` writes pointer
/// and click decisions to ~/Library/Logs/Flow-pill.log so a dead pill can be diagnosed.
enum PillDebugLog {
    static let enabled = UserDefaults.standard.bool(forKey: "voicePillDebug")
    private static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Flow-pill.log")
    static func write(_ line: @autoclosure () -> String) {
        guard enabled else { return }
        let text = "\(Date().timeIntervalSince1970) \(line())\n"
        guard let data = text.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile(); handle.write(data); try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }
}

// MARK: - PillHostingView

/// NSHostingView subclass that only captures mouse events inside the actual
/// visible pill region. The 180×56 panel has substantial empty padding around
/// the capsule; without this override, AppKit consumes clicks anywhere in the
/// panel rect (even when SwiftUI's `.contentShape(Capsule())` ignores them),
/// silently swallowing the user's click on whatever app is underneath.
///
/// We approximate the visible region as a horizontally-centered band at the
/// bottom of the panel matching the largest possible pill bounds (160×34).
/// Points outside that band return nil → AppKit forwards the click to the
/// window below.
private final class PillHostingView<Content: View>: NSHostingView<Content> {
    // Bottom-anchored band that contains every pill phase (idle dot, recording
    // capsule, locked capsule, transcribing dot, cancelled toast). Generous
    // enough to never clip a real interactive control, tight enough that all
    // the click-through padding goes to the app below.

    required init(rootView: Content) {
        super.init(rootView: rootView)
        // CRITICAL: disable constraint-based layout for this hosting view. The
        // panel uses explicit setFrame() calls from the display link; without
        // this, NSHostingView's internal constraints fight setFrame during the
        // CA transaction commit phase, triggering an exception in
        // `_postWindowNeedsUpdateConstraints` (observed crash on live-partial
        // expand on macOS 26+).
        translatesAutoresizingMaskIntoConstraints = true
        autoresizingMask = [.width, .height]
    }

    @MainActor required dynamic init?(coder: NSCoder) {
        fatalError("not implemented")
    }

    // Pin safe-area insets to zero. SwiftUI's auto safe-area handling on a
    // borderless overlay panel triggers `invalidateSafeAreaInsets` during
    // layout, which schedules `setNeedsUpdateConstraints`, which throws if
    // it lands inside a CA transaction commit. Zeroing eliminates the path.
    override var safeAreaInsets: NSEdgeInsets {
        NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let bounds = self.bounds
        let panel = self.window as? OverlayPanel
        let isIdle = panel?.isIdlePhase ?? false
        // Only what the pill draws takes clicks (see PillHitBand); the rest of the panel is
        // transparent and click-through.
        let expanded = panel?.idleExpanded ?? false
        let band = panel?.interactiveBand(in: bounds.size) ?? .zero
        // `point` arrives in the superview's coordinates. Convert it before measuring from
        // the bottom, or every click on the pill lands outside the band and falls through.
        let localPoint = superview.map { convert(point, from: $0) } ?? point
        let bottomPoint = PillHitBand.bottomPoint(localPoint, height: bounds.height, flipped: isFlipped)
        // A stale "expanded" flag (hover-exit missed after a reposition) heals
        // as soon as the pointer is demonstrably outside the expanded band.
        if expanded, isIdle, !band.contains(bottomPoint) { panel?.idleExpanded = false }
        // Quick reject — point is in the dead padding. AppKit will forward the
        // click to whatever window is underneath.
        guard band.contains(bottomPoint) else {
            PillDebugLog.write("hitTest reject point=\(bottomPoint) band=\(band)")
            return nil
        }
        let hit = super.hitTest(point)
        PillDebugLog.write("hitTest accept point=\(bottomPoint) view=\(hit.map { String(describing: type(of: $0)) } ?? "nil")")
        return hit
    }

    /// A press on the pill is a click until the pointer travels 5 pt, then it is a move.
    /// SwiftUI gets the press at once so clicks feel immediate. When the press turns into a
    /// move, SwiftUI is sent a release far outside the pill, which drops its pending click.
    private var pressStart: NSPoint?

    override func mouseDown(with event: NSEvent) {
        PillDebugLog.write("mouseDown at \(event.locationInWindow)")
        pressStart = NSEvent.mouseLocation
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = pressStart, let panel = window as? OverlayPanel, panel.canStartPillMove else {
            super.mouseDragged(with: event)
            return
        }
        let now = NSEvent.mouseLocation
        guard hypot(now.x - start.x, now.y - start.y) > PillDragSession.threshold else {
            super.mouseDragged(with: event)
            return
        }
        pressStart = nil
        if let cancel = NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: -5000, y: -5000),
                                           modifierFlags: [], timestamp: event.timestamp,
                                           windowNumber: event.windowNumber, context: nil,
                                           eventNumber: event.eventNumber, clickCount: 0, pressure: 0) {
            super.mouseUp(with: cancel)
        }
        panel.runPillMove()
    }

    override func mouseUp(with event: NSEvent) {
        pressStart = nil
        super.mouseUp(with: event)
    }

    /// Right-click on the resting or ready bar opens the bar's own menu.
    override func rightMouseDown(with event: NSEvent) {
        // Wispr opens the menu only on the ready bar, which stays open while the menu is up.
        guard let panel = window as? OverlayPanel, panel.isIdlePhase, panel.idleExpanded else {
            super.rightMouseDown(with: event)
            return
        }
        NotificationCenter.default.post(name: Notification.Name("flow.pillMenu"), object: nil, userInfo: ["open": true])
        NSMenu.popUpContextMenu(panel.makeBarMenu(), with: event, for: self)
        NotificationCenter.default.post(name: Notification.Name("flow.pillMenu"), object: nil, userInfo: ["open": false])
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}


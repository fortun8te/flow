// Never touches ScreenCaptureKit (no screen-recording indicator from detection). Window titles come from
// CGWindowList, which only reads them; nothing is captured.
// On macOS older than 14.2 it falls back to the old rule: a known call app is frontmost while the mic is in use.

import Foundation
import AppKit
import CoreGraphics

@MainActor
final class CallAppDetector {

    // MARK: - Public API

    /// `(active, bundleID)`: bundleID is the app that owns the call.
    var onCallStateChange: ((Bool, String?) -> Void)?

    /// Delay the *transition* while dictating instead of losing the only start edge.
    /// A later tick must still prove that the call is active.
    var canStart: (() -> Bool)?

    static let knownCallApps: [String: String] = [
        "com.hnc.Discord": "Discord",
        "us.zoom.xos": "Zoom",
        "com.microsoft.teams2": "Teams",
        "com.microsoft.teams": "Teams",
        "com.tinyspeck.slackmacgap": "Slack",
        "com.apple.FaceTime": "FaceTime",
        "desktop.WhatsApp": "WhatsApp",
        "net.whatsapp.WhatsApp": "WhatsApp",
        "ru.keepcoder.Telegram": "Telegram",
        "com.cisco.webexmeetingsapp": "Webex",
        "Cisco-Systems.Spark": "Webex",
        "org.whispersystems.signal-desktop": "Signal",
        "com.facebook.archon": "Messenger",
        // Browsers: only with a call on the calendar or a call-titled window.
        "com.google.Chrome": "Browser",
        "company.thebrowser.Browser": "Browser",
        "com.apple.Safari": "Browser",
        "com.brave.Browser": "Browser",
        "com.microsoft.edgemac": "Browser",
        "org.mozilla.firefox": "Browser",
        "com.vivaldi.Vivaldi": "Browser",
        "company.thebrowser.dia": "Browser",
        "ai.perplexity.comet": "Browser",
        "app.zen-browser.zen": "Browser",
        "com.operasoftware.Opera": "Browser",
    ]

    private static let messengers: Set<String> = ["desktop.WhatsApp", "net.whatsapp.WhatsApp", "ru.keepcoder.Telegram",
                                                  "org.whispersystems.signal-desktop", "com.facebook.archon"]
    private static let browsers: Set<String> = Set(knownCallApps.filter { $0.value == "Browser" }.map(\.key))
    private static let callTitles = ["google meet", "meet -", "meet –", "zoom meeting", "zoom workplace", "microsoft teams",
                                     "| microsoft teams", "whereby", "webex", "jitsi", "around.co", "gather.town", "riverside.fm", "huddle"]

    /// Called only on a MeetBridge signal. A switch to a non-browser window
    /// should never turn that app into the source of a meeting.
    static func browserSource(frontmost: String?, active: String?) -> String? {
        [active, frontmost].compactMap { $0 }.first { browsers.contains($0) }
    }

    static func callWindowTitle(_ value: String) -> Bool {
        let title = value.lowercased()
        // The dashboard and recording archive contain the names of calls too.
        // Require an explicit live session, never an ordinary lesson or replay.
        if title.contains("ecom uni") || title.contains("ecomuni") {
            if ["recording", "replay", "playlist", "watch.ecomuniversity.com"].contains(where: { title.contains($0) }) {
                return false
            }
            if ["live call", "live coaching", "live workshop"].contains(where: { title.contains($0) }) { return true }
        }
        if callTitles.contains(where: { title.contains($0) }) { return true }
        return title.range(of: #"(?<![a-z-])[a-z]{3}-[a-z]{4}-[a-z]{3}(?![a-z-])"#, options: .regularExpression) != nil
            && title.contains("meet")
    }

    /// Friendly label for an app key ("Zoom", "Google Meet" …).
    static func label(for bundle: String?) -> String {
        guard let bundle else { return "call" }
        if browsers.contains(bundle) { return "browser call" }
        return knownCallApps[bundle] ?? "call"
    }

    // MARK: - State

    private var timer: Timer?
    private let tickInterval: TimeInterval = 6
    private var workspaceObservers: [NSObjectProtocol] = []
    /// When each candidate app was first seen holding the mic in this unbroken run.
    private var holdingSince: [String: Date] = [:]
    private var lastSeen: [String: Date] = [:]
    private let stopAfter: TimeInterval = 15
    /// Muting in some web calls lets go of the microphone. While the call window is still there, wait longer.
    private let mutedBrowserGrace: TimeInterval = 45
    /// Joining a call and then switching tabs hides its title. Seeing it recently is enough.
    private var callTitleSeen: [String: Date] = [:]
    private let titleMemory: TimeInterval = 180
    /// Looks closer while an app might be starting a call, so the wait is the hold time and not the poll.
    private let eagerInterval: TimeInterval = 2
    private var currentInterval: TimeInterval = 0
    /// Replaced in tests. The titles of a browser's windows, also on other Spaces and minimised.
    var windowTitles: (String) -> [String] = CallAppDetector.liveWindowTitles
    var calendarCallNow: () -> Bool = { MeetingCalendarService.shared.currentCall != nil }

    private(set) var currentActiveBundle: String?
    private(set) var suppressedBundle: String?

    // Legacy fallback streaks (macOS < 14.2).
    private var positiveStreak: [String: Int] = [:]
    private var negativeStreak: [String: Int] = [:]

    // MARK: - Lifecycle

    func start() {
        guard timer == nil else { return }
        let nc = NSWorkspace.shared.notificationCenter
        let terminateObs = nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let bundle = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            Task { @MainActor [weak self] in self?.handleAppTerminated(bundle: bundle) }
        }
        workspaceObservers = [terminateObs]
        schedule(every: tickInterval)
        tick()
        print("[CallAppDetector] started — mic owner every \(Int(tickInterval))s")
    }

    private func schedule(every interval: TimeInterval) {
        guard timer == nil || interval != currentInterval else { return }
        timer?.invalidate()
        currentInterval = interval
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
        t.tolerance = interval * 0.15
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        let nc = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers { nc.removeObserver(obs) }
        workspaceObservers.removeAll()
        timer?.invalidate()
        timer = nil
        holdingSince.removeAll()
        lastSeen.removeAll()
        callTitleSeen.removeAll()
        positiveStreak.removeAll()
        negativeStreak.removeAll()
        suppressedBundle = nil
        if let bundle = currentActiveBundle {
            currentActiveBundle = nil
            onCallStateChange?(false, bundle)
        }
        print("[CallAppDetector] stopped")
    }

    func suppressCurrentCall() {
        guard let bundle = currentActiveBundle else { return }
        suppressedBundle = bundle
        print("[CallAppDetector] \(bundle) suppressed until the call ends")
    }

    // MARK: - Evaluation

    private func normalize(_ bundle: String) -> String? {
        if Self.knownCallApps[bundle] != nil { return bundle }
        // Helpers report their own ids: com.google.Chrome.helper, us.zoom.CptHost, com.apple.WebKit.GPU …
        if let match = Self.knownCallApps.keys.first(where: { bundle.hasPrefix($0 + ".") }) { return match }
        if bundle.hasPrefix("us.zoom.") { return "us.zoom.xos" }
        if bundle == "com.apple.avconferenced",
           NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == "com.apple.FaceTime" }) {
            return "com.apple.FaceTime"
        }
        if bundle.hasPrefix("com.apple.WebKit"),
           NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == "com.apple.Safari" }) {
            return "com.apple.Safari"
        }
        return nil
    }

    private func holdNeeded(_ bundle: String) -> TimeInterval {
        if Self.messengers.contains(bundle) { return 15 }
        if Self.browsers.contains(bundle) { return 8 }
        return 6
    }

    /// A browser counts only with evidence of a call: the calendar says one is on now, or a window is or was
    /// just titled like one.
    private func browserLooksLikeCall(_ bundle: String, now: Date) -> Bool {
        if calendarCallNow() { return true }
        noteCallTitle(bundle, now: now)
        return callTitleSeen[bundle].map { now.timeIntervalSince($0) <= titleMemory } ?? false
    }

    @discardableResult
    private func noteCallTitle(_ bundle: String, now: Date) -> Bool {
        guard windowTitles(bundle).contains(where: Self.callWindowTitle) else { return false }
        callTitleSeen[bundle] = now
        return true
    }

    /// Titles only, nothing is captured. Installed web apps (com.google.Chrome.app.…) belong to their browser.
    private static func liveWindowTitles(_ bundle: String) -> [String] {
        let pids = Set(NSWorkspace.shared.runningApplications.filter {
            $0.bundleIdentifier == bundle || $0.bundleIdentifier?.hasPrefix(bundle + ".") == true
        }.map(\.processIdentifier))
        guard !pids.isEmpty, let windows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        return windows.compactMap { window in
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
                  let title = window[kCGWindowName as String] as? String, !title.isEmpty else { return nil }
            return title
        }
    }

    private func tick() {
        guard #available(macOS 14.2, *) else { legacyTick(); return }
        // A transient probe error is not evidence that the foreground app owns
        // the microphone. Never downgrade to the old global-mic heuristic.
        guard let users = MicActivityProbe.inputUsers() else {
            // The same release grace absorbs a brief outage, but a failed
            // probe must not keep an automatic recording running forever.
            evaluate(holders: [], now: Date())
            return
        }
        let holders = Set(users.compactMap { normalize($0.bundleID) })
        evaluate(holders: holders, now: Date())
        schedule(every: currentActiveBundle == nil && !holders.isEmpty ? eagerInterval : tickInterval)
    }

    func evaluate(holders: Set<String>, now: Date) {
        // Only a *confirmed* call gets the 15-second release grace. Several
        // short voice notes must not add up to one continuous microphone hold.
        holdingSince = holdingSince.filter { bundle, _ in
            guard holders.contains(bundle), let last = lastSeen[bundle] else { return false }
            return (0...tickInterval * 2).contains(now.timeIntervalSince(last))
        }
        for bundle in holders {
            lastSeen[bundle] = now
            if holdingSince[bundle] == nil { holdingSince[bundle] = now }
        }
        for bundle in holders where Self.browsers.contains(bundle) { noteCallTitle(bundle, now: now) }
        for (bundle, seen) in lastSeen {
            let silent = now.timeIntervalSince(seen)
            guard silent > stopAfter else { continue }
            if bundle == currentActiveBundle, Self.browsers.contains(bundle), silent <= mutedBrowserGrace,
               noteCallTitle(bundle, now: now) { continue }
            lastSeen[bundle] = nil
            holdingSince[bundle] = nil
        }

        if let active = currentActiveBundle {
            if lastSeen[active] == nil {
                print("[CallAppDetector] \(active) let go of the mic — call ended")
                currentActiveBundle = nil
                callTitleSeen[active] = nil
                if suppressedBundle == active { suppressedBundle = nil }
                onCallStateChange?(false, active)
            }
            return
        }
        guard canStart?() != false else { return }
        let ready = holders.filter { bundle in
            guard let since = holdingSince[bundle], now.timeIntervalSince(since) >= holdNeeded(bundle) else { return false }
            return !Self.browsers.contains(bundle) || browserLooksLikeCall(bundle, now: now)
        }
        // Prefer a real call app over a browser when both hold the mic.
        if let chosen = ready.sorted(by: { (Self.browsers.contains($0) ? 1 : 0, $0) < (Self.browsers.contains($1) ? 1 : 0, $1) }).first {
            print("[CallAppDetector] \(chosen) has held the mic \(Int(now.timeIntervalSince(holdingSince[chosen] ?? now)))s — call detected")
            currentActiveBundle = chosen
            onCallStateChange?(true, chosen)
        }
    }

    /// Before macOS 14.2: a known native call app is frontmost while some process uses the mic.
    private func legacyTick() {
        let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let micInUse = MicActivityProbe.isDefaultInputInUse()
        for bundle in Self.knownCallApps.keys where !Self.browsers.contains(bundle) {
            if micInUse && frontmost == bundle {
                positiveStreak[bundle, default: 0] += 1; negativeStreak[bundle] = 0
            } else {
                negativeStreak[bundle, default: 0] += 1; positiveStreak[bundle] = 0
            }
        }
        if let active = currentActiveBundle {
            if (negativeStreak[active] ?? 0) >= 6 {
                currentActiveBundle = nil
                if suppressedBundle == active { suppressedBundle = nil }
                onCallStateChange?(false, active)
            }
        } else if canStart?() != false, let chosen = positiveStreak.filter({ $0.value >= 2 }).max(by: { $0.value < $1.value })?.key {
            currentActiveBundle = chosen
            onCallStateChange?(true, chosen)
        }
    }

    private func handleAppTerminated(bundle: String?) {
        // Browser renderers and audio helpers can exit during a live call.
        // Only the owning application quitting ends a call immediately.
        guard let key = bundle, Self.knownCallApps[key] != nil else { return }
        holdingSince[key] = nil
        lastSeen[key] = nil
        if currentActiveBundle == key {
            print("[CallAppDetector] \(key) quit — call ended")
            currentActiveBundle = nil
            if suppressedBundle == key { suppressedBundle = nil }
            onCallStateChange?(false, key)
        }
    }
}

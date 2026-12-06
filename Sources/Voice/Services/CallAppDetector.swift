// CallAppDetector.swift
// Notices when Jordan is on a call, so meeting notes can start by themselves (30 Nov 2026 rewrite).
//
// Signal: which app is reading the microphone right now (Core Audio process objects, macOS 14.2+). Flow's own
// process is excluded, so dictation never looks like a call.
//   • Call apps (Zoom, Teams, Slack huddles, FaceTime, Discord, Webex): the app holds the mic for 6 s.
//   • Messengers (WhatsApp, Telegram): 15 s, so a quick voice message is not a call.
//   • Browsers (Chrome, Arc, Safari, Brave, Edge, Firefox): 8 s, AND either a video call on the user's calendar right
//     now or a browser window titled like a call (Google Meet, Zoom, Teams, Whereby, Webex, Jitsi). A browser using
//     the mic for anything else is ignored.
// The call ends when that app has let go of the mic for 15 s, or quits.
// "Not this one" suppresses the current call until it ends; a manual Stop does the same (no new transition fires).
//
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
        // Browsers: only with a call on the calendar or a call-titled window.
        "com.google.Chrome": "Browser",
        "company.thebrowser.Browser": "Browser",
        "com.apple.Safari": "Browser",
        "com.brave.Browser": "Browser",
        "com.microsoft.edgemac": "Browser",
        "org.mozilla.firefox": "Browser",
        "com.vivaldi.Vivaldi": "Browser",
    ]

    private static let messengers: Set<String> = ["desktop.WhatsApp", "net.whatsapp.WhatsApp", "ru.keepcoder.Telegram"]
    private static let browsers: Set<String> = Set(knownCallApps.filter { $0.value == "Browser" }.map(\.key))
    private static let callTitles = ["google meet", "meet -", "meet –", "zoom meeting", "zoom workplace", "microsoft teams",
                                     "| microsoft teams", "whereby", "webex", "jitsi", "around", "gather", "riverside", "huddle"]

    /// Friendly label for an app key ("Zoom", "Google Meet" …).
    static func label(for bundle: String?) -> String {
        guard let bundle else { return "call" }
        if browsers.contains(bundle) { return "browser call" }
        return knownCallApps[bundle] ?? "call"
    }

    // MARK: - State

    private var timer: Timer?
    private let tickInterval: TimeInterval = 3
    private var workspaceObservers: [NSObjectProtocol] = []
    /// When each candidate app was first seen holding the mic in this unbroken run.
    private var holdingSince: [String: Date] = [:]
    private var lastSeen: [String: Date] = [:]
    private let stopAfter: TimeInterval = 15

    private(set) var currentActiveBundle: String?
    /// "Not this one" (or a manual stop) for the current call: stay quiet until it ends.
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
        let t = Timer.scheduledTimer(withTimeInterval: tickInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
        print("[CallAppDetector] started — mic owner every \(Int(tickInterval))s")
    }

    func stop() {
        let nc = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers { nc.removeObserver(obs) }
        workspaceObservers.removeAll()
        timer?.invalidate()
        timer = nil
        holdingSince.removeAll()
        lastSeen.removeAll()
        positiveStreak.removeAll()
        negativeStreak.removeAll()
        suppressedBundle = nil
        if let bundle = currentActiveBundle {
            currentActiveBundle = nil
            onCallStateChange?(false, bundle)
        }
        print("[CallAppDetector] stopped")
    }

    /// Ignore the current call until it ends ("Not this one", or he stopped the notes himself).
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

    /// A browser counts only with evidence of a call: the calendar says one is on now, or a window is titled like one.
    private func browserLooksLikeCall(_ bundle: String) -> Bool {
        if MeetingCalendarService.shared.currentCall != nil { return true }
        let pids = Set(NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == bundle }.map(\.processIdentifier))
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
        for w in windows {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
                  let title = (w[kCGWindowName as String] as? String)?.lowercased(), !title.isEmpty else { continue }
            if Self.callTitles.contains(where: { title.contains($0) }) { return true }
        }
        return false
    }

    private func tick() {
        guard let users = MicActivityProbe.inputUsers() else { legacyTick(); return }
        let now = Date()
        let holders = Set(users.compactMap { normalize($0.bundleID) })
        for bundle in holders {
            lastSeen[bundle] = now
            if holdingSince[bundle] == nil { holdingSince[bundle] = now }
        }
        for (bundle, seen) in lastSeen where now.timeIntervalSince(seen) > stopAfter {
            lastSeen[bundle] = nil
            holdingSince[bundle] = nil
        }

        if let active = currentActiveBundle {
            if lastSeen[active] == nil {
                print("[CallAppDetector] \(active) let go of the mic — call ended")
                currentActiveBundle = nil
                if suppressedBundle == active { suppressedBundle = nil }
                onCallStateChange?(false, active)
            }
            return
        }
        let ready = holders.filter { bundle in
            guard let since = holdingSince[bundle], now.timeIntervalSince(since) >= holdNeeded(bundle) else { return false }
            return !Self.browsers.contains(bundle) || browserLooksLikeCall(bundle)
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
        } else if let chosen = positiveStreak.filter({ $0.value >= 2 }).max(by: { $0.value < $1.value })?.key {
            currentActiveBundle = chosen
            onCallStateChange?(true, chosen)
        }
    }

    private func handleAppTerminated(bundle: String?) {
        guard let bundle, let key = normalize(bundle) else { return }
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

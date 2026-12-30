import AppKit
import ScreenCaptureKit

// MARK: - The window list behind the glass
//
// A stream start whose read took longer than its 1.2 s retry started a second read beside the first. macOS answers
// capture requests one at a time, so PURE's screenshot tool queued behind these reads for up to 13.5 s and gave up.
// Now every read goes through one gate: on-screen windows only (about 40), one read in flight (callers join it), at
// least `minimumGap` between reads, one settled read after a burst of display changes, and a doubling backoff for a
// display a fresh list still does not name. The glass simply falls back to its blur meanwhile.

/// What the gate needs from a window list. A protocol so the request rules are tested without ScreenCaptureKit.
protocol PillWindowList: Sendable {
    var displayIDs: [CGDirectDisplayID] { get }
    var windowCount: Int { get }
    /// True when the list names this process (its app, or one of its windows), so the filter can leave the pill out.
    func includesProcess(_ pid: pid_t) -> Bool
}

/// ScreenCaptureKit's list, carried across the gate.
struct PillShareableList: PillWindowList, @unchecked Sendable {
    let content: SCShareableContent
    var displayIDs: [CGDirectDisplayID] { content.displays.map(\.displayID) }
    var windowCount: Int { content.windows.count }
    func includesProcess(_ pid: pid_t) -> Bool {
        content.applications.contains { $0.processID == pid }
            || content.windows.contains { $0.owningApplication?.processID == pid }
    }

    @MainActor static func read(onScreenOnly: Bool) async -> PillShareableList? {
        guard CGPreflightScreenCaptureAccess(),
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: onScreenOnly)
        else { return nil }
        return PillShareableList(content: content)
    }
}

/// One gate for every window-list read the pill makes. All state is on the main actor.
@MainActor
final class PillWindowListGate<List: PillWindowList> {
    struct Rules {
        /// Never start two reads closer together than this.
        var minimumGap: CFTimeInterval = 2
        /// Display changes arrive in bursts: read once this long after the last one.
        var settle: CFTimeInterval = 1
        /// A display a fresh list does not name waits this long before the next read, doubling up to `maximumBackoff`.
        var firstBackoff: CFTimeInterval = 5
        var maximumBackoff: CFTimeInterval = 120
        /// The all-windows read (only when an on-screen list leaves this app out) at most this often.
        var fullReadGap: CFTimeInterval = 60
    }

    typealias Fetch = @MainActor @Sendable (_ onScreenOnly: Bool) async -> List?

    let rules: Rules
    private let fetch: Fetch
    private let now: @MainActor () -> CFTimeInterval
    private let pid: pid_t

    /// The last list read, and when.
    private(set) var list: List?
    private(set) var listAt: CFTimeInterval = -.infinity
    /// Reads started since launch (tests and telemetry), and how many ran at once at most.
    private(set) var reads = 0
    private(set) var fullReads = 0
    private(set) var mostAtOnce = 0
    private var atOnce = 0

    private var epoch = 0
    private var listEpoch = -1
    private var inFlight: Task<List?, Never>?
    private var lastReadStarted: CFTimeInterval = -.infinity
    private var lastFullRead: CFTimeInterval = -.infinity
    private var missing: [CGDirectDisplayID: (until: CFTimeInterval, misses: Int)] = [:]
    private var settling: Task<Void, Never>?

    init(rules: Rules = Rules(), pid: pid_t = ProcessInfo.processInfo.processIdentifier,
         now: @escaping @MainActor () -> CFTimeInterval = { CACurrentMediaTime() }, fetch: @escaping Fetch) {
        self.rules = rules
        self.pid = pid
        self.now = now
        self.fetch = fetch
    }

    /// The kept list when it can serve this display: it names the display and this app.
    func usable(for display: CGDirectDisplayID) -> List? {
        guard let list, list.displayIDs.contains(display), list.includesProcess(pid) else { return nil }
        return list
    }

    /// True while a display that fresh lists lacked waits out its backoff.
    func backingOff(_ display: CGDirectDisplayID) -> Bool {
        guard let entry = missing[display] else { return false }
        return now() < entry.until
    }

    /// A list that can serve `display`, reading a fresh one only when the rules allow. Nil means no capture for now.
    func list(for display: CGDirectDisplayID, reason: String) async -> List? {
        if let ready = usable(for: display) { return ready }
        if backingOff(display) { return nil }
        let before = epoch
        guard var fresh = await read(reason: reason) else { return nil }
        if fresh.displayIDs.contains(display), !fresh.includesProcess(pid), now() - lastFullRead >= rules.fullReadGap,
           let full = await read(reason: reason + "-full", onScreenOnly: false) {
            // An on-screen list leaves this app out while its panel is not ordered in yet.
            fresh = full
        }
        if fresh.displayIDs.contains(display), fresh.includesProcess(pid) {
            missing[display] = nil
            return fresh
        }
        // Only a list read after the latest display change says the display is really missing.
        if listEpoch == epoch, before == epoch { noteMissing(display) }
        return nil
    }

    /// Reads ahead of need (launch, display change). Respects every rule; never more than one read at a time.
    func prefetch(for display: CGDirectDisplayID? = nil, reason: String) {
        if let display {
            guard usable(for: display) == nil, !backingOff(display) else { return }
            Task { _ = await self.list(for: display, reason: reason) }
        } else {
            Task { _ = await self.read(reason: reason) }
        }
    }

    /// The displays changed: forget the backoffs and read once the burst of notifications has settled.
    /// The kept list stays for the displays it still names.
    func displaysChanged() {
        epoch += 1
        missing.removeAll()
        settling?.cancel()
        let delay = rules.settle
        settling = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.settling = nil
            _ = await self.read(reason: "displays")
        }
    }

    /// A stream start failed on the kept list (a display went away): the next request reads again.
    func discard() {
        list = nil
        listEpoch = -1
    }

    /// Joins the read in flight, or starts one unless the last began under `minimumGap` ago. The all-windows read
    /// keeps to its own `fullReadGap` instead (it follows an on-screen read in the same request).
    @discardableResult
    func read(reason: String, onScreenOnly: Bool = true) async -> List? {
        if let inFlight { return await inFlight.value }
        let started = now()
        let gapOK = onScreenOnly ? started - lastReadStarted >= rules.minimumGap : started - lastFullRead >= rules.fullReadGap
        guard gapOK else { return listEpoch == epoch ? list : nil }
        lastReadStarted = started
        if !onScreenOnly { lastFullRead = started; fullReads += 1 }
        reads += 1
        atOnce += 1
        mostAtOnce = max(mostAtOnce, atOnce)
        let readEpoch = epoch
        let fetch = self.fetch
        let task = Task { @MainActor in await fetch(onScreenOnly) }
        inFlight = task
        let result = await task.value
        inFlight = nil
        atOnce -= 1
        if let result {
            list = result
            listAt = now()
            listEpoch = readEpoch
        }
        Telemetry.log("pill.backdrop.list", properties: [
            "ms": Int(((CACurrentMediaTime() - started) * 1000).rounded()),
            "reason": reason, "onscreen": onScreenOnly, "ok": result != nil,
            "windows": result?.windowCount ?? -1, "displays": result?.displayIDs.count ?? -1])
        return result
    }

    private func noteMissing(_ display: CGDirectDisplayID) {
        let misses = (missing[display]?.misses ?? 0) + 1
        let wait = min(rules.maximumBackoff, rules.firstBackoff * pow(2, Double(misses - 1)))
        missing[display] = (now() + wait, misses)
        Telemetry.log("pill.backdrop.list_backoff", properties: ["seconds": Int(wait), "misses": misses])
    }
}

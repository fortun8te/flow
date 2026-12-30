import AppKit
import ScreenCaptureKit

/// One look when the pen goes down, then a fresh one about twice a second. It stops with the pen.
@MainActor
final class DrawCamera {
    struct Frame: @unchecked Sendable {
        let image: CGImage
        let scale: CGFloat
        let taken: TimeInterval
        let own: Set<CGWindowID>
        let apps: [(name: String, frame: CGRect)]
        let origin: CGPoint

        func app(at point: CGPoint) -> String? {
            apps.first { $0.frame.contains(CGPoint(x: origin.x + point.x, y: origin.y + point.y)) }?.name
        }
    }

    private enum Trouble: Error { case failed }

    let display: CGDirectDisplayID
    private let scale: CGFloat
    private var content: SCShareableContent?
    private(set) var latest: Frame?
    private var looking: Task<Frame?, Never>?
    private var loop: Task<Void, Never>?
    /// Every new look, for the check whether the last picture's place still looks the same.
    var onFrame: ((Frame) -> Void)?

    init(screen: NSScreen) {
        display = screen.displayID
        scale = screen.backingScaleFactor
    }

    func start(own: @escaping () -> Set<CGWindowID>) {
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if let frame = await self.look(own()), !Task.isCancelled { self.onFrame?(frame) }
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    func stop() { loop?.cancel(); loop = nil; onFrame = nil }

    func finish(own: Set<CGWindowID>) async -> Frame? {
        stop()
        if latest == nil || latest?.own != own { _ = await looking?.value }
        if let latest, latest.own == own { return latest }
        if !own.isEmpty { try? await Task.sleep(for: .milliseconds(180)) }
        for _ in 0..<2 {
            if let frame = await look(own) { return frame }
            content = nil
            try? await Task.sleep(for: .milliseconds(120))
        }
        return latest
    }

    private func look(_ own: Set<CGWindowID>) async -> Frame? {
        let work = Task { () -> Frame? in try? await self.shoot(own) }
        looking = work
        let frame = await work.value
        if let frame { latest = frame }
        return frame
    }

    private func shoot(_ own: Set<CGWindowID>) async throws -> Frame {
        let me = ProcessInfo.processInfo.processIdentifier
        // A list made before the overlay was on screen can miss Flow, and then the overlay would be in the picture.
        if content?.applications.contains(where: { $0.processID == me }) != true
            || !own.isSubset(of: Set(content?.windows.map(\.windowID) ?? [])) {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        }
        guard let content, let shown = content.displays.first(where: { $0.displayID == display }) else { throw Trouble.failed }
        let mine = content.applications.filter { $0.processID == me }
        guard !mine.isEmpty else { throw Trouble.failed }
        let filter = SCContentFilter(display: shown, excludingApplications: mine, exceptingWindows: content.windows.filter { own.contains($0.windowID) })
        let config = SCStreamConfiguration()
        config.width = Int(CGFloat(shown.width) * scale)
        config.height = Int(CGFloat(shown.height) * scale)
        config.showsCursor = false
        config.capturesAudio = false
        let now = ProcessInfo.processInfo.systemUptime
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        // The window server lists them from the front to the back.
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let apps = rows.compactMap { row -> (String, CGRect)? in
            guard row[kCGWindowLayer as String] as? Int == 0, row[kCGWindowOwnerPID as String] as? Int32 != me,
                  let name = row[kCGWindowOwnerName as String] as? String,
                  let box = row[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: box) else { return nil }
            return (name, frame)
        }
        return Frame(image: image, scale: CGFloat(image.width) / CGFloat(max(1, shown.width)), taken: now, own: own, apps: apps, origin: shown.frame.origin)
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID { deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0 }
}

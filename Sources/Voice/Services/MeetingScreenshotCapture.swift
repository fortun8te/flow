import AppKit
import ScreenCaptureKit

enum MeetingScreenshotCaptureError: LocalizedError {
    case permissionDenied
    case noContent
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Allow Screen Recording for Flow in System Settings, then try again."
        case .noContent:
            return "No screen or window is available to capture."
        case .failed(let message):
            return "The screenshot could not be saved. \(message)"
        }
    }
}

/// Captures one image only after an explicit user action. This type is never
/// called at launch, from a timer, or by meeting auto-detection.
@MainActor
enum MeetingScreenshotCapture {
    static func capturePNG() async throws -> Data {
        guard CGPreflightScreenCaptureAccess() else {
            _ = CGRequestScreenCaptureAccess()
            throw MeetingScreenshotCaptureError.permissionDenied
        }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
        } catch {
            throw MeetingScreenshotCaptureError.failed(error.localizedDescription)
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let frontmostBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let candidates = content.windows.filter { window in
            window.isOnScreen && window.owningApplication?.processID != ownPID
        }
        let window = candidates.first { $0.owningApplication?.bundleIdentifier == frontmostBundle }
            ?? candidates.first

        let filter: SCContentFilter
        if let window {
            filter = SCContentFilter(desktopIndependentWindow: window)
        } else {
            guard let display = content.displays.first else { throw MeetingScreenshotCaptureError.noContent }
            if let ownApplication = content.applications.first(where: { $0.processID == ownPID }) {
                filter = SCContentFilter(
                    display: display,
                    excludingApplications: [ownApplication],
                    exceptingWindows: []
                )
            } else {
                let ownWindows = content.windows.filter { $0.owningApplication?.processID == ownPID }
                filter = SCContentFilter(display: display, excludingWindows: ownWindows)
            }
        }

        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = false
        configuration.showsCursor = false
        configuration.queueDepth = 1

        do {
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: configuration
            )
            return try pngData(from: image)
        } catch let error as MeetingScreenshotCaptureError {
            throw error
        } catch {
            throw MeetingScreenshotCaptureError.failed(error.localizedDescription)
        }
    }

    private static func pngData(from image: CGImage) throws -> Data {
        let size = NSSize(width: CGFloat(image.width), height: CGFloat(image.height))
        let nsImage = NSImage(cgImage: image, size: size)
        guard let tiff = nsImage.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            throw MeetingScreenshotCaptureError.failed("The image could not be encoded.")
        }
        return png
    }
}

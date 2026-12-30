import Foundation

/// One locally saved screenshot attached to a meeting.
struct MeetingScreenshot: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let filePath: String
    let capturedAt: Date
    /// Seconds from the beginning of the meeting recording.
    let elapsed: TimeInterval

    var url: URL { URL(fileURLWithPath: filePath) }

    var timestampLabel: String {
        let total = max(0, Int(elapsed.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        return String(format: "%02d:%02d:%02d", hours, minutes, seconds)
    }
}

enum MeetingScreenshotStoreError: LocalizedError {
    case emptyImage
    case invalidManifest

    var errorDescription: String? {
        switch self {
        case .emptyImage:
            return "The captured image was empty."
        case .invalidManifest:
            return "The meeting screenshot list could not be read. Your existing screenshots were left untouched."
        }
    }
}

/// Stores screenshot PNGs and their small JSON manifest outside the transcript database.
/// A meeting ID is the only value used in the folder name, so no meeting title or
/// transcript text is written to disk by this type.
final class MeetingScreenshotStore {
    private let root: URL
    // All store instances share one lock so the menu and notes window cannot
    // overwrite each other's manifest updates.
    private static let lock = NSLock()

    init(directory: URL? = nil) {
        self.root = directory ?? Self.defaultDirectory
    }

    static var defaultDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("Voice", isDirectory: true)
            .appendingPathComponent("meeting-screenshots", isDirectory: true)
    }

    private func meetingDirectory(_ meetingID: UUID) -> URL {
        root.appendingPathComponent(meetingID.uuidString, isDirectory: true)
    }

    private func manifestURL(_ meetingID: UUID) -> URL {
        meetingDirectory(meetingID).appendingPathComponent("manifest.json")
    }

    private func readManifest(_ meetingID: UUID) throws -> [MeetingScreenshot] {
        let url = manifestURL(meetingID)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        do {
            return try JSONDecoder().decode([MeetingScreenshot].self, from: data)
        } catch {
            throw MeetingScreenshotStoreError.invalidManifest
        }
    }

    private func writeManifest(_ screenshots: [MeetingScreenshot], for meetingID: UUID) throws {
        let data = try JSONEncoder().encode(screenshots)
        try data.write(to: manifestURL(meetingID), options: .atomic)
    }

    /// Returns screenshots in meeting-time order. Missing files are hidden rather
    /// than making the rest of the meeting unreadable.
    func screenshots(for meetingID: UUID) -> [MeetingScreenshot] {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard let screenshots = try? readManifest(meetingID) else { return [] }
        return screenshots
            .filter { FileManager.default.fileExists(atPath: $0.filePath) }
            .sorted { left, right in
                if left.elapsed == right.elapsed { return left.capturedAt < right.capturedAt }
                return left.elapsed < right.elapsed
            }
    }

    /// Saves a PNG and atomically updates the meeting's manifest.
    @discardableResult
    func save(data: Data, meetingID: UUID, elapsed: TimeInterval, capturedAt: Date = Date()) throws -> MeetingScreenshot {
        guard !data.isEmpty else { throw MeetingScreenshotStoreError.emptyImage }

        Self.lock.lock()
        defer { Self.lock.unlock() }

        let directory = meetingDirectory(meetingID)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let id = UUID()
        let fileURL = directory.appendingPathComponent("\(id.uuidString).png")
        let saved = MeetingScreenshot(
            id: id,
            filePath: fileURL.path,
            capturedAt: capturedAt,
            elapsed: max(0, elapsed)
        )

        do {
            try data.write(to: fileURL, options: .atomic)
            var screenshots = try readManifest(meetingID)
            screenshots.append(saved)
            screenshots.sort { left, right in
                if left.elapsed == right.elapsed { return left.capturedAt < right.capturedAt }
                return left.elapsed < right.elapsed
            }
            try writeManifest(screenshots, for: meetingID)
            return saved
        } catch {
            // Do not leave an unreferenced PNG behind when the manifest cannot be written.
            try? FileManager.default.removeItem(at: fileURL)
            throw error
        }
    }

    /// Called when the meeting itself is deleted. The folder name is a UUID,
    /// never user-provided text.
    func remove(for meetingID: UUID) {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try? FileManager.default.removeItem(at: meetingDirectory(meetingID))
    }

    /// Markdown for notes exports. File URLs keep the images linked to the
    /// original local PNGs without copying them to another folder.
    func markdownSection(for meetingID: UUID) -> String {
        let screenshots = screenshots(for: meetingID)
        guard !screenshots.isEmpty else { return "" }

        var output = "## Screenshots\n\n"
        for screenshot in screenshots {
            output += "### \(screenshot.timestampLabel)\n\n"
            output += "![Screenshot at \(screenshot.timestampLabel)](<\(screenshot.url.absoluteString)>)\n\n"
        }
        return output
    }
}

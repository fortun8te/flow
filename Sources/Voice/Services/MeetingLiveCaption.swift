import Foundation

/// The last line heard in the running meeting, for PURE's recording view. State messages are readable by every
/// process, so they only carry when a line was heard.
enum MeetingLiveCaption {
    static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VOICE/live-caption.json")
    }

    static func write(_ text: String, meetingId: String, at: Date = Date(), to url: URL = file) -> Bool {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, let data = try? JSONSerialization.data(withJSONObject: [
            "meetingId": meetingId, "text": String(line.suffix(300)), "at": at.timeIntervalSince1970]) else { return false }
        let part = url.appendingPathExtension("part")
        try? FileManager.default.removeItem(at: part)
        guard FileManager.default.createFile(atPath: part.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
        return rename(part.path, url.path) == 0
    }

    static func clear(_ url: URL = file) { try? FileManager.default.removeItem(at: url) }
}

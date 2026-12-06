import Foundation

/// Hands a saved meeting to the local notes worker (Resources/meeting_notes.py), which transcribes it on the PC when
/// the PC is already awake or on this Mac otherwise, splits "You" (mic) from "Others" (the call), and writes short
/// notes with a local model. Nothing leaves Jordan's machines. 30 Nov 2026.
///
/// The worker runs from a LaunchAgent that watches the jobs folder, so a job survives Flow quitting, the PC sleeping
/// or a reboot. A job is a small JSON file; the worker retries with back-off and never deletes audio.
enum MeetingNotesQueue {
    static let label = "com.fortun8te.flow.meeting-notes"
    static var voiceDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/VOICE", isDirectory: true)
    }
    static var jobsDir: URL { voiceDir.appendingPathComponent("meeting-jobs", isDirectory: true) }
    static var installedScript: URL { voiceDir.appendingPathComponent("bin/meeting_notes.py") }
    static var router: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".agents/skills/watch/scripts/ultraasr.py")
    }
    static var agentPlist: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    /// Off switch: `defaults write com.fortun8te.flow voice.meetingNotesWorker -bool NO` keeps the old in-app path.
    static var enabled: Bool {
        UserDefaults.standard.object(forKey: "voice.meetingNotesWorker") == nil
            || UserDefaults.standard.bool(forKey: "voice.meetingNotesWorker")
    }

    /// The worker can take a job: it is installed, Parakeet routing exists, and the user has not switched it off.
    static var available: Bool {
        enabled && FileManager.default.isReadableFile(atPath: installedScript.path)
            && FileManager.default.isReadableFile(atPath: router.path)
    }

    private static var python: String {
        let brew = "/opt/homebrew/bin/python3"
        return FileManager.default.isExecutableFile(atPath: brew) ? brew : "/usr/bin/python3"
    }

    /// Copy the bundled worker into Application Support and (re)load its LaunchAgent when either changed.
    /// Cheap when nothing changed: two file compares. Never runs from preview copies or harness modes.
    static func installIfNeeded() {
        guard enabled, let bundled = bundledScript() else { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: installedScript.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createDirectory(at: jobsDir, withIntermediateDirectories: true)
            let new = try Data(contentsOf: bundled)
            if (try? Data(contentsOf: installedScript)) != new {
                try new.write(to: installedScript, options: .atomic)
                print("[MEETING-NOTES] worker installed → \(installedScript.path)")
            }
            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": [python, installedScript.path, "drain"],
                "WatchPaths": [jobsDir.path],
                "StartInterval": 300,
                "RunAtLoad": true,
                "ProcessType": "Background",
                "LowPriorityIO": true,
                "EnvironmentVariables": ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"],
                "StandardOutPath": "/dev/null",
                "StandardErrorPath": FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/flow-meeting-notes.err").path,
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            let changed = (try? Data(contentsOf: agentPlist)) != data
            if changed {
                try fm.createDirectory(at: agentPlist.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: agentPlist, options: .atomic)
            }
            let domain = "gui/\(getuid())"
            let loaded = launchctl(["print", "\(domain)/\(label)"]) == 0
            if changed && loaded { _ = launchctl(["bootout", "\(domain)/\(label)"]) }
            if changed || !loaded {
                let rc = launchctl(["bootstrap", domain, agentPlist.path])
                print("[MEETING-NOTES] LaunchAgent \(changed ? "updated" : "loaded") rc=\(rc)")
            }
        } catch {
            print("[MEETING-NOTES] install failed: \(error.localizedDescription)")
        }
    }

    /// Queue one saved meeting. Returns false when the worker is unavailable, so the caller keeps the old in-app path.
    @discardableResult
    static func enqueue(meetingId: UUID, audio: URL, tracks: URL?, calendarTitle: String?, sourceApp: String?) -> Bool {
        guard available else { return false }
        let id = meetingId.uuidString
        let job: [String: Any] = [
            "id": id, "audio": audio.path, "tracks": tracks?.path ?? NSNull(),
            "calendarTitle": calendarTitle ?? NSNull(), "sourceApp": sourceApp ?? NSNull(),
            "state": "queued", "line": "Waiting to transcribe", "attempts": 0, "nextTry": 0,
            "createdAt": ISO8601DateFormatter().string(from: Date()),
        ]
        do {
            try FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: job, options: [.prettyPrinted])
            try data.write(to: jobsDir.appendingPathComponent(id + ".json"), options: .atomic)
            _ = launchctl(["kickstart", "gui/\(getuid())/\(label)"])
            print("[MEETING-NOTES] queued \(id.prefix(8)) tracks=\(tracks != nil)")
            return true
        } catch {
            print("[MEETING-NOTES] enqueue failed: \(error.localizedDescription)")
            return false
        }
    }

    /// The worker still owns this meeting (queued, working or waiting to retry).
    static func hasPendingJob(_ id: UUID) -> Bool {
        let url = jobsDir.appendingPathComponent(id.uuidString + ".json")
        guard let data = try? Data(contentsOf: url),
              let job = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let state = job["state"] as? String else { return false }
        return state != "done"
    }

    @discardableResult
    private static func launchctl(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus } catch { return -1 }
    }

    private static func bundledScript() -> URL? {
        let name = "meeting_notes"
        if let direct = Bundle.main.url(forResource: name, withExtension: "py") { return direct }
        let bundled = Bundle.main.url(forResource: "Voice_Voice", withExtension: "bundle")
        let adjacent = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("Voice_Voice.bundle")
        for url in [bundled, adjacent].compactMap({ $0 }) {
            if let script = Bundle(url: url)?.url(forResource: name, withExtension: "py") { return script }
        }
        return nil
    }
}

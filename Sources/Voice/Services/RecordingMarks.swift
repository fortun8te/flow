import Foundation

/// Why a saved recording has no words in the history. The launch pass reads every recording without an entry as one
/// cut off by a crash, so noise Flow had already rejected came back as a "recovered" dictation.
enum RecordingMarks {
    enum Mark: String { case rejected, cancelled }

    /// The launch pass only looks a week back; this is far more than a week of either.
    private static let limit = 500

    private static func key(_ mark: Mark) -> String { "flow.recordings." + mark.rawValue }

    static func mark(_ url: URL, as mark: Mark, defaults: UserDefaults = .standard) {
        let name = url.lastPathComponent.lowercased()
        var names = defaults.stringArray(forKey: key(mark)) ?? []
        guard !names.contains(name) else { return }
        names.append(name)
        defaults.set(Array(names.suffix(limit)), forKey: key(mark))
    }

    static func has(_ url: URL, _ mark: Mark, defaults: UserDefaults = .standard) -> Bool {
        (defaults.stringArray(forKey: key(mark)) ?? []).contains(url.lastPathComponent.lowercased())
    }
}

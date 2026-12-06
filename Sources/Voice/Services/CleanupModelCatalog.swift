import Darwin
import Foundation

/// One immutable, indexed snapshot of the user-edited cleanup catalog (`cleanup-models.json`). Warm selection,
/// readiness and deadline checks read the file's metadata, not the JSON: the snapshot is reused until the file
/// changes (size, inode, or modification or change time). A changed or invalid revision never reuses settings from
/// the previous one.
final class CleanupModelCatalog: @unchecked Sendable {
    static let maximumBytes = 4 * 1024 * 1024
    private static let cache = CleanupCatalogCache()

    let prompt: String?
    private let rows: [String: [String: Any]]

    static func load(from url: URL) -> CleanupModelCatalog? { cache.load(from: url) }

    func row(id: String) -> [String: Any]? { rows[id] }

    fileprivate init?(data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["models"] as? [[String: Any]] else { return nil }
        prompt = json["prompt"] as? String
        var rows: [String: [String: Any]] = [:]
        rows.reserveCapacity(models.count)
        for row in models {
            guard let id = row["id"] as? String, rows[id] == nil else { continue }
            // The first row with an ID wins, even when it is invalid: a later duplicate must not silently pick other weights.
            rows[id] = row
        }
        self.rows = rows
    }
}

/// Keeps the decoded catalog for the last file it read. A file that is missing, not a regular file (a FIFO would
/// block a plain open), too large, or changed while it was read gives nil, and the cached snapshot is dropped.
private final class CleanupCatalogCache: @unchecked Sendable {
    private struct Entry {
        let path: String
        let fingerprint: [Int]
        let value: CleanupModelCatalog?
    }

    private let lock = NSLock()
    private var entry: Entry?

    func load(from url: URL) -> CleanupModelCatalog? {
        guard url.isFileURL else { return nil }
        lock.lock()
        defer { lock.unlock() }
        let path = url.standardizedFileURL.path
        // O_NONBLOCK: a named pipe at this path must not wait for a writer.
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else {
            entry = nil
            return nil
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              UInt32(info.st_mode) & UInt32(S_IFMT) == UInt32(S_IFREG),
              info.st_size >= 0, info.st_size <= Int64(CleanupModelCatalog.maximumBytes) else {
            entry = nil
            return nil
        }
        let fingerprint = [Int(truncatingIfNeeded: info.st_dev), Int(truncatingIfNeeded: info.st_ino),
                           Int(truncatingIfNeeded: info.st_size),
                           Int(info.st_mtimespec.tv_sec), Int(info.st_mtimespec.tv_nsec),
                           Int(info.st_ctimespec.tv_sec), Int(info.st_ctimespec.tv_nsec)]
        if let entry, entry.path == path, entry.fingerprint == fingerprint {
            return entry.value
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        guard let data = try? handle.read(upToCount: CleanupModelCatalog.maximumBytes + 1),
              data.count <= CleanupModelCatalog.maximumBytes,
              Int64(data.count) == info.st_size else {
            entry = nil
            return nil
        }
        let value = CleanupModelCatalog(data: data)
        entry = Entry(path: path, fingerprint: fingerprint, value: value)
        return value
    }
}

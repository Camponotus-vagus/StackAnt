import Darwin
import Foundation

/// Temp directories named `stackant_*` under the system temp dir, removed on demand,
/// at process exit, and (for leftovers of a crash or SIGKILL) by `sweepStale`.
public final class TempWorkspace: @unchecked Sendable {
    public static let prefix = "stackant_"

    /// Process-wide instance; registers an atexit cleanup on first use.
    public static let shared: TempWorkspace = {
        let ws = TempWorkspace()
        atexit { TempWorkspace.shared.cleanupAll() }
        return ws
    }()

    private let lock = NSLock()
    private var tracked: [URL] = []
    private let root: URL

    public init(root: URL = FileManager.default.temporaryDirectory) { self.root = root }

    public func makeDirectory(prefix: String = TempWorkspace.prefix) throws -> URL {
        var template = Array(root.appendingPathComponent("\(prefix)XXXXXX").path.utf8CString)
        guard mkdtemp(&template) != nil else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "mkdtemp failed: \(String(cString: strerror(errno)))"])
        }
        let url = URL(fileURLWithPath: String(decoding: template.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self), isDirectory: true)
        lock.lock(); tracked.append(url); lock.unlock()
        return url
    }

    /// Deletes one directory now (the batch cleans up after each video to bound disk use).
    public func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        lock.lock(); tracked.removeAll { $0.standardizedFileURL == url.standardizedFileURL }; lock.unlock()
    }

    public func cleanupAll() {
        lock.lock()
        let dirs = tracked
        tracked = []
        lock.unlock()
        for d in dirs { try? FileManager.default.removeItem(at: d) }
    }

    public var trackedDirectories: [URL] {
        lock.lock(); defer { lock.unlock() }
        return tracked
    }

    /// Deletes untracked `stackant_*` directories older than `maxAgeHours`, owned by the
    /// current user and not symlinks (the temp dir may be shared). Returns the count removed.
    @discardableResult
    public func sweepStale(maxAgeHours: Double = 24, root override: URL? = nil) -> Int {
        let base = override ?? root
        let cutoff = Date().addingTimeInterval(-maxAgeHours * 3600)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: base.path) else { return 0 }
        let current = Set(trackedDirectories.map { $0.standardizedFileURL.path })
        var removed = 0
        for name in names where name.hasPrefix(Self.prefix) {
            let url = base.appendingPathComponent(name)
            var st = stat()
            guard lstat(url.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR,
                  st.st_uid == getuid(),
                  !current.contains(url.standardizedFileURL.path),
                  Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)) <= cutoff
            else { continue }
            try? FileManager.default.removeItem(at: url)
            if !FileManager.default.fileExists(atPath: url.path) { removed += 1 }
        }
        return removed
    }
}

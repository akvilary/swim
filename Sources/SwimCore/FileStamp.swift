import Foundation

/// Disk-file fingerprint: what vim remembers per buffer (mtime + size;
/// vim also tracks mode, which swim doesn't need — it serves vim's
/// readonly detection, not freshness). A cheap PRE-filter for "the
/// file changed" — the final arbiter is the content comparison in
/// `BufferManager.reload`, so a false positive (a bare `touch`) is
/// harmless: the file is re-read, found equal, and only the stamp
/// moves.
///
/// THE one stamping implementation — the editor's tabs
/// (`BufferManager`), the preview (`PreviewWindow`) and the search
/// session (`SearchResultsWindow`) all fingerprint through `of(_:)`,
/// so the resolution policy ("stamp the file the path RESOLVES to,
/// not the link the path names") cannot drift between the path that
/// found a file's content and the path that re-checks it. The
/// per-site nil-policies differ on purpose and stay at their sites:
/// the editor skips its changed-on-disk guard on an unstattable file
/// (":w" then recreates it — vim semantics); the preview and the
/// search treat unstattable as changed (a deleted file's ghost must
/// not linger) — that second policy is `changed(onDisk:since:)`,
/// shared once.
public struct FileStamp: Equatable, Sendable {
    public var mtime: TimeInterval
    public var size: Int

    public init(mtime: TimeInterval, size: Int) {
        self.mtime = mtime
        self.size = size
    }

    /// The fingerprint of the file a path denotes, or nil when it
    /// cannot be stated (missing/unreadable). Resolves through
    /// `PathResolver` first — the stamp must track the same inode the
    /// content reads follow: a symlink's own mtime/size (what a bare
    /// `attributesOfItem` reports — probed) is a different file's
    /// story than the one the editor displays.
    public static func of(_ path: String) -> FileStamp? {
        let real = PathResolver.real(path)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: real),
              let date = attrs[.modificationDate] as? Date,
              let size = attrs[.size] as? NSNumber else { return nil }
        return FileStamp(mtime: date.timeIntervalSince1970, size: size.intValue)
    }

    /// The preview/search freshness policy: an unstattable file is
    /// changed (deleted files must fall out of the view), otherwise
    /// the size+mtime pre-filter — same best-effort class as every
    /// mtime scheme (a same-second, same-size edit is invisible
    /// without a watcher, which this app deliberately does not run).
    public static func changed(onDisk path: String, since stamp: FileStamp) -> Bool {
        guard let current = of(path) else { return true }
        return current != stamp
    }
}

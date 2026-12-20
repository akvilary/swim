/// Pure parser behind the one consumer of `git diff --numstat -z` —
/// the decorations stage (`GitDecorations.read`): walks the
/// NUL-terminated `added\tdeleted\tpath` records and collects the two
/// counts and the (repo-root-relative) path. For a rename, git leaves
/// the path empty and appends the old and the new names as the next
/// two fields; the entry carries the NEW name — the file's way forward,
/// the one the worktree and the figures describe. Pure and
/// side-effect-free so it is unit-testable in isolation
/// (Tests/SwimCoreTests/NumstatTests.swift).
///
/// Why `-z`: without it git quotes every path with "unusual" bytes —
/// a non-ASCII one, always — as a C string of octal escapes, and the
/// record then never names the file it describes. With it the paths
/// come raw, whatever they hold; a tab inside a name stays in the path,
/// for only the first two tabs of a record separate the fields.
public enum Numstat {
    public struct Entry: Equatable, Sendable {
        public let added: Int
        public let deleted: Int
        /// Repo-root-relative path, raw. A binary file counts `-` on
        /// both sides — nothing to count, and nothing is.
        public let path: String
    }

    public static func parse(_ output: String) -> [Entry] {
        var entries: [Entry] = []
        var fields = output.split(separator: "\0", omittingEmptySubsequences: false).makeIterator()
        while let field = fields.next() {
            // "added\tdeleted\tpath" — a field without the two tabs is
            // no record: the empty one after the last NUL, a stray line.
            let cols = field.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard cols.count == 3 else { continue }
            var path = cols[2]
            if path.isEmpty {
                // A rename: "\0old\0new" follows the empty path.
                _ = fields.next()
                path = fields.next() ?? ""
            }
            entries.append(Entry(added: Int(cols[0]) ?? 0, deleted: Int(cols[1]) ?? 0, path: String(path)))
        }
        return entries
    }
}

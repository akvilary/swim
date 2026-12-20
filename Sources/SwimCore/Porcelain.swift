/// Pure parser behind every consumer of `git status --porcelain -z`:
/// walks the NUL-separated `XY <path>` entries and collects the status
/// pair, the (repo-root-relative) path and — for rename/copy entries —
/// the original path that git appends as the next NUL field. Pure and
/// side-effect-free so it is unit-testable in isolation
/// (Tests/SwimCoreTests/PorcelainTests.swift); both the git panel's
/// status list and the Application's decoration fetch go through it, so
/// the subtle orig-field consumption lives exactly once.
public enum Porcelain {
    public struct Entry: Equatable {
        /// Index-tree status (first column) and worktree status (second).
        public let x: Character
        public let y: Character
        /// Repo-root-relative path, raw (unquoted, unescaped — `-z`).
        public let path: String
        /// Original path of a staged rename/copy (`R`/`C` in X), nil
        /// otherwise. Consume-only for other shapes: the field exists
        /// so the NEXT entry is not misparsed, the value is kept for
        /// the panel's rename discard/unstage.
        public let origPath: String?

        /// Display class of the entry (see `GitChangeClass.classify`).
        public var changeClass: GitChangeClass? {
            GitChangeClass.classify(x: x, y: y)
        }
    }

    public static func parse(_ output: String) -> [Entry] {
        var entries: [Entry] = []
        var fields = output.split(separator: "\0", omittingEmptySubsequences: true).makeIterator()
        while let field = fields.next() {
            // "XY <path>" — anything shorter is not an entry.
            guard field.count >= 3 else { continue }
            let x = field[field.startIndex]
            let y = field[field.index(after: field.startIndex)]
            let path = String(field.dropFirst(3))
            var origPath: String? = nil
            if x == "R" || x == "C" || y == "R" {
                origPath = fields.next().map(String.init)
            }
            entries.append(Entry(x: x, y: y, path: path, origPath: origPath))
        }
        return entries
    }
}

/// The three user-facing classes of a changed file, used for the git
/// coloring (explorer names, editor gutter) — and, folded up
/// (`foldedIntoDirectories`), of the directory holding the file:
/// `added` — untracked (`??`) only, green; `staged` — every change sits
/// in the index (a staged add `A` included — it is staged, the same
/// color as the panel's A); `unstaged` — at least one working-tree
/// change. Precedence: ANY worktree column change outranks the index
/// (orange) — the unstaged edit is the state the user would save next.
/// Nil for shapes with nothing to color.
public enum GitChangeClass: Equatable, Sendable, Comparable {
    case added
    case staged
    case unstaged

    public static func classify(x: Character, y: Character) -> GitChangeClass? {
        if x == "?" && y == "?" { return .added }
        if y != " " && y != "?" { return .unstaged }
        if x != " " { return .staged }
        return nil
    }

    /// The order of the classes when several meet below ONE directory
    /// — the order the explorer colors a directory's name by (see
    /// `foldedIntoDirectories`): `unstaged` the strongest, then
    /// `added`, then `staged`. The first step is `classify`'s own law
    /// said of a set of files — a worktree change outranks the index —
    /// and the second is the one meeting `classify` never sees: a new
    /// file beside a staged one. A file is either untracked or staged;
    /// a directory holds both, and takes the green — "staged" is what a
    /// directory is only when EVERY change under it sits in the index.
    private var strength: Int {
        switch self {
        case .staged: return 1
        case .added: return 2
        case .unstaged: return 3
        }
    }

    public static func < (lhs: GitChangeClass, rhs: GitChangeClass) -> Bool {
        lhs.strength < rhs.strength
    }

    /// The marks of the changed files, plus the mark of every directory
    /// below `root` on their way down: a directory's class is the
    /// strongest among its own entry (git names a directory itself for
    /// a changed submodule) and every mark under it. So a collapsed,
    /// never-listed directory shows that something changed inside — the
    /// tree is never walked for it, a stub has no children; the PATHS
    /// are. Only directories strictly below `root` are added: they are
    /// the tree's rows, the root itself is none. The check, the cut and
    /// the join are `TreePath`'s conventions — the ones the nodes are
    /// keyed by, so a directory's mark and its node cannot disagree.
    public static func foldedIntoDirectories(
        _ marks: [String: GitChangeClass],
        below root: String
    ) -> [String: GitChangeClass] {
        var directories: [String: GitChangeClass] = [:]
        for (path, cls) in marks {
            // A file directly in the root has one component below it
            // and no directory to mark (and none at all would make a
            // range from 1 to 0 — a trap).
            guard let components = TreePath.remainder(of: path, under: root),
                  components.count > 1 else { continue }
            for end in 1..<components.count {
                let directory = TreePath.join(root, components[..<end].joined(separator: "/"))
                directories[directory] = max(directories[directory] ?? cls, cls)
            }
        }
        return marks.merging(directories) { max($0, $1) }
    }
}

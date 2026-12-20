import SystemPackage

/// The tree's STRING path-key conventions — one home for the tiny
/// conventions the file-tree domain (FileTree/SearchTree + the two
/// tree windows) keys its nodes, expansions and reveal walks by.
/// Five pure functions, no Foundation, no state.
///
/// The tree spells a path as a `String` — node paths, the expansion
/// sets, the git marks and the LSP uris are all keyed by them — and
/// this is the ONE place a path becomes Swift System's `FilePath` and
/// back. `FilePath` owns the arithmetic: the root, the separators,
/// the comparison and the cut by whole components (it never touches
/// the disk); the functions below only name the conventions over it.
///
/// `remainder` is THE rule — what lies strictly below a directory —
/// and the other two readers derive from it: a path is below another
/// when it has a remainder, and a subpath is that remainder as a path.
///
/// Why NOT Foundation's normalizers, deliberately:
/// - `NSString.standardizingPath` / `resolvingSymlinksInPath` resolve
///   symlinks — the tree lives in the STARTING DIRECTORY's symlink
///   view while the git name-marks are keyed in the repo-root-resolved
///   coordinate system, and the two sides are already reconciled by
///   doctrine (see the explorer's marks section in ARCHITECTURE.md);
///   auto-resolving here would double-resolve and silently part the
///   keys from the marks.
/// - `URL` round-trips percent-encode: `URL.path` decodes `%XX`, and
///   string keys built through NSString vs URL.path would part for
///   any exotic name (spaces, Cyrillic — the cases SearchTreeTests
///   pins).
/// - There is nothing to resolve: tree paths are CONSTRUCTED from
///   directory listings (clean components, no `.`/`..`), and the only
///   user-typed paths (the explorer's create/delete/rename) are
///   REJECTED by policy when unsafe — an error, never a rewrite.
///
/// Side-effect-free; tested in Tests/SwimCoreTests/TreePathTests.swift.
public enum TreePath {

    /// "<parent>/<component>" without doubling the slash at the
    /// filesystem root: `join("/", "a")` → `"/a"`, `join("/repo/",
    /// "src")` → `"/repo/src"`.
    public static func join(_ parent: String, _ component: String) -> String {
        FilePath(parent).appending(component).string
    }

    /// A chain base: trailing slashes off (`"/repo//"` → `"/repo"`),
    /// the filesystem root `"/"` itself intact, an empty string
    /// passes through.
    public static func normalizedRoot(_ root: String) -> String {
        FilePath(root).string
    }

    /// THE rule: the components of `path` strictly below `parent`;
    /// nil when `path` is not a descendant — equality is not, a
    /// sibling sharing a name prefix (`/a` vs `/ab`) is not, a longer
    /// `parent` is not, an empty parent is nobody's, and neither is a
    /// root the other does not have. A trailing slash on either side
    /// is tolerated: separators are normalized before anything is
    /// compared.
    ///
    /// Two spellings of one name are one path. The model keys by
    /// `String`, whose equality is canonical — an NFC and an NFD
    /// spelling of the same name are one key everywhere — so they must
    /// meet here too. `FilePath` compares bytes: the prefix is first
    /// asked of it, nothing allocated while both sides are spelled
    /// alike (in a tree built from listings, always), and only when the
    /// bytes disagree, of the components as `String`s. The count of
    /// the parent's components is the cut either way — it does not
    /// depend on a spelling.
    public static func remainder(of path: String, under parent: String) -> [String]? {
        let path = FilePath(path), parent = FilePath(parent)
        guard !parent.isEmpty, path.root == parent.root,
              path.components.count > parent.components.count else { return nil }
        guard path.starts(with: parent)
            || path.components.map(\.string).starts(with: parent.components.map(\.string)) else { return nil }
        return path.components.dropFirst(parent.components.count).map(\.string)
    }

    /// Strictly below `parent` — there is a remainder (see THE rule).
    public static func isDescendant(_ path: String, of parent: String) -> Bool {
        remainder(of: path, under: parent) != nil
    }

    /// The path of `path` strictly below `parent`, as a path —
    /// `remainder` joined back: `subpath(of: "/repo/s/d/f", under:
    /// "/repo")` → `"s/d/f"`; nil outside. What git and the tree hand
    /// each other: an entry's path below the tree's root, a file's
    /// below the repository's. Relative paths work the same way —
    /// git's are.
    public static func subpath(of path: String, under parent: String) -> String? {
        remainder(of: path, under: parent)?.joined(separator: "/")
    }
}

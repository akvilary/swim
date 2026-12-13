import Foundation
#if canImport(Glibc)
@preconcurrency import Glibc
#else
@preconcurrency import Darwin
#endif

/// Physical path resolution — THE one authority for "the file a path
/// actually denotes". The stamper (`FileStamp.of`), the writer
/// (`FileWriter`, App target — it renames its temp over `real(path)`)
/// and the path-kind query (`isDirectory`) pass their paths through
/// here; the reader (`Data(contentsOf:)`, which follows symlinks) does
/// not call it — it reads the normalized string and lets the kernel do
/// the resolving. Two spellings of one file, so the invariant "stamp
/// path == read path == write path" holds by construction: a bare
/// `attributesOfItem` lstats the TERMINAL symlink (probed: it reports
/// the link's own size/mtime), which would make every fingerprint
/// track a different inode than the content read.
///
/// This is the PHYSICAL resolution domain — deliberately the mirror
/// image of `TreePath`, which refuses Foundation's normalizers on
/// principle for its tree-coordinate strings. A path handed to the
/// disk goes through here; a coordinate in a tree never does.
public enum PathResolver {

    /// The physical file a path denotes: every symlink in the chain
    /// resolved, so the stamper and the writer address the same inode
    /// the reader reaches through the kernel (the reader itself does
    /// not come through here — see the type comment). A DANGLING
    /// terminal link resolves to its target (vim semantics — a write
    /// creates the target, the link survives); Foundation's
    /// `resolvingSymlinksInPath` alone leaves a dangling leaf unresolved
    /// (probed — and a symlinked parent unresolved too), which a
    /// rename-based writer would turn into "replace the link with a
    /// regular file".
    public static func real(_ path: String) -> String {
        // The empty path denotes nothing — the untitled sentinel, never
        // the filesystem's root or, worse, the CURRENT DIRECTORY that
        // URL(fileURLWithPath:) would produce for "" (probed: it
        // yields the cwd — a directory).
        guard !path.isEmpty else { return path }
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        // A difference means the whole chain (terminal symlink
        // included) resolved. Equality leaves two possibilities: a
        // plain path, or a dangling link Foundation gave up on.
        if resolved != path { return resolved }
        guard isSymbolicLink(path) else { return path }
        return resolveDanglingLink(path)
    }

    /// Whether the path denotes a directory — read the way an OPEN
    /// reads it, through `real`. Callers pass session-resolved targets
    /// with `~` already expanded: `real` would expand a raw `~/…` to
    /// the REAL uid's passwd home (probed) — /root under elevation —
    /// so the buffer entry expands it through the session home first.
    /// The empty path is never a directory.
    public static func isDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: real(path), isDirectory: &isDir) && isDir.boolValue
    }

    /// Whether the path denotes a regular file — the gate in front of
    /// every read by path (`FileReader`). Asked the way an OPEN reads,
    /// with one `stat`: through symlinks, and cheap enough for a scan
    /// that asks it of every file of a tree. What is not a regular file
    /// is refused before it is opened — a FIFO can park the open for
    /// good, a directory and a device are no document.
    public static func isRegularFile(_ path: String) -> Bool {
        var info = stat()
        guard stat(path, &info) == 0 else { return false }
        return info.st_mode & S_IFMT == S_IFREG
    }

    /// The IDENTITY of a path as the buffer layer spells it: relative
    /// paths resolved against the CWD, `..`/`.` collapsed, so that tab
    /// dedup and LSP uri matching are stable. The collapse is
    /// Foundation's (`standardizedFileURL`), NOT purely lexical (probed):
    /// `<dirlink>/..` yields the PHYSICAL sibling when that file exists
    /// and the lexical one otherwise — defined by the spelling and the
    /// disk state, possibly by the toolchain. Coherent regardless: the
    /// tab's identity, its content read, its stamp and its save all
    /// derive from this one string. `real` it is not: this spelling may
    /// still contain symlinks. Callable from any thread (the git-stats
    /// task normalizes on its own); like Foundation's own standardization
    /// it reads the disk — see `underExistingAncestor`.
    public static func normalize(_ path: String) -> String {
        guard !path.isEmpty else { return path }
        return underExistingAncestor(URL(fileURLWithPath: path).standardizedFileURL.path)
    }

    /// Foundation standardizes a path only as far as the WHOLE of it
    /// exists. On a Mac an existing file under `/private/tmp` is spelled
    /// `/tmp/…`, and the same path before it is written is left as is:
    /// the identity of a new file flipped the moment `:w` created it,
    /// and every string comparison of a path against the tree — the
    /// explorer's relist of a saved file, its reveal of an opened one —
    /// missed (probed on a Mac). So the part that exists decides the
    /// spelling: the nearest existing ancestor is standardized and the
    /// missing tail is appended to it unchanged — the spelling the path
    /// keeps once it exists. Where Foundation resolves nothing (Linux),
    /// or the whole path exists already, this is the identity itself.
    private static func underExistingAncestor(_ path: String) -> String {
        var tail: [String] = []
        var candidate = path
        while true {
            let parent = (candidate as NSString).deletingLastPathComponent
            let leaf = (candidate as NSString).lastPathComponent
            guard !leaf.isEmpty, parent != candidate else { return path }    // the root itself
            if FileManager.default.fileExists(atPath: parent) {
                let resolved = URL(fileURLWithPath: parent).standardizedFileURL.path
                return resolved == parent ? path : resolved + "/" + ([leaf] + tail).joined(separator: "/")
            }
            tail.insert(leaf, at: 0)
            candidate = parent
        }
    }

    /// lstat of the final component — the same call shape
    /// `attributesOfItem` uses, kept private to this decision.
    private static func isSymbolicLink(_ path: String) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let type = attrs[.type] as? FileAttributeType else { return false }
        return type == .typeSymbolicLink
    }

    /// A symlink whose chain bottoms out in a nonexistent file
    /// (Foundation resolved nothing). The recipe the probed gaps
    /// force: resolve the link's PARENT separately (Foundation leaves
    /// a symlinked parent unresolved when the leaf dangles), read the
    /// raw link target (`destinationOfSymbolicLink` returns relative
    /// targets verbatim — join them against that resolved parent),
    /// and follow the chain — the target may itself be another
    /// dangling link.
    private static func resolveDanglingLink(_ link: String) -> String {
        var current = link
        // Bounded — deliberately tighter than the kernel's ELOOP
        // (40): a cycle or a pathological chain terminates here; a
        // too-deep dangling chain returns a link path, which the
        // writer then refuses as non-regular — fails safe.
        for _ in 0..<16 {
            let parent = (current as NSString).deletingLastPathComponent
            guard !parent.isEmpty,
                  let raw = try? FileManager.default.destinationOfSymbolicLink(atPath: current) else {
                return current
            }
            // Standardize the joined target (BOTH branches — an
            // absolute raw target gets the same hygiene): ".." and
            // redundant components must not leave lexically-dirty
            // paths in the staged temp's directory or error messages
            // (the OS would resolve them consistently anyway —
            // hygiene, not correctness).
            let joined = raw.hasPrefix("/") ? raw : real(parent) + "/" + raw
            let target = URL(fileURLWithPath: joined).standardizedFileURL.path
            // An existing symlink here would have resolved in
            // `real(_:)`'s first step; reaching this branch with a
            // symlink means another dangling hop.
            if isSymbolicLink(target) {
                current = target
                continue
            }
            return target
        }
        return current
    }
}

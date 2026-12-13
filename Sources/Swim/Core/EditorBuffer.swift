import SwimCore
import Foundation

/// Line-level git status of one file, computed in the background by the
/// Application (`git diff --unified=0` against the index and `--cached`
/// against HEAD): `unstaged` — lines changed in the working tree
/// (orange numbers), `staged` — lines changed in the index only
/// (stagedColor; a staged add covers the whole file), `isNewFile` — the
/// file is untracked (`??`), so every line counts as added (green).
/// Indices are 0-based, of the on-disk content the diff was computed
/// against.
struct GitLineStatus {
    var isNewFile = false
    var staged: Set<Int> = []
    var unstaged: Set<Int> = []
}

// Disk-file fingerprint: mtime + size of the file a path RESOLVES to —
// SwimCore's FileStamp is the ONE stamping implementation for the
// editor's tabs, the preview and the search session; the per-consumer
// nil-policies stay at their sites (see FileStamp's docs).

/// Per-file editor state. One tab == one EditorBuffer.
@MainActor
final class EditorBuffer {
    let buffer: PieceTable
    let filePath: String?
    var modified: Bool = false

    /// Whether an LSP didOpen has been sent for this document (once per
    /// buffer lifetime — Application sets it when the frame is queued; a
    /// file closed and reopened is a NEW buffer and reopens its session).
    /// Makes the activeFileChanged funnel idempotent: switching back to a
    /// tab does not re-didOpen its already-open document.
    var lspOpened = false
    var mode: WindowMode = .normal
    var cursorLine: Int = 0
    var cursorCol: Int = 0
    /// Sticky desired column in DISPLAY CELLS (vim curswant): survives
    /// vertical moves across shorter lines and mode switches; each
    /// vertical move resolves it into a grapheme via
    /// charIndex(atDisplayCol:) — the per-line tab layout cannot shift
    /// the wanted screen column. In visual-block the same value IS the
    /// cursor corner (visualBlockCol), so Ctrl+V → v → Ctrl+V keeps the
    /// virtual column exactly, mid-tab included.
    var desiredCol: Int = 0
    var scrollX: Int = 0
    var scrollY: Int = 0
    var visualStartLine: Int = 0
    var visualStartCol: Int = 0
    /// Virtual visual-block column (display cells, see
    /// SwimCore/VisualBlock): the cursor's right/left corner, NOT clamped
    /// to the line length — only in `.visualBlock`; outside it it is dead
    /// and is re-initialized on the next entry.
    var visualBlockCol: Int = 0
    /// The per-tab undo/redo history — one EditOperation (a logged
    /// command) per entry; see SwimCore/EditOperation.
    var undoStack: [EditOperation] = []
    var redoStack: [EditOperation] = []
    var lspPendingChanges: [LSPTextChange] = []
    var semanticTokens: [SemanticToken] = []
    var diagnostics: [LSPDiagnostic] = []
    var markdownCache = MarkdownTokenizer.Cache()
    /// State of multi-line strings before each line; built lazily for the
    /// visible viewport, truncated from the edited line onward (the edit's
    /// own line — NOT the cursor line: undo/redo can edit far from it).
    var mlStringStates: [SyntaxTokenizer.MultilineStringState] = []
    /// File fingerprint (mtime+size) as of the last load/save — the
    /// external-change sweep compares against it to detect disk rewrites
    /// (a git pull merge, a command run in the embedded terminal, an
    /// external agent — see ADR 0001). Nil = unknown: the file could not
    /// be stated at open, OR it was never read (makeTab stamps only
    /// content actually read — a stat-able path whose read failed keeps
    /// no stamp). The pre-write guard (`EditorWindow.write`)
    /// reads it too: nil ON DISK skips the guard, so `:w` recreates a
    /// deleted file (vim semantics), while a nil stamp under a stat-able
    /// disk ASKS — never a silent overwrite of a file the buffer never
    /// held. A write takes the stamp anew (the `fileStamp` of a saved
    /// tab is the file as just written, so the external-change sweep
    /// never flags swim's own save).
    var fileStamp: FileStamp? = nil
    /// Line-level git status for the gutter number coloring (nil — not
    /// fetched / not in a repository). Stored per tab so it survives tab
    /// switches; refreshed by the background fetch each time the file is
    /// saved, opened or the worktree changes through the git panel.
    var gitStatus: GitLineStatus?

    init(buffer: PieceTable, filePath: String? = nil) {
        self.buffer = buffer
        self.filePath = filePath
    }

    /// The untitled sentinel — a fresh empty buffer with no path. ONE
    /// constructor: the manager's startup tab, the `[No Name]` the last
    /// close leaves behind and the entry's `""` target are the same thing.
    static func untitled() -> EditorBuffer {
        EditorBuffer(buffer: PieceTable(text: ""))
    }

    var displayName: String {
        guard let path = filePath else { return "[No Name]" }
        return (path as NSString).lastPathComponent
    }
}

@MainActor
final class BufferManager {
    private(set) var buffers: [EditorBuffer] = []
    private(set) var activeIndex: Int = 0

    var active: EditorBuffer { buffers[activeIndex] }
    var count: Int { buffers.count }
    /// `:qa` guard — true when any tab has unsaved changes.
    var anyModified: Bool { buffers.contains { $0.modified } }

    init() {
        buffers.append(EditorBuffer.untitled())
    }

    /// The tab already showing a NORMALIZED path — the one-tab-per-file
    /// lookup every by-path operation goes through (open, replace,
    /// reload, the keyed access below).
    private func tabIndex(forNormalized normalized: String) -> Int? {
        buffers.firstIndex { $0.filePath == normalized }
    }

    func buffer(forNormalizedPath path: String) -> EditorBuffer? {
        tabIndex(forNormalized: path).map { buffers[$0] }
    }

    /// The failure of a buffer entry: the path denotes a directory —
    /// never a buffer. The message is vim's E502 text without the
    /// code (the repo's convention for vim-shaped errors), composed
    /// once; the path is shown AS TYPED.
    enum OpenError: Error, Equatable {
        case isDirectory(String)

        var message: String {
            switch self {
            case .isDirectory(let path):
                return "\"\(path)\" is a directory"
            }
        }
    }

    /// The ONE way a user-typed path becomes a buffer target: a
    /// leading `~` resolves against the SESSION home (`UserHome` —
    /// under elevation the invoking user's, the same `~` the
    /// terminal's `cd` means; never against the real uid's passwd
    /// entry the way Foundation's own expansion inside
    /// `URL(fileURLWithPath:)` would — the hidden eleventh tilde
    /// site), and a directory is refused. The returned target is the
    /// tab's ONLY input — its identity is derived from it and nothing
    /// is read from any other path.
    private static func entryPath(_ path: String, home: String) throws(OpenError) -> String {
        let target = UserHome.expandTilde(path, home: home)
        if PathResolver.isDirectory(target) {
            throw .isDirectory(path)
        }
        return target
    }

    /// A tab for a RESOLVED target. Its identity, its content read and
    /// its stamp all address the SAME path — the normalized identity —
    /// so nothing is read from anywhere but the file the tab is named
    /// after (a read of the raw target let a lexical `..` past a
    /// dangling link NAME a real sibling file while reading nothing;
    /// `:w` then truncated it). A stamp is recorded only for content
    /// that was actually read: a failed read of an existing path leaves
    /// it nil — "unknown" — and the pre-write guard ASKS before any
    /// overwrite instead of letting an empty buffer truncate the file.
    /// The untitled sentinel is an empty buffer with no path, never a
    /// read of "".
    private static func makeTab(target: String) -> EditorBuffer {
        let normalized = PathResolver.normalize(target)
        guard !normalized.isEmpty else { return EditorBuffer.untitled() }
        guard let table = PieceTable.fromFile(normalized) else {
            return EditorBuffer(buffer: PieceTable(text: ""), filePath: normalized)
        }
        let tab = EditorBuffer(buffer: table, filePath: normalized)
        tab.fileStamp = FileStamp.of(normalized)
        return tab
    }

    /// Opens a file in a new tab, or switches to the existing tab when the file
    /// is already open. The pristine `[No Name]` buffer created at startup is
    /// replaced by the first opened file instead of piling up as a tab.
    /// Returns the buffer and whether a new tab was created. Refuses a
    /// directory — the ONLY throw.
    @discardableResult
    func open(path: String, home: String = UserHome.path) throws(OpenError) -> (buffer: EditorBuffer, isNew: Bool) {
        let target = try Self.entryPath(path, home: home)
        let normalized = PathResolver.normalize(target)
        if let idx = tabIndex(forNormalized: normalized) {
            activeIndex = idx
            return (buffers[idx], false)
        }
        let tab = Self.makeTab(target: target)
        if buffers.count == 1, let only = buffers.first,
           only.filePath == nil, !only.modified, only.buffer.totalLength == 0 {
            buffers[0] = tab
            activeIndex = 0
        } else {
            buffers.append(tab)
            activeIndex = buffers.count - 1
        }
        return (tab, true)
    }

    /// Reloads the tab for `path` from disk when its buffer is clean —
    /// an external tool (a git discard from the panel) rewrote the file.
    /// The tab keeps its place, mode and clamped cursor/scroll; the undo
    /// history resets (the old content is gone). A modified buffer is
    /// left untouched — unsaved edits outrank the disk — and so is a
    /// file that no longer exists on disk (vim semantics: the in-memory
    /// copy survives, `:w` would recreate it). A rewrite that produced
    /// identical content only refreshes the mtime (no swap — the undo
    /// history must not be reset for nothing). Returns the fresh buffer
    /// when a reload happened, nil otherwise.
    @discardableResult
    func reloadIfClean(path: String) -> EditorBuffer? {
        reload(path: path, force: false)
    }

    /// `:e!`-style forced reload — the [R]eload answer of the
    /// changed-on-disk confirm prompt: the user deliberately discards
    /// their edits. No identical-content guard either: the point is to
    /// reset the modified flag.
    @discardableResult
    func reloadDiscardingEdits(path: String) -> EditorBuffer? {
        reload(path: path, force: true)
    }

    /// Why a forced reload of `path` could not happen — the guard's own
    /// vocabulary, so the prompt never blames the wrong thing: an
    /// unstattable file is gone; a stat-able one that still will not
    /// read (unreadable, a FIFO, a path that became a directory) was
    /// never loaded — a different failure, named so. The edits are kept
    /// in both cases.
    static func reloadFailureMessage(for path: String) -> String {
        FileStamp.of(path) == nil
            ? "File no longer exists on disk — edits kept"
            : "Cannot read the file — edits kept"
    }

    private func reload(path: String, force: Bool) -> EditorBuffer? {
        let normalized = PathResolver.normalize(path)
        guard let idx = tabIndex(forNormalized: normalized) else { return nil }
        let tab = buffers[idx]
        guard force || !tab.modified, let table = PieceTable.fromFile(normalized) else { return nil }
        let newStamp = FileStamp.of(normalized)
        if !force, tab.buffer.getAllText() == table.getAllText() {
            tab.fileStamp = newStamp
            return nil
        }
        let fresh = EditorBuffer(buffer: table, filePath: normalized)
        fresh.fileStamp = newStamp
        fresh.mode = tab.mode
        let lastLine = table.lastLineIndex
        fresh.cursorLine = min(tab.cursorLine, lastLine)
        fresh.cursorCol = min(tab.cursorCol, max(0, table.lineCharLength(line: fresh.cursorLine)))
        fresh.desiredCol = tab.desiredCol
        // The visual selection anchor rides with the mode: a reload in a
        // visual mode must not reset the anchor to the origin (a phantom
        // selection spanning from the file start), it clamps to the new
        // geometry like the cursor does.
        fresh.visualStartLine = min(tab.visualStartLine, lastLine)
        fresh.visualStartCol = min(tab.visualStartCol, max(0, table.lineCharLength(line: fresh.visualStartLine)))
        fresh.visualBlockCol = tab.visualBlockCol
        fresh.scrollY = min(tab.scrollY, lastLine)
        fresh.scrollX = tab.scrollX
        buffers[idx] = fresh
        return fresh
    }

    /// After a command that may have rewritten working files through git
    /// (a pull merge, anything run in the embedded terminal), or on any
    /// arrival trigger (focus events, internal focus landing on the
    /// editor — ADR 0001): reload every clean tab whose file changed on
    /// disk (fingerprint differs). Modified tabs keep the user's edits;
    /// files gone from disk keep their buffers (vim semantics). The
    /// `skipping` tab is exempt: the changed-on-disk write confirm and
    /// the `:s//c` confirm session hold pending byte offsets against
    /// their exact instance — a swap underneath would corrupt them
    /// (non-active tabs reload freely; the skipped tab is caught by the
    /// next trigger after the session ends).
    func reloadChangedOnDisk(skipping: EditorBuffer? = nil) -> [EditorBuffer] {
        var reloaded = [EditorBuffer]()
        // Iterating a copy (Array value semantics): reloadIfClean swaps
        // elements in `buffers` mid-loop safely.
        for tab in buffers where !tab.modified && tab !== skipping {
            guard let path = tab.filePath,
                  let diskStamp = FileStamp.of(path),
                  diskStamp != tab.fileStamp,
                  let fresh = reloadIfClean(path: path) else { continue }
            reloaded.append(fresh)
        }
        return reloaded
    }

    enum CloseResult {
        case closed(EditorBuffer)
        case refusedModified
    }

    /// Closes the active tab. Keeps the invariant of at least one buffer by
    /// refilling with a fresh `[No Name]` when the last tab is closed.
    func closeActive(force: Bool) -> CloseResult {
        if active.modified && !force { return .refusedModified }
        let removed = active
        if buffers.count == 1 {
            buffers[0] = EditorBuffer.untitled()
            activeIndex = 0
        } else {
            buffers.remove(at: activeIndex)
            if activeIndex >= buffers.count { activeIndex = buffers.count - 1 }
        }
        return .closed(removed)
    }

    /// `:e` semantics — replaces the content of the current tab. If the target
    /// file is already open in another tab, switches there instead (preserving
    /// the one-tab-per-file invariant). Returns the discarded buffer, or nil
    /// when a switch/refusal happened. Refuses a directory — the ONLY throw.
    func replaceCurrent(path: String, home: String = UserHome.path) throws(OpenError) -> EditorBuffer? {
        replaceCurrent(target: try Self.entryPath(path, home: home))
    }

    /// Replaces the current tab with a fresh `[No Name]` — the untitled
    /// sentinel is an explicit operation, not a read of "" that happens
    /// to fail (the commit window reuses its editor between messages;
    /// a failure here would leave the PREVIOUS message in place).
    func replaceCurrentWithUntitled() -> EditorBuffer? {
        replaceCurrent(target: "")
    }

    /// The install over a RESOLVED target ("" — the untitled sentinel).
    private func replaceCurrent(target: String) -> EditorBuffer? {
        let normalized = PathResolver.normalize(target)
        if let idx = tabIndex(forNormalized: normalized) {
            activeIndex = idx
            return nil
        }
        let fresh = Self.makeTab(target: target)
        let old = active
        buffers[activeIndex] = fresh
        return old
    }

    /// Makes the tab at `index` the active one — for a caller with a
    /// reason to show it (`:wqa` names a tab that stopped it). The
    /// window's `showTab(at:)` adds what follows an activation.
    func activate(_ index: Int) {
        guard buffers.indices.contains(index) else { return }
        activeIndex = index
    }

    /// `gt` / `gT` — cycle active tab with wrap-around.
    func cycle(_ delta: Int) {
        guard buffers.count > 1 else { return }
        activeIndex = ((activeIndex + delta) % buffers.count + buffers.count) % buffers.count
    }

    /// Closes every tab except the active one and except tabs with unsaved
    /// changes. Returns the closed buffers (callers send LSP didClose) and
    /// how many modified tabs were kept.
    func closeOthers() -> (closed: [EditorBuffer], keptModified: Int) {
        let keep = active
        var closed = [EditorBuffer]()
        var kept = 0
        var remaining = [EditorBuffer]()
        for buf in buffers {
            if buf === keep {
                remaining.append(buf)
            } else if buf.modified {
                kept += 1
                remaining.append(buf)
            } else {
                closed.append(buf)
            }
        }
        guard closed.count > 0 else { return (closed, kept) }
        activeIndex = remaining.firstIndex { $0 === keep } ?? 0
        buffers = remaining
        return (closed, kept)
    }
}

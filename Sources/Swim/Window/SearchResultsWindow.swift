import Foundation
import SwimCore

/// Which question the advanced search wizard's input row is asking.
/// Nil (the Optional) — the plain single-line query the window always
/// had (`i`); a phase — the three-question wizard (`a` / Ctrl+Shift+F):
/// query → file extensions → case sensitivity, Enter advancing, the
/// search running only after the last answer. Internal — not the
/// sibling windows' fileprivate phase enums — so the SwimTests
/// observe the phase progression directly through @testable.
enum SearchInputPhase {
    case query
    case fileExtension
    case caseSensitive
}

/// Project search results: the tree window of the `search` space.
/// Two input shapes share one insert mode: the PLAIN query (type +
/// Enter — the search runs immediately, the window's historical
/// behavior) and the ADVANCED wizard (`a` in menu mode or
/// Ctrl+Shift+F): three questions — query, file extensions (a
/// comma list, empty = all), case sensitivity (y/N) — and only the
/// last answer's Enter starts the search. The input row, its phase
/// hint and the results plate render in the full-width
/// SearchBarWindow — a passive mirror of this window's state (ADR
/// 0004); this window owns the tree and every bit of the logic.
class SearchResultsWindow: Window {
    override var availableModes: [WindowMode] { [.insert, .menu, .command] }

    /// A file's freshness fingerprint — size + modification time
    /// captured when the scan read it. A same-looking stat later means
    /// the file's search data is still current (best-effort, like
    /// every mtime scheme: a same-second, same-size edit is
    /// invisible without a watcher, which this app deliberately
    /// does not run).
    private struct Fingerprint {
        let size: Int
        let mtime: Date
    }

    /// What a background pass delivers: the search root (correctness
    /// never depends on when the mailbox is consumed — polling is
    /// space-local), the full flat result set, and the leaf files'
    /// fingerprints at read time.
    private typealias ScanPayload = (root: String, results: [SearchResult], stats: [String: Fingerprint])

    private(set) var results: [SearchResult] = []
    /// The shared tree-list machinery — one component with the file
    /// explorer (TreeListView.swift): rows, cursor, scroll, horizontal
    /// shift, git name-marks. The tree itself rides in it as a
    /// `FileTreeNode` root built by the pure SwimCore `SearchTree.build`
    /// (filling the nodes' `search` payload): every path component from
    /// the root down to a matched file is a navigable expand/collapse
    /// level — the full chain, not the old single-level "parent dir →
    /// file" grouping.
    private let list = TreeListController()

    /// The full-scan task. The refresh task below shares the payload
    /// type; both are single-slot newest-wins, so a live per-file
    /// refresh and a reopen stat-walk over the same file collapse
    /// into one read.
    private let searchTask = BackgroundTask<ScanPayload>()
    /// Per-file freshness passes: re-read and re-search ONLY the
    /// changed leaf files (never the repository), landing as an
    /// in-place tree rebuild.
    private let refreshTask = BackgroundTask<ScanPayload>()
    /// The leaf files' fingerprints as of their last read — the
    /// side-table the freshness checks walk (the tree nodes stay
    /// read-only core data; this is window-owned scan state).
    private var fileStats: [String: Fingerprint] = [:]
    /// Session state exists — a search completed this app session.
    /// Armed by pollSearch, disarmed by search() (a new query
    /// invalidates the old state; re-armed when its result lands).
    /// Reopening the space with state restores the tree in menu mode;
    /// only the session's first open lands in the query input.
    private(set) var hasSessionState: Bool = false
    /// The last EXECUTED search — query, extension filter and case
    /// flag; what the displayed tree answers to. Set by search();
    /// newest-wins guarantees it matches whatever the mailbox holds,
    /// the same argument that puts the root in the payload. The
    /// refresh re-searches with it, the plate names it.
    private(set) var lastSpec = SearchSpec(query: "")
    var workingDirectory: String = ""
    private(set) var isSearching: Bool = false
    private var spinner = Spinner()
    /// A restore-time refresh is running: the STALE tree is deliberately
    /// not shown (showing it, then rebuilding, would visibly jump the
    /// cursor) — the body stays blank for the moment the refresh takes,
    /// the landing reveals the fresh tree in one frame. The plate is
    /// deliberately untouched (a `refreshing...` state would flicker on
    /// a refresh that takes milliseconds; the count simply updates in
    /// the landing frame). Live refreshes (while the user watches the
    /// tree) do NOT set this — in-place updates are the point there.
    private(set) var isRefreshing: Bool = false
    /// The query-input phase is the window's insert mode; results
    /// navigation is menu mode.
    var inputMode: Bool { mode == .insert }
    private(set) var inputBuffer: String = ""
    private(set) var inputCursorPos: Int = 0
    /// Which question the advanced wizard is asking (nil — the plain
    /// query input). Reset by `enterInput` on EVERY entry into insert
    /// mode and by `restoreMenuView` on every return to the menu, so
    /// a stale wizard phase cannot leak into a plain query or a
    /// closed-then-reopened session.
    private(set) var inputPhase: SearchInputPhase?
    /// The wizard's stored answers — the query survives into phase 2,
    /// the parsed extensions into phase 3. Discarded whole by Esc
    /// (the wizard is strictly forward: no key goes back — a phase's
    /// Backspace on an empty buffer is a no-op edit, not a step
    /// back; the user's deliberate trade against the sibling
    /// windows' per-phase buffers, which exist to RESTORE typing on
    /// cancel).
    private var pendingQuery: String = ""
    private var pendingExts: [String] = []

    /// The input row's prompt — ONE constant per input shape (the
    /// branch picker's and the git log's idiom) so the mirrored
    /// drawing (the full-width SearchBarWindow) and the caret math
    /// can never drift apart. Drawn at the BAR's full width, the
    /// prompts finally have room — the short-prompt compromises of
    /// the narrow panel died with the bar.
    var activePrompt: String {
        switch inputPhase {
        case nil: return " Search: "
        case .query: return " Advanced search: "
        case .fileExtension: return " Extension: "
        case .caseSensitive: return " Case-sensitive (y/n): "
        }
    }

    /// The wizard's phase hint — the bar's row 1 under the question
    /// that NEEDS one: what the answer looks like, what the empty
    /// answer means. The first question (the query) carries none —
    /// it is the search box itself, nothing to explain; the plain
    /// query keeps its clean one-row input, as it always had.
    var phaseHint: String {
        switch inputPhase {
        case nil, .query: return ""
        case .fileExtension: return " (comma-separated; empty = all) "
        case .caseSensitive: return " (n or empty: insensitive) "
        }
    }

    func prepareInput(workingDirectory: String, advanced: Bool = false) {
        self.workingDirectory = workingDirectory
        enterInput(advanced: advanced)
    }

    /// The single input-state reset — every entry into the window's
    /// insert mode funnels here (reopen's first-open branch, the
    /// menu's `i` and `a`): mode, the input shape (nil — plain;
    /// a phase — the wizard's first question), an empty buffer. One
    /// site so a future entry point cannot forget the phase and leak
    /// a stale wizard into a plain query.
    func enterInput(advanced: Bool) {
        mode = .insert
        inputPhase = advanced ? .query : nil
        inputBuffer = ""
        inputCursorPos = 0
        dirty = true
    }

    /// Opening the search space. Honest branches:
    /// - the advanced wizard was requested (Ctrl+Shift+F) → the
    ///   input ALWAYS starts at the wizard's first question — an
    ///   explicit request for a new search outranks session state
    ///   (the old tree stays behind the input for an Esc cancel; no
    ///   editor-query prefill — a wizard answer set is typed whole);
    /// - session state (a completed search this app session) → the
    ///   saved tree returns in MENU mode — query in the plate, cursor
    ///   and expansions where they were — after a freshness walk;
    /// - a scan still in flight → menu mode with the scanning plate;
    ///   the result lands into it when consumed (polling is
    ///   space-local);
    /// - the session's first open → the query input (the editor's last
    ///   `/` query pre-runs, as it always has).
    func reopen(workingDirectory: String, prefillQuery: String?, advanced: Bool = false) {
        self.workingDirectory = workingDirectory
        if advanced {
            prepareInput(workingDirectory: workingDirectory, advanced: true)
        } else if hasSessionState || isSearching {
            restoreMenuView()
        } else {
            prepareInput(workingDirectory: workingDirectory)
            if let q = prefillQuery, !q.isEmpty {
                search(spec: SearchSpec(query: q), in: workingDirectory)
            }
        }
        dirty = true
    }

    /// The insert→menu return — ONE implementation of the menu
    /// restore, shared by `reopen`'s session branch and the insert's
    /// Esc (which ALWAYS comes here — ADR 0003): menu mode, the
    /// wizard's phase dropped (a stale phase must never leak into a
    /// later plain query), the synchronous freshness walk over the
    /// tree's leaves (unchanged files cost microseconds; changed ones
    /// hide the stale tree until one background refresh lands —
    /// showing it and rebuilding a beat later would visibly jump the
    /// cursor), rows ensured, the preview re-bound to the restored
    /// cursor row. While a scan is in flight there is no tree to walk
    /// (search() nils the root — the walk's own root guard turns it
    /// into a no-op) and the scanning plate its result will land into
    /// is the honest view. A never-searched session (the first open's
    /// Esc) lands in the EMPTY menu view — the walk no-ops, the
    /// plate's entry keys lead.
    private func restoreMenuView() {
        mode = .menu
        inputPhase = nil
        if !isSearching {
            isRefreshing = refreshStaleFiles()
        }
        list.ensureRows()
        notifyPreviewUpdate()
    }

    // MARK: - Per-file freshness

    /// The live trigger: a file changed (an editor save, a rewrite the
    /// tab-mtime machinery detected — the Application forwards each
    /// existing event here; no loops, no watchers). An O(1) guard
    /// turns away everything that would be wasted work: the space
    /// must be open (a rebuild nobody watches is idle work — while
    /// closed, freshness is reconstructed at reopen by the stat-walk)
    /// and the file must be a leaf of the current tree; only then ONE
    /// background re-read and re-search of that file — never the
    /// repository.
    func refreshFileIfInSession(_ path: String) {
        guard visible, hasSessionState, !isSearching, fileStats[path] != nil else { return }
        startRefresh(changedPaths: [path])
    }

    /// The reopen walk: stat every leaf of the tree against its scan
    /// fingerprint. Unchanged — nothing runs, the data is current
    /// (the common case, paid in microseconds per file); changed —
    /// one background pass re-reads and re-searches exactly those
    /// files. An unstattable file (deleted) counts as changed: its
    /// re-read fails and its results drop out. Returns whether a
    /// refresh was started (the caller hides the stale tree until it
    /// lands — no visible cursor jump).
    @discardableResult
    private func refreshStaleFiles() -> Bool {
        guard let root = list.root else { return false }
        var changed: [String] = []
        walkLeaves(root) { file in
            if let fp = fileStats[file.path], Self.fileChanged(file.path, since: fp) {
                changed.append(file.path)
            }
        }
        guard !changed.isEmpty else { return false }
        startRefresh(changedPaths: changed)
        return true
    }

    /// Re-reads and re-searches ONLY the changed leaf files with the
    /// session's query, delivering the updated full payload. Their
    /// old results leave the set, the new ones (possibly none — the
    /// file's branch then collapses away in the rebuild, because
    /// SearchTree only materializes directories on paths to matched
    /// files) take their place; fingerprints re-arm at read time.
    /// Bumped by every search() — the freshness epoch. A refresh
    /// captures it at start; its landing drops the payload when a
    /// search has run since: the two tasks hold independent single
    /// slots, and newest-wins works WITHIN a slot, not across — an
    /// in-flight refresh computed from pre-search state must never
    /// clobber the new search's results.
    private var searchGeneration = 0
    private var refreshGenAtStart = 0

    private func startRefresh(changedPaths: [String]) {
        guard let rootPath = list.root?.path, !lastSpec.query.isEmpty else { return }
        refreshGenAtStart = searchGeneration
        let spec = lastSpec
        let oldResults = results
        let oldStats = fileStats
        let changed = Set(changedPaths)
        refreshTask.start {
            var results = oldResults.filter { !changed.contains($0.filePath) }
            var stats = oldStats
            for path in changedPaths {
                if let scan = Self.readAndMatch(path: path, spec: spec) {
                    results.append(contentsOf: scan.matches)
                    // The refresh path fingerprints every READABLE
                    // file — the deliberate asymmetry with the scan
                    // (which records only matched leaves): the walk
                    // needs the fresh stat whatever the file now
                    // contains.
                    stats[path] = scan.fingerprint
                } else {
                    // Unreadable or deleted — the file's results are
                    // gone; its fingerprint must not linger either.
                    stats.removeValue(forKey: path)
                }
            }
            return (root: rootPath, results: results, stats: stats)
        }
    }

    /// ONE implementation of "read the file, match the spec,
    /// fingerprint the read" — the scan and the per-file refresh
    /// closures share it, so the spec's parameters (query, case)
    /// cannot drift between the path that found a file's matches
    /// and the path that re-reads it. Nil — unreadable or deleted;
    /// the two callers own what that means (the scan skips
    /// silently, the refresh drops the file's old results and
    /// fingerprint). Static: both call sites are @Sendable
    /// BackgroundTask closures that must not capture the window.
    private static func readAndMatch(path: String, spec: SearchSpec) -> (matches: [SearchResult], fingerprint: Fingerprint)? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe),
              let content = String(data: data, encoding: .utf8) else { return nil }
        let matches = SearchScan.matches(content: content, filePath: path, spec: spec)
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        return (
            matches,
            Fingerprint(
                size: (attrs?[.size] as? NSNumber)?.intValue ?? data.count,
                mtime: (attrs?[.modificationDate] as? Date) ?? Date())
        )
    }

    /// The refresh landing: an in-place rebuild. The selection is
    /// preserved by its file anchor (see applyPayload) — matches may
    /// have shifted, the cursor stays with its file or clamps. A
    /// payload from before the latest search (the interleaving guard
    /// above) is dropped here — consumed, never applied; either way
    /// the hidden-restore state ends (a superseding search owns the
    /// view with its scanning plate).
    private func pollRefresh() {
        guard let payload = refreshTask.consume() else { return }
        let wasHiddenRestore = isRefreshing
        isRefreshing = false
        guard refreshGenAtStart == searchGeneration else {
            if wasHiddenRestore { dirty = true; delegate?.requestRender() }
            return
        }
        applyPayload(payload, preservingCursor: true)
    }

    /// Size+mtime vs the recorded fingerprint; an unstattable file is
    /// changed (deleted files must fall out of the tree).
    private static func fileChanged(_ path: String, since fp: Fingerprint) -> Bool {
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        guard let size = (attrs?[.size] as? NSNumber)?.intValue,
              let mtime = (attrs?[.modificationDate] as? Date) else { return true }
        return size != fp.size || mtime != fp.mtime
    }

    /// Every file leaf of the tree, in tree order.
    private func walkLeaves(_ dir: FileTreeNode, _ visit: (FileTreeNode) -> Void) {
        for child in dir.children {
            if child.isDirectory { walkLeaves(child, visit) } else { visit(child) }
        }
    }

    /// Installs a scan or refresh payload: the tree is rebuilt from
    /// the flat results (expansions survive by path keys; emptied
    /// branches and files cannot exist in a built tree), the preview
    /// is re-notified, and — for refresh landings — the selection
    /// follows its FILE anchor: the file owning the selected row
    /// (a match line belongs to its file, a branch to itself); the
    /// first row of that file after the rebuild, clamped when the
    /// anchor is gone entirely.
    private func applyPayload(_ payload: ScanPayload, preservingCursor: Bool) {
        let anchor = preservingCursor ? selectedFileAnchor() : nil
        results = payload.results
        fileStats = payload.stats
        list.root = SearchTree.build(results: payload.results, root: payload.root)
        list.ensureRows()
        if let anchor, list.selectFirst(where: { rowOwnerPath($0) == anchor }, visibleCount: treeVisibleCount) {
            // the cursor stays with its file
        } else if preservingCursor {
            // the anchor is gone — clamp onto a real row
            list.select(list.selectedIndex, visibleCount: treeVisibleCount)
        } else {
            // a fresh result set is a fresh navigation session: cursor
            // at the top row, view at the top — self-contained, not
            // relying on the start-of-search reset having survived
            // the scanning window. Nothing auto-expands — the tree
            // lands collapsed; the user opens the nodes they need
            // (Enter/`l` descend to the first child, the explorer's
            // mechanic).
            list.select(0, visibleCount: treeVisibleCount)
        }
        // The rebuilt rows can be narrower than the old view was scrolled
        // for (a refresh dropped the widest matches) — the view snaps to
        // the row the cursor kept, the horizontal counterpart of the
        // vertical ensureVisible above.
        _ = snapRow(at: list.selectedIndex)
        notifyPreviewUpdate()
        dirty = true
        delegate?.requestRender()
    }

    /// The file/branch path that owns the selected row — the anchor a
    /// rebuild tries to keep the cursor with.
    private func selectedFileAnchor() -> String? {
        list.selectedRow.flatMap(rowOwnerPath)
    }

    /// A match row belongs to its file; a branch to itself.
    private func rowOwnerPath(_ row: FileTree.Row) -> String? {
        switch row {
        case .node(let node, _): return node.path
        case .match(let r, _): return r.filePath
        }
    }

    override func update() {
        clear()
        // The input row, the phase hint and the plate render in the
        // full-width search BAR (the passive mirror) — this window
        // owns the tree alone. Both body gates stay: insert hides the
        // tree (nothing to browse while typing), a restore-time
        // refresh hides the STALE tree until the fresh one lands —
        // showing it and rebuilding a beat later would visibly jump
        // the cursor (the plate keeps its last count through the
        // gap; a transient `refreshing` label would flicker on a
        // milliseconds refresh).
        if !inputMode && !isRefreshing {
            drawResults()
        }
    }

    /// The plate's row 0 — the query line naming the executed spec,
    /// rendered by the search bar at full width: the extension filter
    /// when set, and the case flag ALWAYS — `[sensitive]` or
    /// `[insensitive]`, so the plate always tells the register story.
    var plateQueryLine: String {
        lastSpec.query.isEmpty ? " Search " : " Search \"\(lastSpec.query)\"\(specSuffix)"
    }

    /// The plate's row 1 — the scan's spinner while running, else
    /// the count with the entry keys; the never-searched session
    /// (the first open's Esc) shows the keys alone — a count would
    /// lie that a search had run.
    var plateCountLine: String {
        if isSearching {
            return " \(spinner.glyph) scanning "
        }
        if hasSessionState {
            return " \(results.count) matches (i/a: search/advanced) "
        }
        return " (i/a: search/advanced) "
    }

    /// The plate's naming of the executed spec: the extension filter
    /// (each entry with its star, only when one was asked) and the
    /// case flag — always ONE of `[sensitive]`/`[insensitive]`.
    private var specSuffix: String {
        var parts: [String] = []
        if !lastSpec.fileExtensions.isEmpty {
            parts.append(lastSpec.fileExtensions.map { "*.\($0)" }.joined(separator: ","))
        }
        parts.append(lastSpec.caseSensitive ? "[sensitive]" : "[insensitive]")
        return " " + parts.joined(separator: " ")
    }

    private func drawResults() {
        drawTreeListRows(list: list, contentTop: 0, rowCells: resultRowCells(_:isSelected:))
    }

    /// Left/Right: the shared horizontal shift, clamped by the widest
    /// visible row (the row builder is the single width authority).
    private func shift(_ delta: Int) -> Bool {
        list.shiftHorizontally(
            delta, width: width, visibleCount: treeVisibleCount,
            rowWidth: { resultRowCells($0, isSelected: false).count })
    }

    /// The rule-B view snaps after an interaction anchored at a branch
    /// (the shared controller's TreeScroll math — minimum movement
    /// into full visibility, none when already visible).
    private func snapToggle(at index: Int) -> Bool {
        list.snapToggle(
            at: index, width: width, visibleCount: treeVisibleCount,
            rowWidth: { resultRowCells($0, isSelected: false).count })
    }

    private func snapChildren(of index: Int) -> Bool {
        list.snapToChildren(
            ofRow: index, width: width, visibleCount: treeVisibleCount,
            rowWidth: { resultRowCells($0, isSelected: false).count })
    }

    private func snapRow(at index: Int) -> Bool {
        list.snapToRow(
            index, width: width, visibleCount: treeVisibleCount,
            rowWidth: { resultRowCells($0, isSelected: false).count })
    }

    /// One tree row's cells. Node rows go through the shared pipeline
    /// (`Window.fileTreeRowCells` — the explorer's row look: tier
    /// icons, brand colors, git-marked names) plus this tree's own
    /// trailing run — the dim match-count badge; match rows render
    /// the whole WORD containing the match (`MatchWord` — SwimCore,
    /// tested): the match colored inside its word, bounded by
    /// spaces/brackets/quotes/punctuation, clipped by the window
    /// edge. The built cells' count is the row's width — the
    /// authority the horizontal scroll clamps against.
    private func resultRowCells(_ row: FileTree.Row, isSelected: Bool) -> [Cell] {
        let bg = Cell.highlight(isSelected, tint: Theme.bgHighlight, base: Theme.bgDark).bg
        switch row {
        case .node(let node, let depth):
            var cells = Window.fileTreeRowCells(
                node: node,
                depth: depth,
                expanded: list.isExpanded(node),
                selected: isSelected,
                markFg: list.gitMarks[node.path]?.color
            )
            if let count = node.search?.matchCount {
                cells += Self.textCells(" (\(count))", fg: Theme.comment, bg: bg)
            }
            return cells
        case .match(let result, let depth):
            let indent = String(repeating: " ", count: depth * 2)
            let linePrefix = "\(indent)\(result.lineNumber): "
            let chars = Array(result.lineContent)
            let wordSpan = MatchWord.span(
                chars: chars, matchStart: result.matchStart, matchLength: result.matchLength,
                maxCells: max(1, width))
            let matchStart = min(result.matchStart, chars.count)
            let matchEnd = min(matchStart + result.matchLength, chars.count)
            let dim: Color = isSelected ? Theme.fg : Theme.fgDark
            var cells = Self.textCells(linePrefix, fg: Theme.comment, bg: bg)
            if wordSpan.start < matchStart {
                cells += Self.textCells(String(chars[wordSpan.start..<matchStart]), fg: dim, bg: bg)
            }
            cells += Self.textCells(String(chars[matchStart..<matchEnd]), fg: Theme.orange, bg: bg, bold: true)
            if matchEnd < wordSpan.end {
                cells += Self.textCells(String(chars[matchEnd..<wordSpan.end]), fg: dim, bg: bg)
            }
            return cells
        }
    }

    func search(spec: SearchSpec, in directory: String) {
        guard !spec.query.isEmpty else { return }
        workingDirectory = directory
        lastSpec = spec
        // A new query invalidates the session state; pollSearch re-arms
        // the flag when this search's result lands. The epoch bump also
        // invalidates any refresh still in flight (see pollRefresh).
        hasSessionState = false
        searchGeneration += 1
        isRefreshing = false
        results = []
        fileStats = [:]
        list.root = nil
        list.reset()
        isSearching = true
        dirty = true

        let dir = directory
        searchTask.start { [dir, spec] in
            var found = [SearchResult]()
            var stats = [String: Fingerprint]()
            let fm = FileManager.default
            let enumerator = fm.enumerator(atPath: dir)
            let excludedDirs: Set<String> = [".git", "node_modules", ".build", "build", "DerivedData"]
            while let relPath = enumerator?.nextObject() as? String {
                let fullPath = (dir as NSString).appendingPathComponent(relPath)
                var isDir: ObjCBool = false
                _ = fm.fileExists(atPath: fullPath, isDirectory: &isDir)
                if isDir.boolValue {
                    let dirName = (relPath as NSString).lastPathComponent
                    if excludedDirs.contains(dirName) { enumerator?.skipDescendants() }
                    continue
                }
                let ext = (relPath as NSString).pathExtension
                // The extension filter runs BEFORE the file is read —
                // the cheapest possible cut (an untitled file never
                // costs a disk read). Case-insensitive on both sides:
                // the entries were lowercased at parse, the file's own
                // extension is lowercased here — "Swift" finds ".swift".
                if !spec.fileExtensions.isEmpty
                    && !spec.fileExtensions.contains(ext.lowercased()) {
                    continue
                }
                let binaryExts: Set<String> = ["png", "jpg", "jpeg", "gif", "pdf", "zip", "gz", "o", "so", "dylib", "a"]
                if binaryExts.contains(ext) { continue }
                if let scan = Self.readAndMatch(path: fullPath, spec: spec) {
                    let before = found.count
                    found.append(contentsOf: scan.matches)
                    if found.count > before {
                        // Fingerprint the files the session actually
                        // tracks — the matched leaves. The gate stays
                        // HERE on purpose (the refresh path records
                        // every readable file): the scan's stats must
                        // not grow with the whole repository.
                        stats[fullPath] = scan.fingerprint
                    }
                }
            }
            return (root: dir, results: found, stats: stats)
        }
    }

    override func poll() {
        pollSearch()
        pollRefresh()
    }

    func pollSearch() {
        guard let found = searchTask.consume() else { return }
        isSearching = false
        applyPayload(found, preservingCursor: false)
        hasSessionState = true
    }

    /// The insert caret of the query input is owned by the search
    /// BAR (the passive mirror) — it renders the input row at the
    /// full width, so the caret is computed there (this window's
    /// override is gone; while it takes input, the bar's is the only
    /// non-nil cursor in the space).

    override func handleKey(_ key: Key) -> Bool {
        if inputMode {
            return handleInputKey(key)
        }
        switch key {
        case .char("j"), .down:
            if list.move(1, visibleCount: treeVisibleCount) { notifyPreviewUpdate(); dirty = true }
        case .char("k"), .up:
            if list.move(-1, visibleCount: treeVisibleCount) { notifyPreviewUpdate(); dirty = true }
        case .right:
            if shift(list.horizontalStep) { dirty = true }
        case .left:
            if shift(-list.horizontalStep) { dirty = true }
        case .enter: handleActivate()
        case .char("l"), .ctrlRight, .ctrl("l"): handleSelect()
        case .char("h"), .ctrlLeft, .ctrl("h"): handleCollapse()
        case .char("G"):
            if list.jumpToLast(visibleCount: treeVisibleCount) { notifyPreviewUpdate(); dirty = true }
        case .char("g"):
            if list.jumpToFirst(visibleCount: treeVisibleCount) { notifyPreviewUpdate(); dirty = true }
        case .char("i"):
            // `i` — back to the query input, a NEW query from an empty
            // line (the vim insert idiom). The branch picker's `i`
            // keeps its filter; a search query is a fresh search, not
            // a view tweak — the deliberate difference.
            enterInput(advanced: false)
        case .char("a"):
            // `a` — the advanced wizard: query → file extensions →
            // case, the search running only after the last answer
            // (Ctrl+Shift+F lands here too — this key is its
            // protocol-free twin, working in any terminal). The
            // plate's row 1 names both keys.
            enterInput(advanced: true)
        default: return false
        }
        return true
    }

    /// The insert mode's keys — the plain query and the wizard's
    /// phases share the single-line editor (`applyLineEdit`): every
    /// typing key lands here, nothing re-runs while typing, the
    /// phase's Enter advances or submits.
    private func handleInputKey(_ key: Key) -> Bool {
        switch key {
        case .escape:
            // Esc backs out ONE level: insert → menu — ALWAYS, the
            // window never closes from the input (ADR 0003: the
            // picker's and the log's grammar, one law for all three
            // input-surface windows). A never-searched session lands
            // in the EMPTY menu view — the plate's keys lead — so the
            // first open's input is no dead end for reaching the
            // wizard where the terminal claims Ctrl+Shift+F for
            // itself (Ghostty): Esc, then `a`. The typed draft is
            // discarded either way.
            restoreMenuView()
            dirty = true
            return true
        case .enter:
            return handleInputEnter()
        default:
            // The shared single-line editor (see Window.applyLineEdit):
            // every typing key lands here. Nothing re-runs while typing
            // — the search starts on Enter alone; edits only repaint.
            if Self.applyLineEdit(key, text: &inputBuffer, cursor: &inputCursorPos) != .notEditing {
                dirty = true
            }
        }
        return true
    }

    /// Enter in the input — the plain flow's immediate search, or the
    /// wizard's advance/submit.
    private func handleInputEnter() -> Bool {
        switch inputPhase {
        case nil:
            // The plain flow: the query runs the search immediately —
            // the behavior the window always had. An empty query has
            // nothing to search — the input stays.
            guard !inputBuffer.isEmpty else { return true }
            submitSpec(SearchSpec(query: inputBuffer))
        case .query:
            // The wizard's first question: an empty query has nothing
            // to search — the phase stays (the plain flow's guard).
            guard !inputBuffer.isEmpty else { return true }
            pendingQuery = inputBuffer
            advancePhase(to: .fileExtension)
        case .fileExtension:
            // The empty answer IS an answer — no filter, all
            // extensions (the hint row says so while typing).
            pendingExts = SearchSpec.parseExtensions(inputBuffer)
            advancePhase(to: .caseSensitive)
        case .caseSensitive:
            // The last question — only now does the search run.
            submitSpec(SearchSpec(
                query: pendingQuery,
                fileExtensions: pendingExts,
                caseSensitive: Self.answerIsYes(inputBuffer)))
        }
        return true
    }

    /// The wizard's phase advance: the answer is stored by the
    /// caller, the buffer starts the next question empty. Strictly
    /// forward — no key goes back (the deliberate trade against the
    /// sibling windows' cancel-restoring per-phase buffers).
    private func advancePhase(to phase: SearchInputPhase) {
        inputPhase = phase
        inputBuffer = ""
        inputCursorPos = 0
        dirty = true
    }

    /// The submission funnel — the plain flow's Enter and the
    /// wizard's last answer both run the search through here: menu
    /// mode (the scanning plate is the view), the phase dropped, the
    /// same cwd rule the plain flow always used.
    private func submitSpec(_ spec: SearchSpec) {
        mode = .menu
        inputPhase = nil
        let cwd = workingDirectory.isEmpty
            ? FileManager.default.currentDirectoryPath
            : workingDirectory
        search(spec: spec, in: cwd)
        dirty = true
    }

    /// The case question's answer: the first character of the
    /// trimmed buffer is a latin y/Y — multi-char answers (yy, yes)
    /// read as yes; the empty buffer, `n`, and anything else (the
    /// Cyrillic homoglyph included) read as no, the default. The
    /// prompt names the latin key and the input echoes, so a
    /// wrong-layout press is visible and fixable.
    private static func answerIsYes(_ answer: String) -> Bool {
        let trimmed = answer.trimmingCharacters(in: .whitespaces)
        return trimmed.first == "y" || trimmed.first == "Y"
    }

    /// Enter — the explorer's mechanic (the shared TreeListController
    /// primitives): a branch toggles — expanding descends to the first
    /// child, collapsing keeps the row. In this tree a FILE is a
    /// branch too (it expands into its match lines); a match line
    /// opens the file at that line.
    private func handleActivate() {
        guard let row = list.selectedRow else { return }
        switch row {
        case .node(let node, _):
            let branchIndex = list.selectedIndex
            list.toggle(node)
            if list.descendToFirstChild(visibleCount: treeVisibleCount) {
                // The selection moved rows — the preview follows.
                notifyPreviewUpdate()
            }
            _ = snapToggle(at: branchIndex)
        case .match(let r, _):
            delegate?.openFileAtLine(r.filePath, line: r.lineNumber)
        }
        dirty = true
    }

    /// `l` / Ctrl+Right — the explorer's selectCurrent: never
    /// collapses. A collapsed row expands and descends, an expanded
    /// one just descends; a match line opens the file.
    private func handleSelect() {
        guard let row = list.selectedRow else { return }
        switch row {
        case .node(let node, _):
            let branchIndex = list.selectedIndex
            list.expand(node)
            if list.descendToFirstChild(visibleCount: treeVisibleCount) {
                notifyPreviewUpdate()
            }
            _ = snapChildren(of: branchIndex)
        case .match(let r, _):
            delegate?.openFileAtLine(r.filePath, line: r.lineNumber)
        }
        dirty = true
    }

    /// The explorer-style `h` (the shared TreeListController/
    /// TreeListNavigation policy): the key acts on the selected row's
    /// PARENT branch — selecting it and collapsing it (a nested row's
    /// parent is always expanded, or the row would not be visible).
    /// The collapse wipes the subtree's expansion memory — re-expanding
    /// opens the node fresh; keys of untouched nodes survive rebuilds
    /// and re-queries as before, only collapse wipes.
    private func handleCollapse() {
        guard list.selectedRow != nil else { return }
        list.collapseUp(visibleCount: treeVisibleCount)
        _ = snapRow(at: list.selectedIndex)
        // The selection may have moved rows — the preview follows,
        // like j/k.
        notifyPreviewUpdate()
        dirty = true
    }

    private func notifyPreviewUpdate() {
        guard let row = list.selectedRow else {
            delegate?.updatePreview(path: nil, highlightLine: -1)
            return
        }
        switch row {
        case .match(let r, _):
            delegate?.updatePreview(path: r.filePath, highlightLine: r.lineNumber)
        case .node(let node, _) where node.isDirectory:
            delegate?.updatePreview(path: nil, highlightLine: -1)
        case .node(let node, _):
            delegate?.updatePreview(path: node.path, highlightLine: -1)
        }
    }

    /// Content rows — the geometry handed to the shared list
    /// controller (the plate rows live in the full-width search bar,
    /// not in this window's rect).
    private var treeVisibleCount: Int { max(0, height) }
}

extension SearchResultsWindow: TreeListWindow {
    var treeList: TreeListController { list }
}

extension SearchResultsWindow {
    /// Advances the scan's spinner — driven by the search BAR's
    /// SpinnerWindow conformance (the renderer owns the animation:
    /// this window may be hidden — a preview maximize — while the
    /// bar still shows the glyph, so its own conformance is gone).
    /// The tick's other half is the idle-loop keep-alive — the
    /// anyDirty block it feeds keeps consuming landed scan results
    /// while the user types nothing.
    func tickSpinner() {
        spinner.tick()
        dirty = true
    }
}

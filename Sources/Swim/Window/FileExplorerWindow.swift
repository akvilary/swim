import Foundation
import SwimCore

@MainActor
class FileExplorerWindow: Window {
    override var availableModes: [WindowMode] { [.menu, .command] }

    /// The shared tree-list machinery: rows (FileTree.flatten over
    /// the tree + the expansion state), cursor, scroll, horizontal
    /// shift, git name-marks — one component with the search results
    /// window (TreeListView.swift). The tree rides in it as a
    /// synthetic root `FileTreeNode` (path = the working directory,
    /// children = its contents; the root itself is never a row).
    /// Born with the listing filter ON: hidden (dot-prefixed) and
    /// git-ignored entries stay out of the rows until `H` flips the
    /// state — the controller's filter IS the state, no mirror flag
    /// on the window to drift out of sync (the missing initial
    /// install was exactly that drift: the filter used to engage
    /// only after two `H` presses).
    private let list: TreeListController = {
        let list = TreeListController()
        list.filter = listingFilter
        return list
    }()
    /// The entry `r` captured for the pending `rename old -> new` command —
    /// disambiguates the bare old name when the tree has duplicates.
    private var pendingRenamePath: String?
    /// The entry `y` captured for `p` (vim's yank-then-paste): an
    /// absolute tree path, alive until the next `y` — navigation and
    /// the command line never clear it (a yank is state, not a pending
    /// edit like pendingRenamePath; repeated pastes are the duplicate
    /// workflow, the name dedups per paste).
    private var yankedPath: String?
    var currentDirectory: String = ""
    /// The door to git: a listing's ignore verdicts (`check-ignore`).
    var git: GitManager?

    override func update() {
        clear()

        drawHeader(" File explorer ", fg: Theme.fgDark)

        drawTreeListRows(list: list, contentTop: 1, rowCells: explorerRowCells(_:isSelected:))
    }

    /// One tree row's cells — the shared node pipeline
    /// (`Window.fileTreeRowCells`), the explorer's own look verbatim:
    /// tier icons, blue+bold directories, git-marked file names.
    private func explorerRowCells(_ row: FileTree.Row, isSelected: Bool) -> [Cell] {
        guard case .node(let node, let depth) = row else { return [] }
        return Window.fileTreeRowCells(
            node: node,
            depth: depth,
            expanded: list.isExpanded(node),
            selected: isSelected,
            markFg: list.gitMarks[node.path]?.color
        )
    }

    /// Sets the root directory and loads its entries. The listing waits on
    /// git for its ignore verdicts: the boot awaits it before the first
    /// frame, so the tree is there when that frame goes out.
    func loadDirectory(_ path: String) async {
        currentDirectory = path
        let root = FileTreeNode(
            name: (path as NSString).lastPathComponent,
            path: path,
            isDirectory: true)
        await load(into: root)
        list.root = root
        list.resetHorizontalOffset()
        dirty = true
    }

    /// Orders overlapping reveals: each request takes a number, and one
    /// that waited on a load changes the tree only if no newer request
    /// came meanwhile — the rule `BackgroundTask.generation` gives the
    /// git panel and the search results, kept here because a reveal is
    /// not a background task.
    private var revealGeneration = 0

    /// Reveals a file opened from outside the explorer (search result,
    /// jump): expands its ancestor directories and selects the node, so the
    /// tree shows where we are. Does nothing for paths outside the root or
    /// inside hidden directories — those are unreachable while the listing
    /// filter is on (`H` reveals them). When the target exists on disk but
    /// is filtered out of the listing (renamed/created into a dot-name or a
    /// fresh gitignore match), the flat list may have shrunk — the stale
    /// selection clamps onto a real row.
    ///
    /// Two phases, because a never-loaded ancestor costs a git call. The
    /// first waits and only fills the cache — children loaded into a
    /// collapsed stub change no row. The second changes the view (expand,
    /// select) in one synchronous run, and only while this is still the
    /// newest request: the active file can change again during the wait,
    /// and an older reveal must not follow it. Left to expand on its own,
    /// it would shift the rows under the selection — which is an index.
    func reveal(path: String) async {
        guard !currentDirectory.isEmpty, TreePath.isDescendant(path, of: currentDirectory) else { return }
        guard let root = list.root else { return }
        revealGeneration &+= 1
        let generation = revealGeneration
        let ancestors = await loadedAncestors(of: path, below: root)
        guard generation == revealGeneration else { return }
        var changed = false
        for directory in ancestors {
            if list.expand(directory) { changed = true }
        }
        if list.selectFirst(where: { rowNodePath($0) == path }, visibleCount: treeVisibleCount) {
            changed = true
        } else if list.selectedIndex >= list.rows.count {
            list.select(max(0, list.rows.count - 1), visibleCount: treeVisibleCount)
            changed = true
        } else {
            list.ensureVisible(visibleCount: treeVisibleCount)
        }
        // The horizontal counterpart of the vertical ensureVisible
        // above: a revealed deep node is as invisible past the right
        // edge as past the bottom. A moved view counts as a change —
        // reveal must repaint even when the index itself did not move.
        if snapRow(at: list.selectedIndex) {
            changed = true
        }
        if changed {
            dirty = true
            delegate?.requestRender()
        }
    }

    /// The directories between the root and `target`, each loaded on the
    /// way down (a never-loaded one costs a git call). Nothing here
    /// changes the view: a load only fills a collapsed stub's children.
    private func loadedAncestors(of target: String, below root: FileTreeNode) async -> [FileTreeNode] {
        var chain: [FileTreeNode] = []
        var node = root
        for component in components(of: target) ?? [] {
            guard let directory = node.subdirectory(named: component) else { break }
            await ensureLoaded(directory)
            chain.append(directory)
            node = directory
        }
        return chain
    }

    /// Lazy load: a directory stub's children are read from disk on its
    /// first expand (and by reveal walks). The listing flags were taken
    /// when the stub was created and ride on it, cached until the
    /// directory is rescanned. The load waits on git; should a reveal and
    /// an expand ask for the same directory at once, both get the same
    /// answer and the last one to land shows. Mutates the node in place
    /// (nodes are classes — no copy-and-write-back dance).
    @discardableResult
    private func ensureLoaded(_ node: FileTreeNode) async -> Bool {
        guard node.isDirectory, node.listing?.isLoaded != true else { return false }
        await load(into: node)
        list.invalidate()
        return true
    }

    /// One listing of a directory: the disk stamp of the directory,
    /// taken BEFORE the listing (a change landing in between leaves a
    /// stamp older than the disk — the next sweep lists once more, the
    /// safe side), and its entries with their flags. The directory's
    /// own ignore flag is its children's inherited one: everything
    /// under an ignored directory is ignored.
    private func listing(of node: FileTreeNode) async -> (stamp: FileStamp?, entries: [FileTreeNode]) {
        let stamp = FileStamp.of(node.path)
        let entries = await self.entries(of: node.path, parentIgnored: node.listing?.isIgnored ?? false)
        return (stamp, entries)
    }

    /// Reads a directory's children into the node — the one place a
    /// directory becomes loaded: the root at boot, a lazy expand, a
    /// rescan. Children that stand expanded are loaded on the way
    /// (`loadExpandedStubs`), so the node lands with its whole
    /// expanded branch under it.
    private func load(into node: FileTreeNode) async {
        let (stamp, children) = await listing(of: node)
        await loadExpandedStubs(in: children)
        if node.listing == nil { node.listing = ListingFlags() }
        node.listing?.isLoaded = true
        node.listing?.stamp = stamp
        node.children = children
    }

    /// Loads the directory stubs among `children` that stand expanded.
    /// The expansion keys are path-keyed, so they survive a relisting —
    /// and an expanded directory is never left a stub showing nothing.
    /// Top-down by recursion: a stub's own expanded children are
    /// loaded before it lands.
    private func loadExpandedStubs(in children: [FileTreeNode]) async {
        for child in children where child.isDirectory && list.isExpanded(child) && child.listing?.isLoaded != true {
            await load(into: child)
        }
    }

    /// True while `node` is still the selected row: a load that waited must
    /// not move the cursor off the row a reveal put it on meanwhile.
    private func isStillSelected(_ node: FileTreeNode) -> Bool {
        if case .node(let selected, _)? = list.selectedRow { return selected === node }
        return false
    }

    /// One directory's entries with their listing flags — the only place a
    /// listing is made (the root's, a lazy load's, a rescan level's).
    private func entries(of path: String, parentIgnored: Bool) async -> [FileTreeNode] {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(atPath: path) else { return [] }
        let sorted = contents.sorted()
        // Everything under an ignored directory is ignored — git never
        // re-includes inside an excluded subtree — so children of one are
        // flagged for free, without a check-ignore subprocess. Only a
        // directory that is not ignored itself pays the batched git call.
        let ignored: Set<String> = parentIgnored
            ? []
            : await ignoredNames(in: path, names: sorted.filter { !$0.hasPrefix(".") })
        var dirs = [FileTreeNode]()
        var files = [FileTreeNode]()
        for name in sorted {
            let fullPath = (path as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            _ = fm.fileExists(atPath: fullPath, isDirectory: &isDir)
            let entry = FileTreeNode(
                name: name,
                path: fullPath,
                isDirectory: isDir.boolValue,
                listing: ListingFlags(
                    isLoaded: false,
                    isIgnored: parentIgnored || ignored.contains(name),
                    isHidden: name.hasPrefix("."))
            )
            if isDir.boolValue { dirs.append(entry) } else { files.append(entry) }
        }
        return dirs + files
    }

    /// Git-ignored names among `names` listed in `directory` — one batched
    /// `git check-ignore --stdin -z` subprocess (NUL-separated both ways, so
    /// exotic path characters survive). Git itself evaluates every pattern
    /// level — the repo .gitignore, nested ones, excludes, negations and
    /// root-anchored rules — and never reports tracked files, which is
    /// exactly the semantics the tree needs. Runs with cwd = the listed
    /// directory, so bare names resolve against the right pattern context.
    /// Exit codes: 0 — some names ignored (stdout lists them), 1 — none;
    /// anything else (no git, not a repository) filters nothing.
    private func ignoredNames(in directory: String, names: [String]) async -> Set<String> {
        guard let git, !names.isEmpty else { return [] }
        let input = names.joined(separator: "\0") + "\0"
        let result = await git.run(["check-ignore", "--stdin", "-z"], workDir: directory, stdin: input)
        guard result.exitCode == 0 else { return [] }
        return Set(result.stdout.split(separator: "\0", omittingEmptySubsequences: true).map(String.init))
    }

    override func handleKey(_ key: Key) -> Bool {
        switch key {
        case .char("j"), .down:
            if list.move(1, visibleCount: treeVisibleCount) { dirty = true }
        case .char("k"), .up:
            if list.move(-1, visibleCount: treeVisibleCount) { dirty = true }
        case .right:
            if shift(list.horizontalStep) { dirty = true }
        case .left:
            if shift(-list.horizontalStep) { dirty = true }
        case .enter: activateCurrent()
        case .char("l"), .ctrlRight, .ctrl("l"): selectCurrent()
        case .char("h"), .ctrlLeft, .ctrl("h"): collapseCurrent()
        case .char("G"):
            if list.jumpToLast(visibleCount: treeVisibleCount) { dirty = true }
        case .char("g"):
            if list.jumpToFirst(visibleCount: treeVisibleCount) { dirty = true }
        case .char("a"): beginCreate()
        case .char("d"): beginDelete()
        case .char("r"): beginRename()
        case .char("y"): beginYank()
        case .char("p"): act { await self.pasteYanked() }
        case .char("H"): toggleShowAll()
        default: return false
        }
        return true
    }

    /// Left/Right: the shared horizontal shift, clamped by the widest
    /// visible row (the row builder is the single width authority).
    private func shift(_ delta: Int) -> Bool {
        list.shiftHorizontally(
            delta, width: width, visibleCount: treeVisibleCount,
            rowWidth: { explorerRowCells($0, isSelected: false).count })
    }

    /// The rule-B view snaps after an interaction anchored at a branch
    /// (the shared controller's TreeScroll math — minimum movement
    /// into full visibility, none when already visible).
    private func snapToggle(at index: Int) -> Bool {
        list.snapToggle(
            at: index, width: width, visibleCount: treeVisibleCount,
            rowWidth: { explorerRowCells($0, isSelected: false).count })
    }

    private func snapChildren(of index: Int) -> Bool {
        list.snapToChildren(
            ofRow: index, width: width, visibleCount: treeVisibleCount,
            rowWidth: { explorerRowCells($0, isSelected: false).count })
    }

    private func snapRow(at index: Int) -> Bool {
        list.snapToRow(
            index, width: width, visibleCount: treeVisibleCount,
            rowWidth: { explorerRowCells($0, isSelected: false).count })
    }

    /// Enter: opens a file; toggles a directory — collapsed expands and
    /// selection descends, expanded collapses and selection stays.
    /// The branch mechanics (toggle, first-child descend) are the
    /// shared controller's; what a FILE row means — open it — is this
    /// window's policy.
    private func activateCurrent() {
        guard let row = list.selectedRow else { return }
        switch row {
        case .node(let node, _) where node.isDirectory:
            // A directory not loaded yet waits on git: the key returns at
            // once and the toggle lands with the listing.
            act {
                await self.ensureLoaded(node)
                guard self.isStillSelected(node) else { return }
                let branchIndex = self.list.selectedIndex
                self.list.toggle(node)
                self.list.descendToFirstChild(visibleCount: self.treeVisibleCount)
                _ = self.snapToggle(at: branchIndex)
                self.dirty = true
            }
        case .node(let node, _):
            delegate?.openFile(node.path)
        case .match:
            break // the explorer's tree carries no match rows
        }
    }

    /// `l` / Ctrl+Right: opens a file; expands a collapsed directory or
    /// descends into an already expanded one — never collapses.
    private func selectCurrent() {
        guard let row = list.selectedRow else { return }
        switch row {
        case .node(let node, _) where node.isDirectory:
            // Same as the toggle above: an unloaded directory waits.
            act {
                await self.ensureLoaded(node)
                guard self.isStillSelected(node) else { return }
                let branchIndex = self.list.selectedIndex
                self.list.expand(node)
                self.list.descendToFirstChild(visibleCount: self.treeVisibleCount)
                _ = self.snapChildren(of: branchIndex)
                self.dirty = true
            }
        case .node(let node, _):
            delegate?.openFile(node.path)
        case .match:
            break
        }
    }

    /// The `h` collapse — the shared policy (`TreeListController` /
    /// `TreeListNavigation`): the key acts on the selected row's parent
    /// branch (the row itself at the top level), selects it and
    /// collapses it when expanded. The collapse wipes the subtree's
    /// expansion memory — re-expanding opens the node fresh. The view
    /// snaps to the target row — collapsing a deep subtree must not
    /// leave the offset parked past the shrunken rows' ends.
    private func collapseCurrent() {
        guard list.selectedRow != nil else { return }
        list.collapseUp(visibleCount: treeVisibleCount)
        _ = snapRow(at: list.selectedIndex)
        dirty = true
    }

    /// `H` — flips the listing filter and re-flattens the tree in memory:
    /// hidden (dot-prefixed) and git-ignored entries stay in the model
    /// with their flags, so no rescan or subprocess happens — the flat
    /// list just includes/excludes the flagged rows. The selection stays
    /// on the same entry when it survives the re-filter, else clamps.
    /// The controller's filter IS the state (nil = show everything);
    /// there is no mirror flag — the initial install happens once, in
    /// the controller's initializer, so the first frame is already
    /// filtered and the first `H` already shows everything.
    private func toggleShowAll() {
        let selectedPath = list.selectedRow.flatMap(rowNodePath)
        // The filter value is REPLACED, not read through captured
        // window state (the controller's no-cycle contract): the
        // filter is a self-contained function over its node.
        if list.filter == nil {
            list.filter = listingFilter       // was showing everything → hide flagged entries
        } else {
            list.filter = nil                  // was hiding → show everything
        }
        restoreSelection(toPath: selectedPath)
        // A re-filtered list can lose its widest rows — the view snaps
        // to the restored row instead of parking past their ends.
        _ = snapRow(at: list.selectedIndex)
        dirty = true
    }

    /// Keeps the selection across a rebuild of the rows: the same path
    /// stays selected when it survives the rebuild — rows that appeared
    /// or vanished above it would otherwise move it, the selection
    /// being an index. One that did not survive (hidden by the filter,
    /// deleted on disk) leaves the cursor where it was, on the row that
    /// took its place: the controller's clamp and nothing more — the
    /// explorer's own delete does the same.
    private func restoreSelection(toPath path: String?) {
        if let path, list.selectFirst(where: { rowNodePath($0) == path }, visibleCount: treeVisibleCount) {
            return
        }
        list.select(list.selectedIndex, visibleCount: treeVisibleCount)
    }

    private func rowNodePath(_ row: FileTree.Row) -> String? {
        guard case .node(let node, _) = row else { return nil }
        return node.path
    }

    /// Content rows below the header — the geometry handed to the
    /// shared list controller.
    private var treeVisibleCount: Int { max(0, height - 1) }

    // MARK: - Create/delete file entries (`a` / `d` → :create / :delete)

    /// The selected node (match rows do not exist in this tree).
    private func selectedNode() -> FileTreeNode? {
        guard case .node(let node, _)? = list.selectedRow else { return nil }
        return node
    }

    /// Relative path of an absolute tree path (nil outside the root) —
    /// the check, the cut and the split are one convention
    /// (`TreePath.remainder`).
    private func relativePath(of absolute: String) -> String? {
        guard let parts = TreePath.remainder(of: absolute, under: currentDirectory) else { return nil }
        return parts.joined(separator: "/")
    }

    /// Common `create`/`delete` argument parsing: trims, rejects absolute
    /// paths and `..`; a leading `./` strips away.
    private func relativeParts(_ rawArg: String) -> [String]? {
        let arg = rawArg.trimmingCharacters(in: .whitespaces)
        guard !arg.isEmpty, !arg.hasPrefix("/") else { return nil }
        let relative = arg.hasPrefix("./") ? String(arg.dropFirst(2)) : arg
        let parts = relative.split(separator: "/").map(String.init)
        guard !parts.isEmpty, !parts.contains("..") else { return nil }
        return parts
    }

    /// `a` — opens the command line pre-filled with `create ./<dir>/`
    /// relative to the selection: inside the selected directory, next to
    /// the selected file, or at the tree root when nothing is selected. A
    /// trailing `/` in the typed path creates a directory.
    private func beginCreate() {
        enterCommandMode(prefill: "create \(creationPrefix())")
    }

    /// Directory (absolute) the selection points AT: the selected
    /// directory itself, the parent of a selected file — the ONE rule
    /// behind both `a`'s creation prefix and `p`'s paste destination.
    private func selectionDirectory() -> String? {
        guard let entry = selectedNode() else { return nil }
        return entry.isDirectory
            ? entry.path
            : (entry.path as NSString).deletingLastPathComponent
    }

    /// Directory (relative to the tree root, `./`-prefixed) where `a` will
    /// offer to create: the selected directory itself, the parent of a
    /// selected file, or the root.
    private func creationPrefix() -> String {
        guard let dir = selectionDirectory(), let rel = relativePath(of: dir) else { return "./" }
        return "./\(rel)/"
    }

    /// `d` — opens the command line pre-filled with `delete ./<selected>`;
    /// the visible command buffer is the confirmation (Enter deletes —
    /// recursively for directories —, Esc cancels).
    private func beginDelete() {
        guard let entry = selectedNode() else {
            delegate?.reportError("delete: nothing selected")
            return
        }
        guard let rel = relativePath(of: entry.path) else { return }
        enterCommandMode(prefill: "delete ./\(rel)\(entry.isDirectory ? "/" : "")")
    }

    override func enterCommandMode(prefill: String = "") {
        // A stale rename capture must not leak into a command typed later
        // by hand — beginRename re-arms it after this call.
        pendingRenamePath = nil
        super.enterCommandMode(prefill: prefill)
    }

    /// `r` — opens the command line pre-filled with `rename ./<path>` of
    /// the selected entry, the caret ready for retyping the name: before
    /// the trailing `/` of a directory, before the `.extension` of a file
    /// (end when there is none). Edit the path in place — backspace over
    /// the name to rename, rewrite the directories to move. Enter renames
    /// the captured entry to the edited path.
    private func beginRename() {
        guard let entry = selectedNode() else {
            delegate?.reportError("rename: nothing selected")
            return
        }
        guard let rel = relativePath(of: entry.path) else { return }
        enterCommandMode(prefill: "rename ./\(rel)\(entry.isDirectory ? "/" : "")")
        pendingRenamePath = entry.path
        var back = 0
        if !entry.isDirectory {
            let ext = (entry.name as NSString).pathExtension
            if !ext.isEmpty { back = ext.count + 1 }
        }
        commandCursorPos = "rename ./".count + rel.count - back
    }

    /// FS command dispatch by first word — O(1) key lookup. Computed (not
    /// stored) so the method references never capture self in a cycle. The
    /// handlers run as the window's action: their relisting waits on git.
    private var fsCommands: [String: @MainActor (String) async -> Void] {
        ["create": createEntry, "delete": deleteEntry, "rename": renameEntry, "fe": feEntry]
    }

    override func executeCommand(_ cmd: String) -> Bool {
        let (name, arg) = Self.splitCommand(cmd)
        guard let handler = fsCommands[name] else { return super.executeCommand(cmd) }
        guard !arg.isEmpty else {
            delegate?.reportError("\(name): missing arguments")
            return true
        }
        act { await handler(arg) }
        return true
    }

    /// ("create", "./a b") for "create ./a b"; ("create", "") without args.
    private static func splitCommand(_ cmd: String) -> (name: String, arg: String) {
        guard let spaceIdx = cmd.firstIndex(of: " ") else { return (cmd, "") }
        let arg = String(cmd[cmd.index(after: spaceIdx)...]).trimmingCharacters(in: .whitespaces)
        return (String(cmd[..<spaceIdx]), arg)
    }

    /// Creates the entry described by a path relative to the tree root
    /// (`./a/b/file.swift`): a leading `./` strips away, missing
    /// intermediate directories are created; a trailing `/` creates a
    /// directory instead of a file. Errors surface in the status bar via
    /// the shared `reportError` channel; on success the directory the
    /// entry appeared in is listed again and the entry revealed.
    private func createEntry(_ rawArg: String) async {
        guard let parts = relativeParts(rawArg) else {
            delegate?.reportError("create: invalid path")
            return
        }
        let wantsDirectory = rawArg.trimmingCharacters(in: .whitespaces).hasSuffix("/")
        let absolute = (currentDirectory as NSString).appendingPathComponent(parts.joined(separator: "/"))
        let fm = FileManager.default
        guard !fm.fileExists(atPath: absolute) else {
            delegate?.reportError("create: already exists")
            return
        }
        do {
            if wantsDirectory {
                try fm.createDirectory(atPath: absolute, withIntermediateDirectories: true)
            } else {
                let parent = (absolute as NSString).deletingLastPathComponent
                if !fm.fileExists(atPath: parent) {
                    try fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
                }
                guard fm.createFile(atPath: absolute, contents: nil) else {
                    delegate?.reportError("create: failed to create file")
                    return
                }
            }
        } catch {
            delegate?.reportError("create: \(error.localizedDescription)")
            return
        }
        await relistAfterEdit(of: [absolute])
        await reveal(path: absolute)
        // A new file is untracked git state — refresh the git-driven
        // decorations (tree marks, editor gutter).
        delegate?.gitWorktreeChanged()
    }

    /// Deletes the entry described by a path relative to the tree root —
    /// recursively when it is a directory. `.` components are rejected
    /// (a sole `.` would resolve to the tree root itself).
    private func deleteEntry(_ rawArg: String) async {
        guard let parts = relativeParts(rawArg), !parts.contains(".") else {
            delegate?.reportError("delete: invalid path")
            return
        }
        let absolute = (currentDirectory as NSString).appendingPathComponent(parts.joined(separator: "/"))
        guard FileManager.default.fileExists(atPath: absolute) else {
            delegate?.reportError("delete: not found")
            return
        }
        do {
            try FileManager.default.removeItem(atPath: absolute)
        } catch {
            delegate?.reportError("delete: \(error.localizedDescription)")
            return
        }
        // The relisting carries the one selection rule (`restoreSelection`):
        // the same entry stays selected — also when the command deleted
        // ANOTHER entry — and the deleted one leaves the cursor on the
        // row that took its place.
        await relistAfterEdit(of: [absolute])
        // A deleted file leaves git state — refresh the decorations.
        delegate?.gitWorktreeChanged()
    }

    /// `rename <new-path>` renames the entry captured by `r` — its
    /// `./`-path is pre-filled with the caret after the name; the command
    /// line is edited in place. The new side: bare name — rename next to
    /// the captured entry; `./`-path — move from the tree root. `moveItem`
    /// handles files and directories alike. On success the tree rescans
    /// keeping expansion and reveals the new path.
    private func renameEntry(_ rawArg: String) async {
        defer { pendingRenamePath = nil }
        guard let old = pendingRenamePath else {
            delegate?.reportError("rename: nothing selected — press r")
            return
        }
        var newArg = rawArg.trimmingCharacters(in: .whitespaces)
        guard !newArg.isEmpty, !newArg.hasPrefix("/") else {
            delegate?.reportError("rename: invalid path")
            return
        }
        while newArg.hasSuffix("/") { newArg.removeLast() }
        let fromRoot = newArg.hasPrefix("./")
        let newRel = fromRoot ? String(newArg.dropFirst(2)) : newArg
        let newParts = newRel.split(separator: "/").map(String.init)
        guard !newParts.isEmpty, !newParts.contains("."), !newParts.contains("..") else {
            delegate?.reportError("rename: invalid path")
            return
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: old) else {
            delegate?.reportError("rename: not found")
            return
        }
        let parent = fromRoot ? currentDirectory : (old as NSString).deletingLastPathComponent
        let new = (parent as NSString).appendingPathComponent(newParts.joined(separator: "/"))
        guard old != new else {
            delegate?.reportError("rename: same path")
            return
        }
        guard !fm.fileExists(atPath: new) else {
            delegate?.reportError("rename: already exists")
            return
        }
        do {
            try fm.moveItem(atPath: old, toPath: new)
        } catch {
            delegate?.reportError("rename: \(error.localizedDescription)")
            return
        }
        await relistAfterEdit(of: [old, new])
        await reveal(path: new)
        // A rename is delete+add as far as git is concerned.
        delegate?.gitWorktreeChanged()
    }

    // MARK: - Yank/paste entries (`y` / `p` — a copy with no typed argument)

    /// `y` — captures the selected entry (a file or a whole directory)
    /// for `p`. The register lives until the next `y`.
    private func beginYank() {
        guard let node = selectedNode() else {
            delegate?.reportError("yank: nothing selected")
            return
        }
        yankedPath = node.path
        delegate?.reportError("Yanked ./\(relativePath(of: node.path) ?? node.name)")
    }

    /// `p` — pastes the yanked entry: INTO the selected directory, or
    /// NEXT TO the selected file (its parent). A taken name dedups the
    /// Finder way — "file copy.txt", "file copy 2.txt" — so a paste
    /// never overwrites and a repeated `p` is the duplicate workflow.
    /// Pasting a directory into itself or its own subtree is refused
    /// (`copyItem` would recurse into the tree it is copying).
    private func pasteYanked() async {
        guard let src = yankedPath else {
            delegate?.reportError("paste: nothing yanked — press y")
            return
        }
        guard let destDir = selectionDirectory() else {
            delegate?.reportError("paste: nothing selected")
            return
        }
        let fm = FileManager.default
        var isSrcDir: ObjCBool = false
        guard fm.fileExists(atPath: src, isDirectory: &isSrcDir) else {
            delegate?.reportError("paste: not found")
            return
        }
        if isSrcDir.boolValue,
           destDir == src || TreePath.isDescendant(destDir, of: src) {
            delegate?.reportError("paste: destination inside the yanked directory")
            return
        }
        guard let finalPath = firstAvailablePath(in: destDir,
                                                 for: (src as NSString).lastPathComponent) else {
            delegate?.reportError("paste: too many copies of that name")
            return
        }
        do {
            try fm.copyItem(atPath: src, toPath: finalPath)
        } catch {
            delegate?.reportError("paste: \(error.localizedDescription)")
            return
        }
        await relistAfterEdit(of: [finalPath])
        await reveal(path: finalPath)
        // A pasted entry is new untracked state — refresh the git marks.
        delegate?.gitWorktreeChanged()
    }

    /// The first free "name", "name copy", "name copy 2"… path in `dir`
    /// (Finder's convention; the extension stays — "file.txt" becomes
    /// "file copy.txt"; hidden and extension-less names take the plain
    /// suffix — the LAST dot splits, a leading dot is the name itself).
    /// Nil after `limit` tries — a pathological wall, never a loop.
    private func firstAvailablePath(in dir: String, for name: String, limit: Int = 100) -> String? {
        let ns = name as NSString
        let dot = ns.range(of: ".", options: .backwards).location
        let hasExt = dot != NSNotFound && dot != 0
        let base = hasExt ? ns.substring(to: dot) : name
        let ext = hasExt ? ns.substring(from: dot) : ""
        func candidate(_ n: Int) -> String {
            let suffix = n == 0 ? "" : (n == 1 ? " copy" : " copy \(n)")
            return (dir as NSString).appendingPathComponent("\(base)\(suffix)\(ext)")
        }
        let fm = FileManager.default
        var n = 0
        while n < limit {
            if !fm.fileExists(atPath: candidate(n)) { return candidate(n) }
            n += 1
        }
        return nil
    }

    /// `:fe reset` — full rescan of the tree from disk with expansion and
    /// selection preserved. The listing flags (git-ignore verdicts) are
    /// taken when a directory is loaded and stay cached until something
    /// rescans it. Files created behind swim's back are synced by the
    /// external-change sweep on its own (`refreshChangedDirectories`);
    /// an externally edited `.gitignore` moves no directory stamp and
    /// needs this command.
    private func feEntry(_ rawArg: String) async {
        let arg = rawArg.trimmingCharacters(in: .whitespaces)
        guard arg == "reset" else {
            delegate?.reportError("fe: unknown subcommand — try fe reset")
            return
        }
        let selectedPath = selectedNode()?.path
        await reloadPreservingExpansion()
        restoreSelection(toPath: selectedPath)
        _ = snapRow(at: list.selectedIndex)
    }

    /// Rescans the tree from disk while keeping the expansion state of
    /// directories that still exist (`loadDirectory` would collapse
    /// everything): a fresh root, loaded through the one loader — the
    /// expansion keys live in the shared controller and survive by
    /// construction. Each level's git call is awaited in turn: the tree
    /// stays the main actor's own (nodes are not Sendable by design —
    /// nothing leaves it). `:fe reset`'s own: the manual rescan of
    /// everything, for what no directory stamp tells (an edited
    /// `.gitignore`); the tree's other ways of following the disk are
    /// precise — a relisting of the directory that changed
    /// (`refreshChangedDirectories`, `relistAfterEdit`).
    private func reloadPreservingExpansion() async {
        let root = FileTreeNode(
            name: (currentDirectory as NSString).lastPathComponent,
            path: currentDirectory,
            isDirectory: true)
        await load(into: root)
        list.root = root
        dirty = true
    }

    // MARK: - The external-change sweep

    /// Orders overlapping sweeps the way reveals are ordered: a newer
    /// one does the work for an older one still comparing stamps.
    private var refreshGeneration = 0

    /// The external-change sweep's half in the tree: every loaded
    /// directory whose disk stamp moved since it was listed is listed
    /// again, in place. Only the tree is read on the main actor — the
    /// stamps are compared off it — and only a directory that moved
    /// pays a listing (with its git call); an unchanged tree costs no
    /// process at all and repaints nothing. Nodes survive a relisting,
    /// so the expansion stands still, and each relisting leaves the
    /// selection where the user has it (see `relist`).
    ///
    /// Returns whether any listing CHANGED — an entry appeared, vanished
    /// or changed its kind. The application reads the repository once
    /// for that: a file that came from outside is new git state too
    /// (its mark in the tree, the panel's list). A stamp that moved
    /// with the entries as they were — a temp file come and gone —
    /// costs the listing alone.
    @discardableResult
    func refreshChangedDirectories() async -> Bool {
        guard list.root != nil else { return false }
        refreshGeneration &+= 1
        let generation = refreshGeneration
        let moved = await Self.movedDirectories(of: loadedDirectories())
        // A newer sweep took over while this one compared stamps: its
        // answer is the one that counts.
        guard !moved.isEmpty, generation == refreshGeneration else { return false }
        // Parents first. The stamp is asked again per directory: one
        // relisted since the comparison (or listed anew by a reveal)
        // is already fresh.
        var changed = false
        for path in moved {
            guard let node = loadedNode(at: path), let stamp = node.listing?.stamp,
                  FileStamp.changed(onDisk: node.path, since: stamp) else { continue }
            if await relist(node) { changed = true }
        }
        dirty = true
        delegate?.requestRender()
        return changed
    }

    /// Lists a loaded directory again and reconciles it with the disk:
    /// a child that still exists (and is still the same kind of entry)
    /// keeps its node — a loaded one keeps its children and its own
    /// stamp, and takes the new listing's ignore and dot verdicts — a
    /// vanished child goes, a new one arrives as a stub, loaded at once
    /// where it stands expanded (`loadExpandedStubs`).
    ///
    /// Returns whether the listing CHANGED — an entry appeared, vanished
    /// or changed its kind (its ignore and dot verdicts alone are no
    /// change: nothing read from the repository depends on them).
    ///
    /// The listing waits on git, and the user's keys do not wait for
    /// it: so the children change in ONE synchronous step after the
    /// last wait, the rows with them. The entry selected at that moment
    /// — not the one selected when the sweep began — stays selected, and
    /// one that vanished leaves the cursor on the row that took its
    /// place (`restoreSelection`, the rule of every rebuild).
    @discardableResult
    private func relist(_ node: FileTreeNode) async -> Bool {
        let (stamp, entries) = await listing(of: node)
        let old = Dictionary(node.children.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let children = entries.map { entry -> FileTreeNode in
            guard let kept = old[entry.name], kept.isDirectory == entry.isDirectory else { return entry }
            kept.listing?.isIgnored = entry.listing?.isIgnored ?? false
            kept.listing?.isHidden = entry.listing?.isHidden ?? false
            return kept
        }
        let changed = children.count != node.children.count
            || zip(children, node.children).contains { $0.name != $1.name || $0.isDirectory != $1.isDirectory }
        await loadExpandedStubs(in: children)
        let selectedPath = selectedNode()?.path
        node.children = children
        node.listing?.stamp = stamp
        list.invalidate()
        restoreSelection(toPath: selectedPath)
        _ = snapRow(at: list.selectedIndex)
        return changed
    }

    /// A file the editor just saved. One that is new to its directory's
    /// listing did not exist on disk before — a `:e` of a file yet to
    /// be written: that directory is listed again and, the explorer
    /// being open, the file revealed, so the tree points at the current
    /// file as it does after any other way of opening one. A file the
    /// listing already has (an ordinary save) and a file under a
    /// directory not loaded yet (a collapsed stub lists when it expands)
    /// ask for nothing — no process.
    func fileSaved(at path: String) async {
        let parent = (path as NSString).deletingLastPathComponent
        guard let directory = loadedNode(at: parent), directory.listing?.isLoaded == true,
              !directory.children.contains(where: { $0.path == path }) else { return }
        await relist(directory)
        // A closed explorer is never touched by a reveal (the rule of
        // every reveal in the application): reopening it shows the
        // active file. The listing above stands — the tree is fresh
        // when the explorer comes back.
        if visible { await reveal(path: path) }
    }

    /// Every loaded directory with the stamp of its listing, parents
    /// first — the tree's own, no disk access.
    private func loadedDirectories() -> [(path: String, stamp: FileStamp)] {
        var loaded: [(path: String, stamp: FileStamp)] = []
        func visit(_ node: FileTreeNode) {
            if node.listing?.isLoaded == true, let stamp = node.listing?.stamp {
                loaded.append((node.path, stamp))
            }
            for child in node.children where child.isDirectory {
                visit(child)
            }
        }
        if let root = list.root { visit(root) }
        return loaded
    }

    /// The directories whose disk stamp is no longer the one they were
    /// listed with — plain stats, off the main actor.
    @concurrent
    private static func movedDirectories(of directories: [(path: String, stamp: FileStamp)]) async -> [String] {
        directories.filter { FileStamp.changed(onDisk: $0.path, since: $0.stamp) }.map(\.path)
    }

    /// An edit of the explorer's own (create, delete, rename, paste)
    /// changed the disk at `paths`: the directories whose listings it
    /// touched are listed again, each of them once. It is the
    /// relisting the external-change sweep uses, so nodes, expansion and
    /// the selection survive — a selected entry the edit removed leaves
    /// the cursor on the row that took its place. Precise: a directory
    /// the tree holds loaded is ONE listing, however deep the rest of
    /// the tree stands expanded; a directory still a stub lists when it
    /// expands, and a path outside the tree touches nothing.
    private func relistAfterEdit(of paths: [String]) async {
        var directories: [FileTreeNode] = []
        for path in paths {
            if let directory = loadedDirectoryAround(path), !directories.contains(where: { $0 === directory }) {
                directories.append(directory)
            }
        }
        for directory in directories {
            await relist(directory)
        }
    }

    /// The loaded directory whose listing an entry at `path` belongs
    /// to: the deepest directory of the tree on the way down to `path`'s
    /// parent (a directory the edit created on the way is a new entry of
    /// the deepest one that existed — the reveal after an edit loads
    /// it). Nil when that directory is still a stub — nothing of it is
    /// shown, its listing is taken when it expands — or the path lies
    /// outside the tree.
    private func loadedDirectoryAround(_ path: String) -> FileTreeNode? {
        let parent = (path as NSString).deletingLastPathComponent
        guard let components = components(of: parent), let node = descend(components) else { return nil }
        return node.listing?.isLoaded == true ? node : nil
    }

    /// The directory node at `path` — loaded, or a stub — or nil when
    /// the tree holds no such directory. Relistings may replace nodes,
    /// so a path is the only stable handle.
    private func loadedNode(at path: String) -> FileTreeNode? {
        guard let components = components(of: path), let node = descend(components),
              node.path == path, node.isDirectory else { return nil }
        return node
    }

    /// The components of `path` below the tree root — none for the root
    /// itself; nil outside the tree (the check, the cut and the split
    /// are one convention, `TreePath.remainder`).
    private func components(of path: String) -> [String]? {
        path == currentDirectory ? [] : TreePath.remainder(of: path, under: currentDirectory)
    }

    /// The deepest node the components of a path reach from the root:
    /// the node the path names when every one of them is a directory on
    /// the way, else the last directory before the first missing one.
    private func descend(_ components: [String]) -> FileTreeNode? {
        guard let root = list.root else { return nil }
        var node = root
        for component in components {
            guard let next = node.subdirectory(named: component) else { break }
            node = next
        }
        return node
    }
}

extension FileExplorerWindow: TreeListWindow {
    var treeList: TreeListController { list }
}

private extension FileTreeNode {
    /// The directory among this directory's children that carries that
    /// exact name — nil when there is none, or when it is a file.
    func subdirectory(named name: String) -> FileTreeNode? {
        children.first { $0.name == name && $0.isDirectory }
    }
}

/// The explorer's listing filter (the `H` toggle): a flagged listing —
/// hidden or git-ignored — hides its node, and the flatten skips the whole
/// subtree (FileTree's filter contract). A free function: a pure predicate
/// of the node handed to SwimCore's synchronous flatten, not window state.
private func listingFilter(_ node: FileTreeNode) -> Bool {
    guard let listing = node.listing else { return true }
    return !(listing.isHidden || listing.isIgnored)
}

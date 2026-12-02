#if canImport(Glibc)
@preconcurrency import Glibc
#elseif canImport(Darwin)
@preconcurrency import Darwin
#endif
@preconcurrency
import Foundation
import SwimCore

class Application: WindowDelegate {
    private let terminal = Terminal.shared
    private let spaces = Spaces()
    private var running = true
    private var lspClients: [String: LSPClient] = [:]
    /// Executables discovered at launch, per server key — the lazy
    /// start's input (lspClient(for:) spawns on first use).
    private var lspExecutables: [String: String] = [:]
    /// The workspace root given to every lazily started server.
    private var lspRootPath = ""
    private var pendingTokenRefresh: (path: String, earliest: TimeInterval)?
    /// A "the user just arrived" signal is pending: focus events (OS
    /// focus reporting, internal focus landing on the editor window)
    /// only REQUEST the external-change sweep; the run loop runs it at
    /// the top of the next iteration — between keys, never inside key
    /// handling. `EditorBuffer` is a class: a sweep executed inside
    /// `focus()` would swap `buffers` slots under code holding
    /// references to the old instances. This is vim's doctrine —
    /// `checktime` from an autocmd is postponed to a harmless moment
    /// (ADR 0001).
    private var worldCheckPending = false
    private lazy var renderer = Renderer(terminal: terminal)

    /// Git info for the status bar: branch + added/deleted lines of the
    /// working tree (git diff HEAD --numstat) and of the open file —
    /// fetched in the background on file save / open / tab switch.
    /// The same fetch feeds the git-driven decorations: line-level
    /// status of the open file (editor gutter numbers) and the
    /// per-file marks of the explorer (name coloring).
    private struct GitStats {
        var branch: String?
        var added = 0
        var deleted = 0
        var fileAdded = 0
        var fileDeleted = 0
        /// The file the line-level status below was computed for (the
        /// active file at request time); the result is applied to its
        /// tab even if the user switched away mid-fetch.
        var filePath: String?
        var fileIsNew = false
        var fileStaged: Set<Int> = []
        var fileUnstaged: Set<Int> = []
        /// Explorer name marks by absolute path (the explorer's own view
        /// of the tree), classified by the shared SwimCore
        /// `GitChangeClass`.
        var marks: [String: GitChangeClass] = [:]
    }
    private let gitStatsTask = BackgroundTask<GitStats>()

    private var halfScreenWindow: Window?
    /// The boot reveal waits for the first layout (see init: geometry
    /// against 0×0 windows is the "shifted tree" boot bug).
    private var bootRevealPending = false
    private var maximized: Window?
    private var maximizeHidden: [Window] = []

    /// Z-order stack of open windows; the last element is the top (most
    /// recently opened). Closing a window pops it and reveals the window
    /// beneath; when the stack empties the app quits.
    private var windowStack: [Window] = []

    private let editor = EditorWindow()
    private let statusBar = StatusBarWindow()
    private let tabBar = TabBarWindow()
    private let fileExplorer = FileExplorerWindow()
    private let gitPanel = GitPanelWindow()
    private let gitBranches = GitBranchesWindow()
    private let gitLog = GitLogWindow()
    private let commitWindow = CommitWindow()
    /// The live commit session's intent: true — `:w` in the commit
    /// editor rewrites HEAD (`A` in the git panel) instead of creating
    /// a new commit. Set on every open/refocus request, consumed by
    /// `requestCommit()`.
    private var commitIsAmend = false
    /// The short hash of the commit an amend session will rewrite —
    /// the plate names the target while the user types. Rides the
    /// same lifecycle as `commitIsAmend` (set together, reset
    /// together); empty for plain commits.
    private var commitAmendTarget = ""
    private let searchResults = SearchResultsWindow()
    /// The search space's full-width header — a passive mirror of
    /// searchResults' input/plate state (the status bar's
    /// commandSource pattern, its second instance). Never focused
    /// (Space.focusable filters it); rendered above the static
    /// tree|preview split (ADR 0004); drives the scan's spinner
    /// animation (the renderer owns it).
    private let searchBar = SearchBarWindow()
    private let preview = PreviewWindow()
    private let command = CommandWindow()
    private let terminalWindow = TerminalWindow()

    init(filePath: String? = nil) {
        let editorSpace = Space(id: "editor", delegate: self)
        editorSpace.addWindow("fileExplorer", fileExplorer)
        editorSpace.addWindow("tabBar", tabBar)
        editorSpace.addWindow("editor", editor)
        editorSpace.addWindow("gitPanel", gitPanel)
        editorSpace.addWindow("gitBranches", gitBranches)
        editorSpace.addWindow("gitLog", gitLog)
        editorSpace.addWindow("command", command)
        editorSpace.addWindow("commit", commitWindow)
        editorSpace.addWindow("terminal", terminalWindow)
        editorSpace.addWindow("statusBar", statusBar)

        let searchSpace = Space(id: "search", delegate: self)
        searchSpace.addWindow("searchBar", searchBar)
        searchSpace.addWindow("searchResults", searchResults)
        searchSpace.addWindow("preview", preview)
        searchSpace.addWindow("statusBar", statusBar)
        searchBar.source = searchResults

        spaces.addSpace(editorSpace)
        spaces.addSpace(searchSpace)
        spaces.switchTo("editor")

        tabBar.tabsSource = editor

        var startDir = FileManager.default.currentDirectoryPath
        if let path = filePath, isDirectory(path) {
            // The CLI argument may be relative (`swim .`); the LSP root and
            // explorer paths must be absolute.
            startDir = BufferManager.normalize(path)
        }

        var fileToOpen: String?
        if let path = filePath, !isDirectory(path) {
            fileToOpen = path
            editor.openFile(path)
        } else {
            // No file argument (or a directory like `swim .`): keep the
            // editor closed — the explorer fills the terminal until the
            // user opens a concrete file. A pristine [No Name] tab waits
            // behind it and is replaced by the first opened file.
            editor.newFile()
        }
        updateStatusBar()

        fileExplorer.visible = true
        editor.visible = fileToOpen != nil
        tabBar.visible = fileToOpen != nil
        statusBar.visible = true
        fileExplorer.loadDirectory(startDir)
        // `swim file.swift`: the tree is fresh — point it at the opened
        // file. The reveal itself is DEFERRED to run()'s first frame
        // (bootRevealPending): reveal's view adjustments (the vertical
        // ensureVisible, the horizontal parent anchor) need the
        // window's REAL geometry, and at init time every window is
        // still 0×0 — geometry against zero is what once scrolled the
        // boot tree past its own end.
        bootRevealPending = fileToOpen != nil
        gitPanel.workingDirectory = startDir

        // Initial window stack: explorer at the bottom, editor on top of it
        // when a file was opened from the command line.
        windowStack = [fileExplorer]
        if fileToOpen != nil { windowStack.append(editor) }

        setupLSP(rootPath: startDir)
        fetchGitStats()

        spaces.current.focused = fileToOpen != nil ? editor : fileExplorer
        spaces.current.updateFocusStates()
    }

    func run() {
        terminal.setup()

        if terminal.isTooSmall {
            terminal.restore()
            let msg = "Error: Swim requires a terminal with at least \(Terminal.minimumWidth)x\(Terminal.minimumHeight) size (current \(terminal.width)x\(terminal.height)).\n"
            let bytes = [UInt8](msg.utf8)
            bytes.withUnsafeBufferPointer { ptr in
                _ = write(STDERR_FILENO, ptr.baseAddress, bytes.count)
            }
            return
        }

        // The first frame is the terminal-size reaction applied to the
        // startup size — the same pipeline a resize goes through. The
        // boot reveal runs BETWEEN the layout and the paint: the
        // windows now have their real geometry, so the reveal's view
        // adjustments land where the user can see them — the opened
        // file's PARENT directory anchored at the left edge.
        renderer.needsFullRedraw = true
        relayout()
        if bootRevealPending {
            bootRevealPending = false
            revealActiveFileInExplorer()
        }
        spaces.current.update()
        render()

        while running {
            pollLSP()
            pollGitStats()
            tickSpinners()
            // The arrival-requested external-change sweep runs HERE — at
            // the top of an iteration, between keys (the flag may have
            // been set mid-key-handling by the focus funnels). Same
            // doctrine as pollLSP/pollGitStats: consume state, then let
            // input processing act on the freshest world. This caller is
            // the only one that paints after the sweep: no key, no
            // render tail behind it.
            if worldCheckPending {
                worldCheckPending = false
                if !checkTimestamps().isEmpty {
                    spaces.current.update()
                    render()
                }
            }
            if terminal.hasTerminationEvent {
                // Graceful exit on SIGHUP/SIGTERM/SIGINT (terminal
                // closed, kill, external) — through the SAME tail as
                // `:qa`: LSP clients stop()'d, terminal restored.
                // Dying by the default disposition instead would leave
                // the user's shell in raw mode on the alt screen and
                // orphan the language servers.
                terminal.consumeTerminationEvent()
                running = false
            }
            if terminal.hasResizeEvent {
                terminal.consumeResizeEvent()
                if terminal.isTooSmall {
                    // Below the minimum the layout is refused, not
                    // degraded: the overlay replaces the frame and
                    // input keeps working (':q' must still exit). The
                    // overlay repaints on EVERY resize event while
                    // small — event-driven, not per-iteration — so the
                    // message re-centers as the terminal keeps
                    // shrinking; the render() gate (terminalTooSmall)
                    // is what protects the idle loop rate.
                    terminalTooSmall = true
                    renderTooSmallOverlay()
                } else {
                    terminalTooSmall = false
                    relayoutAndRepaint()
                }
            }
            if terminal.bytesAvailable() {
                if let key = Key.parse(from: terminal) {
                    // Consume completed background results before the key
                    // is handled: handlers must act on the freshest state,
                    // otherwise key/result interleaving is nondeterministic
                    // (a navigation move could land on a stale list).
                    spaces.current.pollWindows()
                    // Focus events are not keys in the vim-grammar
                    // sense: they are intercepted before any routing, so
                    // pending normal-mode sequences survive a window
                    // switch mid-sequence, status-bar messages are not
                    // cleared, and no window ever sees them (the built-in
                    // terminal would otherwise forward garbage to its
                    // child). FocusLost is parsed to keep it out of
                    // `.unknown`; nothing in swim reacts to it yet.
                    switch key {
                    case .focusGained: worldCheckPending = true
                    case .focusLost: break
                    default: handleGlobalKey(key)
                    }
                    // The status bar mirrors the focused window (mode,
                    // cursor) — resync after every key so focus moves from
                    // toggles, Tab cycling and space switches are reflected
                    // even when their handlers don't update it themselves.
                    updateStatusBar()
                }
                spaces.current.update()
                render()
            }
        }

        for (_, client) in lspClients { client.stop() }
        terminal.restore()
    }

    /// Overlapping fetches are safe without call-site bookkeeping:
    /// `BackgroundTask` is newest-wins (a start while a fetch runs
    /// queues the latest request and drops the superseded result).
    private func fetchGitStats() {
        let dir = gitPanel.workingDirectory.isEmpty
            ? FileManager.default.currentDirectoryPath
            : gitPanel.workingDirectory
        let filePath = editor.filePath
        gitStatsTask.start {
            let branchResult = Shell.git(["rev-parse", "--abbrev-ref", "HEAD"], workDir: dir)
            guard branchResult.exitCode == 0 else {
                return GitStats(branch: nil)
            }
            let name = branchResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            var stats = GitStats(branch: name.isEmpty ? nil : name)

            let rootResult = Shell.git(["rev-parse", "--show-toplevel"], workDir: dir)
            let root = rootResult.exitCode == 0
                ? BufferManager.normalize(rootResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
                : dir

            let numstat = Shell.git(["diff", "HEAD", "--numstat"], workDir: dir)
            for line in numstat.stdout.split(separator: "\n") {
                let cols = line.split(separator: "\t")
                guard cols.count >= 3 else { continue }
                let a = Int(cols[0]) ?? 0
                let d = Int(cols[1]) ?? 0
                stats.added += a
                stats.deleted += d
                if let filePath, BufferManager.normalize(root + "/" + cols[2]) == filePath {
                    stats.fileAdded = a
                    stats.fileDeleted = d
                }
            }

            // Full status through the shared SwimCore parser: feeds the
            // explorer name marks (every changed file) and the open
            // file's XY class. Porcelain paths are repo-root-relative;
            // `--untracked-files=all` lists each file inside an
            // untracked directory instead of the collapsed `?? dir/`
            // entry — the tree shows files, not the directory mark.
            let porcelain = Shell.git(["status", "--porcelain", "-z", "--untracked-files=all"],
                                      workDir: dir).stdout

            // Two coordinate systems meet here: git reports repo-root-
            // relative paths (root — as git resolves it, possibly past a
            // symlinked cwd), while the explorer tree and editor paths
            // live in the user's view of `dir`. Marks are keyed in the
            // explorer's view — dir + the path's remainder below dir —
            // so both a subdirectory root and a symlinked root resolve;
            // the fallback (dir not under root) keys by the repo path.
            let realRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
            let realDir = URL(fileURLWithPath: dir).resolvingSymlinksInPath().path
            let realFile = filePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
            let subRel: String?
            if realDir == realRoot {
                subRel = ""
            } else if realDir.hasPrefix(realRoot + "/") {
                subRel = String(realDir.dropFirst(realRoot.count))
            } else {
                subRel = nil
            }

            var openXY: (x: Character, y: Character)?
            for entry in Porcelain.parse(porcelain) {
                let key: String?
                if let subRel {
                    if subRel.isEmpty {
                        key = dir + "/" + entry.path
                    } else if entry.path.hasPrefix(subRel.dropFirst() + "/") {
                        key = dir + "/" + String(entry.path.dropFirst(subRel.count))
                    } else {
                        key = nil  // elsewhere in the repo — not in the tree
                    }
                } else {
                    key = root + "/" + entry.path
                }
                if let filePath, let realFile,
                   root + "/" + entry.path == filePath || realRoot + "/" + entry.path == realFile {
                    openXY = (entry.x, entry.y)
                }
                if let key, let cls = entry.changeClass {
                    stats.marks[key] = cls
                }
            }

            guard let filePath, let realFile else { return stats }
            stats.filePath = filePath
            // Pathspec relative to the repo root, resolved through
            // symlinks first (git's root is the resolved one); the
            // view-relative fallback covers roots git reports verbatim.
            guard let rel = realFile.hasPrefix(realRoot + "/")
                ? String(realFile.dropFirst(realRoot.count + 1))
                : filePath.hasPrefix(root + "/") ? String(filePath.dropFirst(root.count + 1)) : nil
            else { return stats }

            // Green in its entirety only when untracked — a staged add
            // is staged through and through (the cached diff covers the
            // whole file), AM keeps its unstaged hunks on the staged base.
            let isNewFile = openXY != nil && openXY!.x == "?" && openXY!.y == "?"
            stats.fileIsNew = isNewFile

            // Untracked files never appear in `git diff` — for the open
            // file show its whole content as additions.
            if let xy = openXY, xy.x == "?" && xy.y == "?",
               let text = try? String(contentsOfFile: filePath, encoding: .utf8),
               !text.isEmpty {
                stats.fileAdded = text.split(separator: "\n", omittingEmptySubsequences: false).count
            }

            // Line-level hunks for the gutter. Unstaged (working tree vs
            // index) is always fetched — a staged add can carry worktree
            // edits on top (AM). Staged hunks are fetched for everything
            // tracked-or-staged; only an untracked file is green in its
            // entirety.
            let spec = ":(top,literal)" + rel
            stats.fileUnstaged = HunkLines.changedLines(
                Shell.git(["diff", "--unified=0", "--", spec], workDir: dir)
                    .stdout.split(separator: "\n", omittingEmptySubsequences: false))
            if !isNewFile {
                stats.fileStaged = HunkLines.changedLines(
                    Shell.git(["diff", "--cached", "--unified=0", "--", spec], workDir: dir)
                        .stdout.split(separator: "\n", omittingEmptySubsequences: false))
            }
            return stats
        }
    }

    /// Every window showing a FileTree tree. The git name-marks fan
    /// out to all of them through one loop — a new tree window
    /// connects by conforming to TreeListWindow and joining this list
    /// (the SpinnerWindow precedent), not by growing this controller.
    private var treeWindows: [TreeListWindow] { [fileExplorer, searchResults] }

    private func pollGitStats() {
        guard let stats = gitStatsTask.consume() else { return }
        var anyChange = false
        if statusBar.branch != stats.branch
            || statusBar.branchAdded != stats.added
            || statusBar.branchDeleted != stats.deleted
            || statusBar.fileAdded != stats.fileAdded
            || statusBar.fileDeleted != stats.fileDeleted {
            statusBar.branch = stats.branch
            statusBar.branchAdded = stats.added
            statusBar.branchDeleted = stats.deleted
            statusBar.fileAdded = stats.fileAdded
            statusBar.fileDeleted = stats.fileDeleted
            statusBar.dirty = true
            anyChange = true
        }

        // Editor git gutter: the fetch ran for one file; the result
        // lands on its tab even when the user switched away mid-fetch
        // (the switch itself started a fresh fetch for the new file).
        if let path = stats.filePath {
            let status = GitLineStatus(isNewFile: stats.fileIsNew,
                                       staged: stats.fileStaged,
                                       unstaged: stats.fileUnstaged)
            if editor.applyGitLineStatus(status, for: path) {
                anyChange = true
            }
        }
        // Git name-coloring marks: one door, every tree window — the
        // file rows color through the shared row pipeline, so the
        // trees look identical by construction.
        for tree in treeWindows {
            if tree.setGitMarks(stats.marks) {
                anyChange = true
            }
        }

        if anyChange {
            spaces.current.update()
            render()
        }
    }

    private func pollLSP() {
        // Debounced semantic tokens refresh after edits
        if let refresh = pendingTokenRefresh, Date().timeIntervalSince1970 >= refresh.earliest {
            pendingTokenRefresh = nil
            if let key = lspClientKey(for: refresh.path),
               let client = lspClients[key], client.isReady {
                client.requestSemanticTokens(uri: fileURI(refresh.path))
            }
        }

        for (_, client) in lspClients {
            if let pending = client.takePendingTokens() {
                let path = pathFromUri(pending.uri)
                guard let target = editor.findBuffer(forNormalizedPath: path) else { continue }
                if editor.applySemanticTokens(pending.tokens, to: target) {
                    spaces.current.update()
                    render()
                }
            }
            for pending in client.takePendingDiagnostics() {
                // A publish tagged with a version older than what we last
                // sent describes superseded content — drop it instead of
                // flashing stale underlines at the user.
                if let version = pending.version,
                   let lastSent = client.lastSentVersion(for: pending.uri),
                   version < lastSent {
                    continue
                }
                let path = pathFromUri(pending.uri)
                guard let target = editor.findBuffer(forNormalizedPath: path) else { continue }
                if editor.applyDiagnostics(pending.diagnostics, to: target) {
                    updateStatusBar()
                    spaces.current.update()
                    render()
                }
            }
            if let result = client.takePendingDefinition() {
                switch result {
                case .notFound:
                    editor.lastError = "No definition found"
                    updateStatusBar()
                    spaces.current.update()
                    render()
                case .found(let definition):
                    performDefinitionJump(definition)
                }
            }
        }
    }

    private func performDefinitionJump(_ definition: LSPDefinition) {
        let path = pathFromUri(definition.uri)
        guard !path.isEmpty else { return }
        // Snapshot at the moment the jump actually happens (not at the
        // gd keypress) — a notFound response leaves the stack clean.
        editor.recordJumpPosition()
        jump(to: path, line: definition.line, colUtf16: definition.charUtf16)
    }

    func requestGoBack(path: String, line: Int, colUtf16: Int) {
        jump(to: path, line: line, colUtf16: colUtf16)
    }

    /// Tab-aware jump: opens or switches to the target file's tab (no reload
    /// of unsaved buffers) and positions the cursor.
    private func jump(to path: String, line: Int, colUtf16: Int) {
        if spaces.current.id != "editor" {
            switchToSpace("editor")
        }
        if path != editor.filePath {
            openFileInEditor(path)
        }
        editor.goToPosition(line: line, colUtf16: colUtf16)
        updateStatusBar()
        spaces.current.update()
        render()
    }

    func requestGoToDefinition(line: Int, charUtf16: Int) {
        guard let path = editor.filePath else {
            editor.lastError = "Unnamed buffer — save the file first"
            return
        }
        // Deliberately the EXISTING session only (no lspClient(for:)
        // restart here): starting servers belongs to the activation
        // funnel alone — a restart from `gd` would create a half-alive
        // session (no didOpen for the document) and a third policy.
        // After a crash+reap this reports "No LSP server…"; the file's
        // next activation restarts and re-didOpens cleanly.
        guard let key = lspClientKey(for: path), let client = lspClients[key] else {
            editor.lastError = "No LSP server for this file type"
            return
        }
        guard client.isReady else {
            editor.lastError = "LSP server is not ready"
            return
        }
        client.requestDefinition(uri: fileURI(path), line: line, character: charUtf16)
    }

    /// The one construction point of LSP document URIs — the mirror of
    /// pathFromUri. Normalizes like the buffer layer: stored buffer
    /// paths are already normalized (BufferManager.openFile), so this is
    /// idempotent for them — and defensive for a future caller passing
    /// a raw path, keeping didOpen/didChange/didClose/gd addressed to
    /// ONE document URI per file (a mismatch would silently drop the
    /// incremental sync). Not percent-encoded — the symmetric decode in
    /// pathFromUri tolerates it; exotic paths are a known shared edge.
    private func fileURI(_ path: String) -> String {
        "file://" + BufferManager.normalize(path)
    }

    private func pathFromUri(_ uri: String) -> String {
        guard uri.hasPrefix("file://") else { return uri }
        if let url = URL(string: uri), url.scheme == "file" {
            return BufferManager.normalize(url.path)
        }
        return BufferManager.normalize(String(uri.dropFirst("file://".count)))
    }

    private var lastSpinnerTick: TimeInterval = 0

    private func tickSpinners() {
        let now = Date().timeIntervalSince1970
        guard now - lastSpinnerTick >= 0.1 else { return }
        var anyDirty = false
        // One loop for every window with something to wait for
        // (SpinnerWindow): a window to tick connects by conforming,
        // not by growing a branch here. Some ticks animate a spinner;
        // others (the panel's refresh) only keep the idle loop alive
        // so the anyDirty block below can consume landed results
        // without a keypress.
        for window in spaces.current.windows.values {
            if let spinner = window as? SpinnerWindow, spinner.spinnerActive {
                spinner.tickSpinner()
                anyDirty = true
            }
        }
        if anyDirty {
            lastSpinnerTick = now
            // Consume landed background results before rendering —
            // without this, results surface only on the next keypress
            // (pollWindows runs in the key branch), and an idle-opened
            // panel/branches list would sit blank until the user
            // types. Polls are cheap mailbox checks when nothing
            // landed.
            spaces.current.pollWindows()
            spaces.current.update()
            render()
        }
    }

    /// Discovers every configured server's executable at launch (the
    /// table's fixed paths, then `which`) but starts NOTHING — servers
    /// start lazily, at the first open of their language's file
    /// (lspClient(for:) — the VSCode/nvim model): RAM only for
    /// languages actually in use. This file knows the PROCEDURE, not
    /// the languages: everything per-language lives in the single
    /// SwimCore table (LSPServers, tested).
    private func setupLSP(rootPath: String) {
        lspRootPath = rootPath
        for spec in LSPServers.all {
            if let path = findExecutable(paths: spec.paths, command: spec.command) {
                lspExecutables[spec.key] = path
            }
        }

        if let filePath = editor.filePath {
            notifyLSPFileOpen(filePath)
        }
    }

    /// The client for a server key, starting it on first use: the
    /// didOpen that triggered the start rides LSPClient's own
    /// pre-initialize queue (pendingDidOpens), so the call site needs
    /// no readiness dance. nil — no executable was found at launch, so
    /// "No LSP server for this file type" stays accurate. A server
    /// stays up once started (its reaping path is unchanged).
    private func lspClient(for key: String) -> LSPClient? {
        if let client = lspClients[key] { return client }
        guard let path = lspExecutables[key],
              let spec = LSPServers.spec(forKey: key) else { return nil }
        let client = LSPClient()
        client.start(
            executable: path,
            arguments: spec.arguments,
            rootUri: fileURI(lspRootPath),
            initializationOptions: spec.initializationOptions
        )
        LSPServerSetup.postStart(serverKey: key, client: client, rootPath: lspRootPath)
        lspClients[key] = client
        return client
    }

    private func isDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    /// Discovery shared by every server row: candidate absolute paths
    /// first, then the `which` fallback (its result can be a symlink or
    /// live outside the fixed list — start() re-checks executability).
    private func findExecutable(paths: [String], command: String) -> String? {
        for path in paths {
            if FileManager.default.fileExists(atPath: path) {
                return path
            }
        }
        let which = Shell.run(executable: "/usr/bin/which", args: [command]).stdout
        let result = which.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }

    /// Which language server owns this file — the executable-target
    /// seam over the single SwimCore wiring table (LSPServers).
    private func lspClientKey(for filePath: String) -> String? {
        LSPServers.serverKey(forPath: filePath)
    }

    private func notifyLSPFileOpen(_ path: String) {
        guard let key = lspClientKey(for: path),
              let client = lspClient(for: key),
              !editor.tabs.active.lspOpened,
              let text = editor.buffer,
              text.totalLength < 5_000_000 else { return }
        editor.tabs.active.lspOpened = true
        let normalized = BufferManager.normalize(path)
        let uri = fileURI(normalized)
        let langId = LSPServers.languageId(forPath: normalized)
        client.openDocument(uri: uri, languageId: langId, text: text.getAllText())
    }

    private func handleGlobalKey(_ key: Key) {
        if editor.lastError != nil { editor.lastError = nil }
        // The window that owns the command line consumes every key while
        // it is being typed (focus cannot change mid-command).
        if let owner = commandModeWindow {
            var isEnter = false
            if case .enter = key { isEnter = true }
            let pathBefore = editor.filePath
            _ = owner.handleCommandModeKey(key)
            // A command like `:e` may have opened a file while the editor
            // was hidden or another space was active — reveal it now.
            if isEnter, owner === editor, case .normal = editor.mode,
               editor.filePath != nil, editor.filePath != pathBefore {
                if !editor.visible { ensureEditorVisible() }
                if spaces.current.id != "editor" { switchToSpace("editor") }
                focus(editor)
            }
            updateStatusBar()
            if owner === editor { notifyLSPChange() }
            return
        }

        // Global hotkeys are consumed by the application in full; the
        // window never sees the key. Any such interception kills the
        // editor's pending normal sequence: `d Ctrl+G … d` must not
        // produce an unexpected `dd` (a leak class bypassing
        // handleKey; the same principle as the paste interception in
        // EditorWindow.handleKey).
        if handleGlobalOnly(key) {
            editor.interruptPending()
            return
        }

        // Tab cycles focus, but only from modes that don't take text:
        // insert (editor, search query, branch filter, commit message)
        // and command modes consume it, and the terminal types it
        // literally.
        if case .tab = key, spaces.current.focused !== terminalWindow,
           let focused = spaces.current.focused,
           focused.mode == .menu || focused.mode == .normal {
            cycleFocus()
            editor.interruptPending()
            return
        }

        if case .char(":") = key, canOpenCommandLine() {
            // The editor's enterCommandMode resets pending itself —
            // the command line is opened from here too, bypassing handleKey
            openCommandLine()
            return
        }

        let focused = spaces.current.focused ?? editor
        // The key goes to another window — the editor never saw it, its
        // sequence must die (`d Tab … d` does not produce dd)
        if focused !== editor { editor.interruptPending() }
        if focused.handleKey(key) {
            if focused === editor {
                updateStatusBar()
                notifyLSPChange()
            }
        } else if case .escape = key, focused !== editor {
            closeWindow(focused)
        }
    }

    /// Global hotkeys consumed by the application BEFORE dispatch to
    /// windows (false — the key falls through). Factored into a
    /// bool form: the single "consumed globally" point in
    /// handleGlobalKey resets the editor's pending.
    private func handleGlobalOnly(_ key: Key) -> Bool {
        switch key {
        case .ctrl("e"):
            toggleFileExplorer()
            return true
        case .ctrl("g"):
            toggleGitPanel()
            return true
        case .ctrl("b"):
            toggleGitBranches()
            return true
        case .ctrl("u"):
            // The log's global toggle — not Ctrl+N: terminal emulators
            // commonly claim that one at their own level (VS Code's
            // new file, GNOME's new window) and swim would never see
            // the byte. Ctrl+U's only swim binding was the terminal's
            // half-page scroll, removed as an inconvenient granularity
            // between the line and the page steps — and the terminal
            // is a command runner with swim's own line editor, so no
            // readline loses anything either way.
            toggleGitLog()
            return true
        case .ctrl("o"):
            // Git pull from any window (the same funnel as the git
            // panel's old `p`): output, credentials and the finished
            // hook all come with the command window.
            runGitCommand(label: "git pull", args: ["pull"])
            return true
        case .ctrl("p"):
            runGitCommand(label: "git push", args: ["push"])
            return true
        case .ctrl("y"):
            copyCurrentBranchToClipboard()
            return true
        case .ctrlShift("y"):
            copyLastCommitMessageToClipboard()
            return true
        case .ctrlShift("f"):
            // The advanced search wizard (query → extensions → case).
            // Ctrl+Shift+F needs the terminal's key-modifier protocol
            // to arrive as .ctrlShift (the Ctrl+Shift+Y precedent); a
            // legacy terminal collapses the byte to Ctrl+F and
            // toggles the plain search instead — `a` in the search
            // window's menu is the protocol-free twin, and the README
            // says so.
            openSearchSpace(advanced: true)
            return true
        case .ctrl("f"):
            toggleSearch()
            return true
        case .ctrl("t"):
            toggleTerminal()
            return true
        case .ctrl("c"):
            running = false
            return true
        case .ctrl("x"):
            if let focused = spaces.current.focused, focused !== editor,
               focused !== statusBar, focused !== tabBar {
                closeWindow(focused)
            } else if editor.visible {
                closeCurrentTab(force: false)
            }
            return true
        case .ctrl("z"):
            if editor.visible {
                closeOtherTabs()
            }
            return true
        case .ctrl("s"):
            if spaces.current.focused !== editor {
                toggleHalfScreen()
                return true
            }
            return false
        case .ctrl("w"):
            if maximized != nil || spaces.current.focused !== editor {
                toggleMaximize()
                return true
            }
            return false
        default:
            return false
        }
    }

    /// `:` opens the command line on the focused window — allowed when
    /// that window supports command mode and is not taking text (insert
    /// mode types `:` literally). Windows without command mode (the
    /// terminal, passive panels) never open it.
    private func canOpenCommandLine() -> Bool {
        guard let focused = spaces.current.focused,
              focused.availableModes.contains(.command) else { return false }
        return focused.mode != .insert
    }

    /// Enters command mode on the focused window: the command line is
    /// owned by that window — `:q` closes it, an editor's `:w` saves it.
    /// The focused window keeps focus and its place on the stack; the
    /// command is typed through the status bar.
    private func openCommandLine() {
        spaces.current.focused?.enterCommandMode()
        updateStatusBar()
    }

    /// Closes a window (`:q`, Ctrl+X, Esc): pops it from the window stack
    /// and reveals the window beneath. The editor closes tab by tab and only
    /// leaves the stack when its last tab is closed. Popping the last window
    /// quits the app.
    private func closeWindow(_ window: Window, force: Bool = false) {
        guard window !== statusBar, window !== tabBar else { return }
        if maximized != nil { restoreMaximized() }

        var target = window
        if spaces.current.id != "editor" {
            // The search space closes as one unit — back to the editor-space
            // window stack, where the search window sits on top.
            switchToSpace("editor")
            target = searchResults
        }

        if target === editor {
            if editor.visible { closeCurrentTab(force: force) }
            return
        }
        // Closing the command window while git waits for a credential —
        // cancel the operation instead of leaving it hanging forever.
        if target === command { command.cancelPendingCredential() }
        popWindow(target)
    }

    /// `:q` / `:bd` close the focused window — always the stack top.
    private func closeFocusedWindow(force: Bool) {
        guard let focused = spaces.current.focused,
              focused !== statusBar, focused !== tabBar else { return }
        closeWindow(focused, force: force)
    }

    /// Pops a window off the stack, hides it, and hands focus to the window
    /// beneath (the new stack top). An empty stack exits the app.
    private func popWindow(_ window: Window) {
        removeFromStack(window)
        window.visible = false
        if window === editor { tabBar.visible = false }
        if halfScreenWindow === window { halfScreenWindow = nil }
        guard focusStackTop() else {
            running = false
            return
        }
        spaces.current.updateFocusStates()
        relayout()
        updateStatusBar()
    }

    /// Raises a window to the top of the stack (opening or re-opening it).
    private func pushWindow(_ window: Window) {
        removeFromStack(window)
        windowStack.append(window)
    }

    private func removeFromStack(_ window: Window) {
        windowStack.removeAll { $0 === window }
    }

    /// Focuses the stack top. Returns false when the stack is empty.
    @discardableResult
    private func focusStackTop() -> Bool {
        guard let top = windowStack.last else { return false }
        spaces.current.focused = top
        // Arrival at the editor = the user is about to look at buffers:
        // request the external-change sweep (executed at the loop top,
        // never here — see worldCheckPending). Closing a window pops
        // through this funnel, which is exactly the agent-in-the-built-
        // in-terminal case: Esc the terminal, land on the editor, sync.
        if top === editor { worldCheckPending = true }
        return true
    }

    /// Focusing a window raises it to the top of the window stack, so the
    /// focused window is always the stack top and closing pops exactly it.
    private func focus(_ window: Window) {
        pushWindow(window)
        spaces.current.focused = window
        spaces.current.updateFocusStates()
        if window === editor { worldCheckPending = true }
    }

    /// Ctrl+Y — the current branch name to the clipboard (OSC52), from
    /// any window. Same guards as the git panel's old `Y`: an empty
    /// name or "not a git repo" means there is nothing to copy.
    private func copyCurrentBranchToClipboard() {
        let branch = gitPanel.currentBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !branch.isEmpty, branch != "not a git repo" else { return }
        Terminal.shared.osc52Copy(branch)
    }

    /// Ctrl+Shift+Y — the last commit's message to the clipboard
    /// (OSC52), from any window. The FULL body (`%B` — the log's `Y`
    /// convention), not just the subject line. The branch copy's
    /// silence: outside a repository or on an unborn HEAD there is
    /// nothing to copy (git refuses `show HEAD`, the guard eats it).
    /// `show -s` is a one-commit read — milliseconds, the sync call
    /// precedent is the merge-conflict probe.
    private func copyLastCommitMessageToClipboard() {
        let dir = gitPanel.workingDirectory.isEmpty
            ? FileManager.default.currentDirectoryPath
            : gitPanel.workingDirectory
        let result = Shell.git(["show", "-s", "--format=%B", "HEAD"], workDir: dir)
        guard result.exitCode == 0 else { return }
        let message = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return }
        Terminal.shared.osc52Copy(message)
    }

    private func toggleFileExplorer() {
        if maximized != nil {
            restoreMaximized()
            relayout()
        }
        // Without an editor there is nothing else to show — keep the explorer.
        guard editor.visible || !fileExplorer.visible else { return }
        fileExplorer.visible = !fileExplorer.visible
        if fileExplorer.visible {
            // Re-opened after being closed while another file became
            // active (reveals skip a closed explorer) — sync the tree to
            // the current file instead of showing a stale selection.
            revealActiveFileInExplorer()
            focus(fileExplorer)
        } else {
            popWindow(fileExplorer)
            return
        }
        relayout()
    }

    private func toggleGitPanel() {
        if maximized != nil { restoreMaximized() }
        gitPanel.visible = !gitPanel.visible
        if gitPanel.visible {
            // A diff left open when the panel was closed (`:q`, Ctrl+X)
            // would show stale content on reopen — return to the list.
            gitPanel.closeDiffView()
            // Same for the previous visit's rows: the cleared body +
            // loading spinner replace a stale list that the landing
            // fetch would visibly shove around (files inserting above
            // the old commits section).
            gitPanel.prepareOpen()
            gitPanel.refresh()
            // Opening the panel signals interest in git state — the
            // decorations (gutter lines, explorer marks) may be stale
            // after changes made outside swim.
            fetchGitStats()
            focus(gitPanel)
        } else {
            popWindow(gitPanel)
            return
        }
        relayout()
    }

    /// Ctrl+B — the branch picker toggle: closes when open, otherwise
    /// a fresh picker (empty filter, insert mode, reloaded list).
    private func toggleGitBranches() {
        if gitBranches.visible {
            popWindow(gitBranches)
            return
        }
        openGitBranches()
    }

    /// Opens the branch picker: fresh list, cursor on the newest
    /// branch (menu mode) — a branch may have moved since the last
    /// visit. Branch operations live here only — the git panel does
    /// not duplicate them.
    private func openGitBranches() {
        if maximized != nil { restoreMaximized() }
        if spaces.current.id != "editor" { switchToSpace("editor") }
        gitBranches.prepare(workingDirectory: gitPanel.workingDirectory.isEmpty
            ? FileManager.default.currentDirectoryPath
            : gitPanel.workingDirectory)
        gitBranches.visible = true
        focus(gitBranches)
        relayout()
    }

    /// Ctrl+U — the git log toggle: closes when open, otherwise a
    /// fresh log (empty queries, first page, menu mode, cursor on
    /// HEAD). The window is the git panel's former "Recent commits"
    /// section grown into its own domain: history browsing, message
    /// and hash search, read-only commit diffs. A MAXIMIZED log is
    /// restored BEFORE the close — popWindow alone would leave the
    /// maximize state pointing at an invisible window with its hidden
    /// victims still hidden (the file explorer toggle guards the same
    /// way).
    private func toggleGitLog() {
        if maximized != nil { restoreMaximized() }
        if gitLog.visible {
            popWindow(gitLog)
            return
        }
        openGitLog()
    }

    /// Opens the git log window (`Ctrl+U`, and `:log` — the command is
    /// open-only like `:terminal`, it never closes what it names).
    /// Fresh session every open — a commit may have landed since the
    /// last visit.
    private func openGitLog() {
        if maximized != nil { restoreMaximized() }
        if spaces.current.id != "editor" { switchToSpace("editor") }
        gitLog.prepare(workingDirectory: gitPanel.workingDirectory.isEmpty
            ? FileManager.default.currentDirectoryPath
            : gitPanel.workingDirectory)
        gitLog.visible = true
        focus(gitLog)
        relayout()
    }

    private func toggleSearch() {
        if maximized != nil { restoreMaximized() }
        if spaces.current.id == "search" {
            switchToSpace("editor")
            focusStackTop()
            spaces.current.updateFocusStates()
        } else {
            openSearchSpace(advanced: false)
        }
    }

    /// The search space's single open path — the plain Ctrl+F
    /// toggle's open half and the advanced wizard's Ctrl+Shift+F both
    /// come through here. The maximize preamble mirrors every other
    /// open/toggle site; the ALREADY-OPEN restart (Ctrl+Shift+F in
    /// the search space) lays out explicitly when it restored —
    /// `restoreMaximized` alone flips visibility with stale
    /// rectangles (recalculateLayout re-expands a maximized window
    /// only while the state exists), and this path deliberately
    /// skips `switchToSpace` (already there — no redundant relayout
    /// when nothing was restored).
    private func openSearchSpace(advanced: Bool) {
        var restoredMaximize = false
        if maximized != nil {
            restoreMaximized()
            restoredMaximize = true
        }
        searchResults.visible = true
        preview.visible = true
        searchBar.visible = true
        if spaces.current.id != "search" {
            switchToSpace("search")
        } else if restoredMaximize {
            relayout()
        }
        let cwd = gitPanel.workingDirectory.isEmpty
            ? FileManager.default.currentDirectoryPath
            : gitPanel.workingDirectory
        searchResults.reopen(workingDirectory: cwd,
                             prefillQuery: advanced
                                ? nil
                                : (editor.searchQuery.isEmpty ? nil : editor.searchQuery),
                             advanced: advanced)
        focus(searchResults)
    }

    private func toggleTerminal() {
        if terminalWindow.visible {
            popWindow(terminalWindow)
            return
        }
        openTerminal()
    }

    private func openTerminal() {
        if maximized != nil { restoreMaximized() }
        if spaces.current.id != "editor" { switchToSpace("editor") }
        let cwd = gitPanel.workingDirectory.isEmpty
            ? FileManager.default.currentDirectoryPath
            : gitPanel.workingDirectory
        terminalWindow.prepare(workingDirectory: cwd)
        terminalWindow.visible = true
        focus(terminalWindow)
        relayout()
    }

    private func switchToSpace(_ spaceId: String) {
        if spaceId == "editor" {
            // Search windows only exist inside the search space — they never
            // belong to the editor-space window stack.
            removeFromStack(searchResults)
            removeFromStack(preview)
        }
        spaces.switchTo(spaceId)
        relayout()
    }

    private func cycleFocus() {
        let focusable = stackOrdered(spaces.current.focusable())
        guard focusable.count > 1 else { return }
        guard let currentIdx = focusable.firstIndex(where: { $0 === spaces.current.focused }) else { return }
        focus(focusable[(currentIdx + 1) % focusable.count])
        spaces.markAllDirty()
    }

    /// Deterministic focus order: windows bottom-to-top of the stack, then
    /// anything not tracked by the stack (none in practice).
    private func stackOrdered(_ windows: [Window]) -> [Window] {
        var rank: [ObjectIdentifier: Int] = [:]
        for (idx, window) in windowStack.enumerated() {
            rank[ObjectIdentifier(window)] = idx
        }
        return windows.sorted {
            let a = rank[ObjectIdentifier($0)] ?? .max
            let b = rank[ObjectIdentifier($1)] ?? .max
            return a < b
        }
    }

    private func toggleHalfScreen() {
        if maximized != nil { restoreMaximized() }
        guard let target = spaces.current.focused,
              target !== statusBar, target !== tabBar else { return }
        halfScreenWindow = halfScreenWindow === target ? nil : target
        relayout()
    }

    private func halfScreenRole() -> HalfScreenWindow {
        guard let window = halfScreenWindow else { return .none }
        if window === fileExplorer { return .explorer }
        if window === gitPanel { return .git }
        if window === gitBranches { return .branches }
        if window === gitLog { return .log }
        if window === command || window === commitWindow { return .command }
        if window === terminalWindow { return .terminal }
        if window === searchResults { return .searchResults }
        if window === preview { return .preview }
        return .none
    }

    private func toggleMaximize() {
        if maximized != nil {
            restoreMaximized()
            relayout()
            return
        }
        guard let target = spaces.current.focused,
              target !== statusBar, target !== searchBar else { return }
        maximized = target
        // The search bar stays visible under maximize — it is the
        // search chrome's ONLY renderer (the input row, the hint,
        // the caret, the plate): hiding it would blind insert-mode
        // typing and drop the caret. It joins the status bar's
        // chrome exclusion; it can never be the target anyway (a
        // passive mirror, never focused).
        maximizeHidden = spaces.current.visibleWindows.filter {
            $0 !== target && $0 !== statusBar && $0 !== searchBar
        }
        for window in maximizeHidden {
            window.visible = false
        }
        relayout()
    }

    private func restoreMaximized() {
        for window in maximizeHidden {
            window.visible = true
        }
        maximizeHidden = []
        maximized = nil
    }

    /// The single reaction to a geometry change: rebuild every window's
    /// rectangle for the current terminal size and mark both spaces'
    /// windows dirty (a resized window revisited later must not paint a
    /// stale frame). Shared by every layout-moving event — panel
    /// toggles, half-screen switches, maximize — and by the two
    /// terminal-size reactions below. Repainting is left to the caller:
    /// key-driven callers ride the input branch's frame tail.
    private func relayout() {
        recalculateLayout()
        spaces.markAllDirty()
    }

    /// The full terminal-size reaction: the screen SHAPE changed, so the
    /// renderer must forget its previous frame, and the repaint cannot
    /// wait for the input branch's tail — a resize arrives with no key
    /// behind it. Serves the run loop's resize branch and the first
    /// frame. Content-only refreshes (pollGitStats/pollLSP) deliberately
    /// do not use it: they change no geometry and diff-paint cheaply.
    private func relayoutAndRepaint() {
        renderer.needsFullRedraw = true
        relayout()
        spaces.current.update()
        render()
    }

    private func recalculateLayout() {
        let layout = LayoutManager.calculate(
            terminalWidth: terminal.width,
            terminalHeight: terminal.height,
            space: spaces.current.id,
            showExplorer: fileExplorer.visible,
            showEditor: editor.visible,
            showGit: gitPanel.visible,
            showBranches: gitBranches.visible,
            showLog: gitLog.visible,
            showCommand: command.visible || commitWindow.visible,
            showTerminal: terminalWindow.visible,
            showTabBar: editor.visible && tabBar.visible,
            halfScreen: halfScreenRole()
        )

        fileExplorer.resize(x: layout.explorer.x, y: layout.explorer.y, width: layout.explorer.width, height: layout.explorer.height)
        tabBar.resize(x: layout.tabbar.x, y: layout.tabbar.y, width: layout.tabbar.width, height: layout.tabbar.height)
        editor.resize(x: layout.editor.x, y: layout.editor.y, width: layout.editor.width, height: layout.editor.height)
        gitPanel.resize(x: layout.git.x, y: layout.git.y, width: layout.git.width, height: layout.git.height)
        gitBranches.resize(x: layout.branches.x, y: layout.branches.y, width: layout.branches.width, height: layout.branches.height)
        gitLog.resize(x: layout.log.x, y: layout.log.y, width: layout.log.width, height: layout.log.height)
        searchResults.resize(x: layout.searchResults.x, y: layout.searchResults.y, width: layout.searchResults.width, height: layout.searchResults.height)
        searchBar.resize(x: layout.searchBar.x, y: layout.searchBar.y, width: layout.searchBar.width, height: layout.searchBar.height)
        preview.resize(x: layout.preview.x, y: layout.preview.y, width: layout.preview.width, height: layout.preview.height)
        command.resize(x: layout.command.x, y: layout.command.y, width: layout.command.width, height: layout.command.height)
        commitWindow.resize(x: layout.command.x, y: layout.command.y, width: layout.command.width, height: layout.command.height)
        terminalWindow.resize(x: layout.terminal.x, y: layout.terminal.y, width: layout.terminal.width, height: layout.terminal.height)
        statusBar.resize(x: layout.status.x, y: layout.status.y, width: layout.status.width, height: layout.status.height)

        if let maximized {
            // A maximized SEARCH window sits below the search bar —
            // the identity chain (the maximized window is
            // searchResults or preview, both below the bar; the bar
            // is never a maximize target). A dangling `maximized`
            // across a space switch (Enter on a result while
            // maximized switches without restoring — benign, re-entry
            // restores first) keeps its identity and stays invisible
            // in the other space, so the reserve stays correct and
            // harmless. Any other maximized window takes the full
            // screen as before.
            let topInset = (maximized === searchResults || maximized === preview)
                ? LayoutManager.searchBarHeight : 0
            maximized.resize(x: 0, y: topInset, width: terminal.width, height: max(1, terminal.height - 1 - topInset))
        }
    }

    /// Shows the editor (and tab bar) when a file gets opened or the user
    /// explicitly requests another panel while the editor is still closed.
    private func ensureEditorVisible() {
        guard !editor.visible else { return }
        editor.visible = true
        tabBar.visible = true
        pushWindow(editor)
        recalculateLayout()
    }

    /// The window currently owning the command line. Only the focused
    /// window can enter command mode and focus cannot change while the
    /// command is being typed, so at most one visible window is in
    /// command mode.
    private var commandModeWindow: Window? {
        spaces.current.visibleWindows.first { $0.mode == .command }
    }

    private var terminalTooSmall = false

    /// The too-small state's frame: wipe the last real frame and center
    /// the message. Buffered through Terminal's append pipeline — one
    /// flush, one write(2), no intermediate byte arrays — and
    /// deliberately outside the diff renderer: there is nothing to
    /// diff against; recovery goes through relayoutAndRepaint, whose
    /// needsFullRedraw makes the first real frame paint from scratch.
    private func renderTooSmallOverlay() {
        renderer.needsFullRedraw = true
        // Two lines: the caption, then the numbers. A single combined
        // line would truncate the numbers first — exactly on the
        // narrowest terminals, where the user needs them most; split,
        // the full line fits from ~37 columns and both sizes stay
        // readable down to ~28 (the "at least" tail clips first). The
        // current size tells the user how far to stretch; without it
        // the message demands an unseen target.
        let caption = "Terminal too small"
        let numbers = "current \(terminal.width)x\(terminal.height), required \(Terminal.minimumWidth)x\(Terminal.minimumHeight) at least"
        // SGR reset first — direct writes inherit the terminal's pen,
        // and the last real frame can end on a cell whose fg equals its
        // bg (editor padding cells do): without the reset, 2J would
        // flood the screen with that background and the message would
        // be written invisible. Default colors are always readable.
        terminal.resetAttributes()
        terminal.eraseScreen()
        terminal.showCursor(false)
        // moveCursor takes 0-based coordinates; the two-line block is
        // centered as a unit — top row (h-2)/2, each line (w-len)/2
        // (the lines are ASCII: character count is cell count). A
        // zero-size report (a minimized window) clamps to the home
        // position — the terminal clips what it cannot show, including
        // the second row when the height is nearly gone.
        let row = max(0, (terminal.height - 2) / 2)
        terminal.moveCursor(row: row, col: max(0, (terminal.width - caption.count) / 2))
        terminal.writeString(caption)
        terminal.moveCursor(row: row + 1, col: max(0, (terminal.width - numbers.count) / 2))
        terminal.writeString(numbers)
        terminal.flush()
        // The overlay left the terminal pen at the reset defaults —
        // resync the renderer's tracker to the same baseline (see
        // notePenResetToDefaults). Empirically dormant with today's
        // frame patterns (the stale tracker mismatches the recovery's
        // early cells, and the emissions resync it anyway) — this is
        // invariant insurance: whoever writes behind the renderer's
        // back must tell it what the pen is now.
        renderer.notePenResetToDefaults()
    }

    private func render() {
        // Content renders are suppressed while the too-small overlay
        // owns the screen: pollers and key handlers all funnel here,
        // and none of them may paint a degenerate frame over it.
        guard !terminalTooSmall else { return }
        // Each visible window may own a typing surface (editor insert
        // caret, status-bar command caret) and provides the terminal
        // cursor for it; by focus rules at most one is active.
        let cursorInfo = spaces.current.visibleWindows.compactMap { $0.cursorRenderInfo() }.last
        renderer.render(windows: spaces.current.visibleWindows, cursorInfo: cursorInfo)
    }

    private func updateStatusBar() {
        // The mode label and command text come from the window that owns
        // the command line, else from the focused window; cursor stats
        // come from the focused editor when one has focus (main or
        // commit), else from the main editor.
        let focused = spaces.current.focused
        let modeSource = commandModeWindow ?? focused ?? editor
        let statsSource = (focused is EditorWindow) ? (focused as! EditorWindow) : editor
        statusBar.commandSource = modeSource
        if focused is EditorWindow || focused == nil {
            if let diag = editor.cursorDiagnostic() {
                statusBar.diagnosticMessage = (text: diag.message, severity: diag.severity)
            } else {
                statusBar.diagnosticMessage = nil
            }
        } else {
            statusBar.diagnosticMessage = nil
        }
        statusBar.cursorLine = statsSource.cursorLine
        statusBar.cursorCol = statsSource.statusCursorCol
        statusBar.totalLines = statsSource.buffer?.lineCount ?? 0
        if let path = statsSource.filePath {
            let ext = (path as NSString).pathExtension
            statusBar.fileType = ext.isEmpty ? "" : "[\(ext)]"
        } else {
            statusBar.fileType = ""
        }
        statusBar.errorMessage = editor.lastError
        tabBar.dirty = true
        statusBar.dirty = true
    }

    func handleEditorCommand(_ cmd: String) {
        switch cmd {
        case "quit", "q", "bd":
            closeFocusedWindow(force: false)
        case "forcequit", "bd!", "q!":
            closeFocusedWindow(force: true)
        case "wquit":
            closeCurrentTab(force: false)
        case "terminal", "term", "sh":
            openTerminal()
        case "log":
            openGitLog()
        case "qa":
            // vim semantics: refuse to quit all while any tab has unsaved
            // changes; `qa!` discards them.
            if editor.tabs.anyModified {
                editor.lastError = "No write since last change (add ! to force)"
                updateStatusBar()
            } else {
                running = false
            }
        case "qa!":
            running = false
        default:
            break
        }
    }

    private func closeCurrentTab(force: Bool) {
        let wasLast = editor.tabCount == 1
        guard let closed = editor.closeCurrentTab(force: force) else {
            editor.lastError = "No write since last change (add ! to force)"
            updateStatusBar()
            return
        }
        notifyLSPClose(closed.filePath)
        if wasLast {
            // The last tab closed — the editor window pops off the stack and
            // the window beneath is revealed (or the app quits).
            popWindow(editor)
            return
        }
        updateStatusBar()
    }

    private func closeOtherTabs() {
        let (closed, keptModified) = editor.closeOtherTabs()
        for buffer in closed {
            notifyLSPClose(buffer.filePath)
        }
        if closed.isEmpty && keptModified == 0 {
            editor.lastError = "No other tabs"
        } else if keptModified > 0 {
            editor.lastError = "Kept \(keptModified) tab(s) with unsaved changes"
        }
        updateStatusBar()
    }

    func bufferClosed(_ buffer: EditorBuffer) {
        notifyLSPClose(buffer.filePath)
        tabBar.dirty = true
    }

    private func notifyLSPClose(_ filePath: String?) {
        guard let path = filePath,
              let key = lspClientKey(for: path),
              let client = lspClients[key] else { return }
        client.closeDocument(uri: fileURI(path))
    }

    func openFile(_ path: String) {
        openFileInEditor(path)
    }

    func openFileAtLine(_ path: String, line: Int) {
        // The gb snapshot FIRST — it captures the editor's position as
        // it is BEFORE the jump (search-result jumps record like gd,
        // :N and counted Ngg/NG do; the stack lives in the window).
        editor.recordJumpPosition()
        // Switch first: openFileInEditor focuses the editor, and focus must
        // land in the editor space — focusing while the search space is
        // current would leave the editor space's stale focus (explorer).
        if spaces.current.id != "editor" {
            switchToSpace("editor")
        }
        openFileInEditor(path)
        // Show where we are. When the file changed, activeFileChanged
        // already revealed it; this call covers the same-file case (the
        // result lands in the already-active tab — no tab switch, no
        // event) and is a cheap no-op otherwise: the selection
        // re-points, the ancestors are already expanded.
        revealActiveFileInExplorer()
        // goToPosition clamps the line to the buffer (a search index may be
        // stale after edits) and resets the column — a cursorCol carried
        // over from the previous buffer would shift scrollX.
        editor.goToPosition(line: line - 1, colUtf16: 0)
        updateStatusBar()
    }

    private func openFileInEditor(_ path: String) {
        ensureEditorVisible()
        // The LSP didOpen rides activateCurrentTab's activeFileChanged
        // funnel (idempotent per buffer) — no isNew special case here.
        _ = editor.openFile(path)
        editor.dirty = true
        updateStatusBar()
        // Opening a file raises the editor to the top of the stack.
        focus(editor)
    }

    func fileSaved() {
        // The search session's per-file freshness: the saved file may
        // be a leaf of the current results (an O(1) check in the
        // window — nothing runs unless the space is open and the file
        // is in the tree).
        if let path = editor.filePath { searchResults.refreshFileIfInSession(path) }
        fetchGitStats()
    }

    func activeFileChanged() {
        // Every path that makes a file active funnels here (openFile,
        // `:e`'s replaceCurrent, tab switches) — the LSP didOpen rides
        // the same funnel, idempotent per buffer (EditorBuffer.lspOpened).
        // With the lazy start this is what brings a server up for a
        // `:e`-opened file; it also closes the older gap where `:e`
        // files never received didOpen at all (no semantic tokens).
        if let path = editor.filePath { notifyLSPFileOpen(path) }
        fetchGitStats()
        // A tab switch (gt/gT, Ctrl+H/L), a close, `:e` — the active
        // file changed, keep the open explorer tree pointing at it.
        revealActiveFileInExplorer()
    }

    /// Points the open explorer tree at the editor's active file:
    /// `reveal` expands the ancestors and selects the node (paths
    /// outside the tree root are ignored; a collapsed ancestor
    /// re-expands — part of the reveal semantics). The single funnel
    /// for every "current file" event — tab switch/open/close, `:e`,
    /// search and `gd` jumps, startup, explorer reopen. A closed
    /// explorer is never touched: its tree stays frozen and no reveal
    /// work (flatten, lazy ancestor loads) happens while it cannot be
    /// seen — toggleFileExplorer re-syncs on reopen. A [No Name] tab
    /// has no path, nothing to reveal.
    private func revealActiveFileInExplorer() {
        guard fileExplorer.visible, let path = editor.filePath else { return }
        fileExplorer.reveal(path: path)
    }

    /// A stage/unstage/discard from the git panel or a create/delete/
    /// rename in the explorer changed the worktree — refetch the
    /// git-driven decorations (status bar stats, editor gutter lines,
    /// explorer name marks).
    func gitWorktreeChanged() {
        fetchGitStats()
    }

    func requestClose(_ window: Window) {
        closeWindow(window)
    }

    func runGitCommand(label: String, args: [String], then followUp: (label: String, args: [String])?) {
        if maximized != nil { restoreMaximized() }
        // The command window shares the commit editor's layout slot —
        // never show both at once (they would overdraw each other).
        if commitWindow.visible { popWindow(commitWindow) }
        command.workingDirectory = gitPanel.workingDirectory
        command.runCommand(label, args: args, then: followUp)
        focus(command)
        relayout()
    }

    /// Any finished git command (pull, push, commit) may have changed the
    /// repository — refresh the panel so the status list stays truthful,
    /// refetch the git-driven decorations (a commit clears the staged
    /// marks/lines), and sweep clean tabs: a pull merge may have
    /// rewritten their files.
    func gitCommandFinished(_ label: String) {
        fetchGitStats()
        gitPanel.refresh()
        // A command run while the picker stayed open (git panel focused
        // through Tab) may have moved branches — keep the list truthful.
        if gitBranches.visible { gitBranches.refresh() }
        // History is the log window's whole subject: a commit/pull/
        // push/switch changed it. The selection follows its commit by
        // hash where the commit still exists.
        if gitLog.visible { gitLog.refresh() }
        // Shell-return lane of the external-change doctrine (ADR 0001):
        // a merge during pull may have rewritten open files.
        checkTimestamps()
    }

    /// Any finished terminal command may have changed the open file,
    /// renamed something or switched the git branch — resync the status
    /// bar stats (branch/diff, fetched in the background) and the git
    /// panel, the same contract as git commands run through CommandWindow;
    /// the sweep picks up files the command rewrote (e.g. git checkout
    /// typed into the terminal).
    func terminalCommandFinished() {
        fetchGitStats()
        gitPanel.refresh()
        // A `git commit`/`pull` typed into the terminal rewrites
        // history — the log window refreshes with the same contract
        // as git commands run through the command window.
        if gitLog.visible { gitLog.refresh() }
        // Every finished command is vim's `:!cmd` moment: the external
        // world may have rewritten files (a formatter, sed, a checkout)
        // — commands complete asynchronously, possibly while the user
        // already sits in the editor, so this lane cannot be dropped in
        // favor of the focus triggers (ADR 0001).
        checkTimestamps()
    }

    /// A git-panel discard rewrote a working-tree file: reload any clean
    /// editor tab for it (modified buffers keep the user's unsaved
    /// edits), then resync stats and LSP with the new content.
    func fileChangedOnDisk(_ path: String) {
        // Before the tab guard: the file changed on disk regardless of
        // whether a tab holds it — the search session's freshness
        // check is independent of editor tabs.
        searchResults.refreshFileIfInSession(path)
        guard let fresh = editor.tabs.reloadIfClean(path: path) else { return }
        applyBufferReload(fresh)
    }

    /// The [R]eload answer of the changed-on-disk confirm prompt: the
    /// user deliberately discards the active tab's edits. A file gone
    /// from disk cannot be reloaded — the edits stay and the user hears
    /// why (vim's E211).
    func reloadActiveBufferDiscardingEdits() {
        guard let path = editor.filePath else { return }
        guard let fresh = editor.tabs.reloadDiscardingEdits(path: path) else {
            reportError("File no longer exists on disk — edits kept")
            return
        }
        applyBufferReload(fresh)
    }

    /// Common post-reload resync for a swapped-in fresh buffer: repaint,
    /// refresh stats, and hand the LSP server the full new content (a
    /// contentChange without a range replaces the whole document).
    private func applyBufferReload(_ fresh: EditorBuffer) {
        editor.bufferReloaded(fresh)
        editor.dirty = true
        tabBar.dirty = true
        updateStatusBar()
        fetchGitStats()
        guard let path = fresh.filePath,
              let key = lspClientKey(for: path),
              let client = lspClients[key], client.isReady else { return }
        client.reloadDocument(uri: fileURI(path),
                              text: fresh.buffer.getAllText())
    }

    /// The one external-change sweep — vim's `check_timestamps` (ADR
    /// 0001). Reload every clean tab whose file changed on disk
    /// (mtime+size fingerprint; the content comparison in reload
    /// arbitrates false positives) and resync what feeds off the fresh
    /// content (dirty flags, status bar, git stats, LSP). Triggers: OS
    /// focus gained (terminal focus reporting), internal focus arriving
    /// at the editor window, and command completion
    /// (gitCommandFinished / terminalCommandFinished — vim's `:!cmd`
    /// moment). The ACTIVE tab is skipped while the editor holds an
    /// interactive session (`:s//c` confirm, changed-on-disk write
    /// confirm): their pending byte offsets and w/r/q/a semantics live
    /// against the exact instance — a swap underneath would corrupt
    /// them. Non-active tabs reload freely; the skipped tab is caught by
    /// the next trigger once the session ends.
    ///
    /// Deliberately does NOT paint: the command lanes reach this from
    /// `Window.poll()`, which also runs inside `Space.update()` — an
    /// update()/render() call here would reenter that loop mid-iteration
    /// (the iteration tail paints anyway). Only the arrival lane's
    /// caller paints — it has no tail behind it (no key is coming).
    @discardableResult
    private func checkTimestamps() -> [EditorBuffer] {
        let reloaded = editor.tabs.reloadChangedOnDisk(
            skipping: editor.hasInteractiveSession ? editor.tabs.active : nil)
        for fresh in reloaded {
            applyBufferReload(fresh)
        }
        return reloaded
    }

    /// The commit editor's plate — an amend session names its target
    /// (`Amend @ <hash> branch`), so the rewrite is visible while
    /// typing; a plain commit keeps the classic `Commit @ branch`.
    private var commitPlateTitle: String {
        if commitIsAmend {
            let target = commitAmendTarget.isEmpty ? "" : commitAmendTarget + " "
            return " Amend @ \(target)\(gitPanel.currentBranch) "
        }
        return " Commit @ \(gitPanel.currentBranch) "
    }

    func requestCommitMessage(prefill: String, amend: Bool, amendTarget: String) {
        if maximized != nil { restoreMaximized() }
        // Already composing — just refocus, don't wipe the typed message.
        // The latest explicit intent wins: `A` after `c` (or the other
        // way) flips the mode under the existing text; the plate
        // retitles to match.
        if commitWindow.visible {
            commitIsAmend = amend
            commitAmendTarget = amendTarget
            commitWindow.headerPlate = HeaderPlate(text: commitPlateTitle, fg: Theme.orange)
            focus(commitWindow)
            spaces.markAllDirty()
            updateStatusBar()
            return
        }
        commitIsAmend = amend
        commitAmendTarget = amendTarget
        // The commit editor shares the command window's layout slot —
        // never show both at once (they would overdraw each other).
        if command.visible { popWindow(command) }
        commitWindow.newFile()
        // `C`/`A` — prefill with the last commit's message. Inserted as
        // initial content (no undo entry, not modified): `u` can't wipe
        // the template, `:q` stays quota-free. Cursor lands at the end
        // of the text so typing appends.
        if !prefill.isEmpty, let buf = commitWindow.buffer {
            buf.insert(prefill, at: 0)
            let lastLine = buf.lastLineIndex
            commitWindow.goToPosition(line: lastLine, colUtf16: buf.getLine(lastLine).utf16.count)
        }
        commitWindow.mode = .insert
        commitWindow.headerPlate = HeaderPlate(text: commitPlateTitle, fg: Theme.orange)
        commitWindow.visible = true
        focus(commitWindow)
        relayout()
        updateStatusBar()
    }

    /// `:w`/`:wq`/`:x` in the commit editor confirms the commit.
    func requestCommit() {
        guard let buffer = commitWindow.buffer else { return }
        let message = buffer.getAllText().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else {
            reportError("Commit message is empty")
            return
        }
        let amend = commitIsAmend
        commitIsAmend = false
        commitAmendTarget = ""
        closeWindow(commitWindow)
        // Amend rewrites HEAD with the staged state + the edited
        // message (the same funnel: output/errors visible, the
        // post-finish service — stats, panel, mtime-sweep — free).
        let args = amend ? ["commit", "--amend", "-m", message] : ["commit", "-m", message]
        runGitCommand(label: amend ? "git commit --amend" : "git commit", args: args)
    }

    func requestRender() {
        recalculateLayout()
        spaces.current.update()
        render()
    }

    /// Shows a transient red message in the status bar. Reuses the editor's
    /// error slot so the message follows the existing lifecycle: any key
    /// press clears it (see handleGlobalKey).
    func reportError(_ message: String) {
        editor.lastError = message
        updateStatusBar()
    }

    func updatePreview(path: String?, highlightLine: Int) {
        preview.loadFile(path, highlightLine: highlightLine)
    }

    private func notifyLSPChange() {
        guard let path = editor.filePath,
              let key = lspClientKey(for: path),
              let client = lspClients[key] else {
            _ = editor.takeLSPPendingChanges()
            return
        }
        guard client.isReady else {
            if !client.isAlive {
                // Reap before dropping the reference: a rejected-handshake
                // server (or one that crashed after EOF) may still be a
                // running process with open pipes. stop() cancels the read
                // source and SIGTERMs it; without it cleanup rides on Pipe/
                // Process deallocation side effects (stdin EOF closing the
                // server) — works, but implicit and version-dependent.
                client.stop()
                lspClients.removeValue(forKey: key)
                // THEIR documents' didOpen state dies with the client:
                // the next activation lazily starts a fresh server, and
                // these buffers must didOpen to it anew (a stale lspOpened
                // would leave the new server receiving didChanges for
                // documents it never saw opened). Only THIS key's buffers
                // — resetting the others would send duplicate didOpens to
                // their alive servers.
                for tab in editor.tabs.buffers {
                    if let p = tab.filePath, lspClientKey(for: p) == key {
                        tab.lspOpened = false
                    }
                }
                _ = editor.takeLSPPendingChanges()
            }
            return
        }
        let changes = editor.takeLSPPendingChanges()
        guard !changes.isEmpty else { return }
        client.changeDocument(uri: fileURI(path), changes: changes)
        // Positions in the cached semantic tokens are now stale — schedule a
        // debounced semanticTokens/full re-request for this document.
        pendingTokenRefresh = (path: path, earliest: Date().timeIntervalSince1970 + 0.3)
    }
}

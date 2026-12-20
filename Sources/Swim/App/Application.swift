#if canImport(Glibc)
@preconcurrency import Glibc
#elseif canImport(Darwin)
@preconcurrency import Darwin
#endif
@preconcurrency
import Foundation
import SwimCore

@MainActor
class Application: WindowDelegate, LSPClientDelegate, GitManagerDelegate {
    private let terminal = Terminal.shared
    private let spaces = Spaces()
    /// False once a key command or a termination signal asked the editor
    /// to leave; the keys job ends when it sees it.
    private var running = true
    private var lspClients: [String: LSPClient] = [:]
    /// The workspace root given to every lazily started server.
    private var lspRootPath = ""
    /// The debounced semantic-tokens refresh after an edit: one slot, the
    /// last edit wins (scheduleTokenRefresh cancels the wait before it).
    private var tokenRefresh: Task<Void, Never>?
    /// A "the user just arrived" signal is pending: focus events (OS
    /// focus reporting, internal focus landing on the editor window)
    /// only REQUEST the external-change sweep; the event that is being
    /// handled runs it at its tail (sweepWorldIfRequested) — between
    /// handlers, never inside one. `EditorBuffer` is a class: a sweep
    /// executed inside
    /// `focus()` would swap `buffers` slots under code holding
    /// references to the old instances. This is vim's doctrine —
    /// `checktime` from an autocmd is postponed to a harmless moment
    /// (ADR 0001).
    private var worldCheckPending = false
    /// False until the first frame is painted: a result that lands during
    /// boot changes state but must not paint.
    private var booted = false
    private lazy var renderer = Renderer(terminal: terminal)

    /// The one owner of the repository state and the one door to git:
    /// every git-driven surface reads what landed in it — the status
    /// bar's branch and numbers, the panel's list, the log's plate, the
    /// explorer's marks, the editor's gutter.
    private let git: GitManager

    /// The `gd` question being waited for, nil when there is none. Any
    /// key clears it (handleGlobalKey — the one funnel), so an answer is
    /// acted on exactly while the user has done nothing since it was
    /// asked: a jump that lands after the user moved on would land under
    /// their hands — under a modal prompt, a half-typed command, an armed
    /// operator, another window — and everything that makes such a
    /// landing dangerous requires a key. The answer names its question;
    /// one nobody waits for any more is dropped.
    private var pendingDefinition: UUID?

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

    init(filePath: String? = nil, rootContext: RootContext = RootContext(isRoot: false)) {
        // The CLI argument is a user-typed path: resolve it the way a
        // buffer entry does — a leading `~` is the SESSION home (the
        // invoking user's under elevation), not the real uid's passwd
        // entry Foundation's own expansion would use. Expanded and
        // classified ONCE here; the buffer entry re-applies the same
        // idempotent rule.
        let argument = filePath.map { UserHome.expandTilde($0) }
        let argumentIsDirectory = argument.map(PathResolver.isDirectory) ?? false

        // The root is spelled the way every path under it is spelled —
        // through the one normalizer. The working directory arrives
        // PHYSICAL (getcwd: /private/var/… on a Mac, where /var is a
        // symlink); a file opened in it arrives standardized (/var/… —
        // Foundation drops the `/private`), and a reveal compares the two
        // as strings: spelled unlike its files, the root refused every
        // reveal as outside the tree (probed on a Mac: `swim nested/x.txt`
        // never expanded `nested`).
        var startDir = PathResolver.normalize(FileManager.default.currentDirectoryPath)
        if let path = argument, argumentIsDirectory {
            // The CLI argument may be relative (`swim .`); the LSP root and
            // explorer paths must be absolute.
            startDir = PathResolver.normalize(path)
        }
        // Before anything can ask: the owner of the repository state —
        // every git query runs in the launch directory — handed to
        // every window that reads it or runs git, and the root every
        // language server will get. The file opened just below reports
        // through the active-file funnel on the spot, and that report
        // needs both.
        git = GitManager(workingDirectory: startDir)
        git.delegate = self
        statusBar.git = git
        gitPanel.git = git
        gitBranches.git = git
        gitLog.git = git
        command.git = git
        fileExplorer.git = git
        lspRootPath = startDir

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
        searchResults.mirror = searchBar

        spaces.addSpace(editorSpace)
        spaces.addSpace(searchSpace)
        spaces.switchTo("editor")

        tabBar.tabsSource = editor

        var fileToOpen: String?
        if let path = argument, !argumentIsDirectory {
            fileToOpen = path
            editor.openFile(path)
        } else {
            // No file argument (or a directory like `swim .`): keep the
            // editor closed — the explorer fills the terminal until the
            // user opens a concrete file. A pristine [No Name] tab waits
            // behind it and is replaced by the first opened file.
            editor.newFile()
        }
        // The elevated session's persistent signal: the red badge in
        // the status bar, set once (the elevation state cannot change
        // mid-session). No IDENTITY notice — the user typed sudo
        // themselves; a one-shot message would explain their own
        // action back to them (ADR 0005 records it as the rejected
        // alternative). A FUNCTION failure is different: the git
        // bridge's absence surfaces once through the transient error
        // line — a degraded function is an error report, not
        // identity, and takes the channel any startup error would.
        statusBar.isRootSession = rootContext.isRoot
        if rootContext.isGitBridgeDegraded {
            editor.lastError = rootContext.gitBridgeNotice
        }
        updateStatusBar()

        fileExplorer.visible = true
        editor.visible = fileToOpen != nil
        tabBar.visible = fileToOpen != nil
        statusBar.visible = true
        // `swim file.swift`: the tree is fresh — point it at the opened
        // file. The reveal itself is DEFERRED to run()'s first frame
        // (bootRevealPending): reveal's view adjustments (the vertical
        // ensureVisible, the horizontal parent anchor) need the
        // window's REAL geometry, and at init time every window is
        // still 0×0 — geometry against zero is what once scrolled the
        // boot tree past its own end.
        bootRevealPending = fileToOpen != nil

        // Initial window stack: explorer at the bottom, editor on top of it
        // when a file was opened from the command line.
        windowStack = [fileExplorer]
        if fileToOpen != nil { windowStack.append(editor) }

        // With a file opened above, the active-file funnel already asked
        // to decorate it — but nothing is decorated before a status
        // lands, so the repository is read once here either way: the
        // status bar wants the branch with or without an open file.
        git.refresh(inspecting: editor.filePath)

        spaces.current.focused = fileToOpen != nil ? editor : fileExplorer
        spaces.current.updateFocusStates()
    }

    func run() async {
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

        // The input is read from here on — BEFORE the boot, though no key
        // is handled before the first frame. The boot waits on children
        // and may take seconds (the first launch on a Mac: six, while its
        // git shim ran xcodebuild). Keys typed meanwhile would sit in the
        // terminal's buffer and reach the parser back to back, with no
        // gap between them — and an Escape followed within 5 ms is not
        // an Escape (see Key.parse): `Esc : q a ! Enter` typed during the
        // boot came out as one unknown key and `a!` + a split line in the
        // buffer (probed with a slowed git). Read as they arrive, the
        // keys keep their gaps and queue for the keys job, which takes
        // them in order once the editor is up.
        let keys = InputReader.start()

        // Boot work waits on children (see boot): during those waits
        // results may land, and none of them may paint — requestRender
        // holds until the first frame is out.
        await boot()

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
            await revealActiveFileInExplorerNow()
        }
        repaint()
        booted = true

        // Three jobs on this actor, taking turns (an actor runs one job at
        // a time, and none of them suspends in the middle of touching
        // state), each fed by an event of its own:
        //
        //   the keys — the input has its own thread (InputReader), so this
        //   actor never sits in a blocking read; each key is handled to
        //   completion, in order;
        //   the terminal's resizes, and its termination signals — each a
        //   self-pipe read by Dispatch (Terminal.signalEvents).
        //
        // Nothing wakes on a timer to look for work: an idle editor runs
        // no job at all. Whichever job ends first (a quit, a termination
        // signal, end of input) cancels the others.
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.consumeKeys(keys) }
            group.addTask { await self.consumeResizes() }
            group.addTask { await self.consumeTerminationSignals() }
            await group.next()
            group.cancelAll()
        }
        // Every server is stopped and waited for before the terminal is
        // let go: each gets its input closed and SIGTERM, and at most a
        // second before SIGKILL — in parallel, so the exit takes the
        // slowest one, not their sum.
        for (_, client) in lspClients { client.stop() }
        await withTaskGroup(of: Void.self) { group in
            for (_, client) in lspClients {
                group.addTask { await client.settled() }
            }
        }
        terminal.restore()
    }

    /// The keys job: every key the input thread handed over, handled to
    /// completion and in order (the thread started before the boot — see
    /// run). Returns when the input ends or `running` is cleared by a key
    /// command (a quit).
    private func consumeKeys(_ keys: AsyncStream<Key>) async {
        for await key in keys {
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
            // The sweep a key (or a focus funnel inside its handler)
            // requested runs between handlers — never inside one.
            sweepWorldIfRequested()
            // The status bar mirrors the focused window (mode,
            // cursor) — resync after every key so focus moves from
            // toggles, Tab cycling and space switches are reflected
            // even when their handlers don't update it themselves.
            updateStatusBar()
            repaint()
            if !running { break }
        }
    }

    /// The resizes job: one event per burst of SIGWINCH, for as long as the
    /// editor runs.
    private func consumeResizes() async {
        for await _ in terminal.resizes {
            resized()
        }
    }

    /// The termination job: the first SIGHUP/SIGTERM/SIGINT ends the editor
    /// through the same tail as `:qa`.
    private func consumeTerminationSignals() async {
        for await _ in terminal.terminations {
            running = false
            return
        }
    }

    /// The terminal changed size. Below the minimum the layout is refused,
    /// not degraded: the overlay replaces the frame and input keeps working
    /// (`:q` must still exit) — and repaints on every resize while small, so
    /// the message re-centers as the terminal keeps shrinking.
    private func resized() {
        terminal.refreshSize()
        if terminal.isTooSmall {
            terminalTooSmall = true
            renderTooSmallOverlay()
        } else {
            terminalTooSmall = false
            relayoutAndRepaint()
        }
    }

    /// The external-change sweep a focus funnel requested while a handler
    /// ran (focus landing on the editor, a focus-gained event) — between
    /// handlers, never inside one: `EditorBuffer` is a class, and a sweep
    /// inside `focus()` would swap buffer instances under code still
    /// holding them. Vim's `checktime` doctrine (ADR 0001).
    ///
    /// A focus is also the arrival from outside — another terminal,
    /// another tool — so it asks first the one question that costs
    /// nothing: did HEAD move? The sweep runs right after it, and
    /// whatever the sweep finds — a reloaded tab, a changed listing —
    /// asks for the repository itself, a reading the answer then leaves
    /// alone (one arrival, one reading). A finished command needs no
    /// question: it reads the repository whole anyway.
    private func sweepWorldIfRequested() {
        guard worldCheckPending else { return }
        worldCheckPending = false
        git.refreshIfHeadMoved()
        sweepExternalChanges(reads: false)
    }

    /// The one external-change sweep, in the parts every trigger
    /// shares: the open tabs, now, and the explorer's loaded
    /// directories, on their own (their listings wait on git; that part
    /// repaints by itself when it lands).
    ///
    /// The repository is read ONCE per trigger, however many reasons to
    /// read it turn up — and there are three: the trigger itself (a
    /// finished command may have changed anything), a tab the sweep
    /// reloaded (its gutter, the marks, the panel's list), and a
    /// listing of the explorer that changed (a file from outside is new
    /// git state). Whoever asks first reads and the rest stand down —
    /// the manager's own rule (`refresh(inspecting:unlessAskedSince:)`):
    /// a request made since this sweep began stands for them. A second
    /// request on top of one already made is not a second reading's
    /// worth — it only supersedes the first, which then runs to
    /// completion for nothing.
    private func sweepExternalChanges(reads: Bool) {
        let asked = git.generation
        let reloaded = checkTimestamps()
        Task {
            if await fileExplorer.refreshChangedDirectories() {
                git.refresh(inspecting: editor.filePath, unlessAskedSince: asked)
            }
        }
        if reads || !reloaded.isEmpty {
            git.refresh(inspecting: editor.filePath)
        }
    }

    /// The directory the session started in (`swim .` resolves it): the
    /// terminal and the search run here — and so does every git query,
    /// so the manager's directory is the one spelling of it.
    private var startDirectory: String { git.workingDirectory }

    /// The repository's status landed (`GitManager`, see ADR 0007):
    /// the panel rebuilds its list from it, and the log's plate — the
    /// branch it reads as it is drawn — repaints. The status bar waits
    /// for the decorations: its branch and its numbers are then from
    /// one reading.
    func gitStatusDidChange(_ git: GitManager) {
        gitPanel.gitStatusDidChange()
        if gitLog.visible { gitLog.dirty = true }
        requestRender()
    }

    /// Every window showing a FileTree tree. The git name-marks fan
    /// out to all of them through one loop — a new tree window
    /// connects by conforming to TreeListWindow and joining this list
    /// (the connect-by-conforming doctrine), not by growing this
    /// controller.
    private var treeWindows: [TreeListWindow] { [fileExplorer, searchResults] }

    /// The decorations landed: the active tab's line status, every
    /// tree's name marks, and the status bar — which reads them as it
    /// is drawn, next to the branch of the latest status.
    func gitDecorationsDidChange(_ git: GitManager) {
        statusBar.dirty = true

        // Editor git gutter: the read ran for one file; the result
        // lands on its tab even when the user switched away meanwhile
        // (the switch itself started a fresh read for the new file).
        let stats = git.decorations
        if let path = stats.filePath {
            let status = GitLineStatus(isNewFile: stats.fileIsNew,
                                       staged: stats.fileStaged,
                                       unstaged: stats.fileUnstaged)
            editor.applyGitLineStatus(status, for: path)
        }
        // Git name-coloring marks: one door, every tree window — the
        // file rows color through the shared row pipeline, so the
        // trees look identical by construction.
        for tree in treeWindows {
            tree.setGitMarks(stats.marks)
        }
        requestRender()
    }

    // MARK: - LSP results (LSPClientDelegate — each arrives on its own, in order)

    private func scheduleTokenRefresh(path: String, key: String) {
        tokenRefresh?.cancel()
        tokenRefresh = Task { await self.refreshTokensLater(path: path, key: key) }
    }

    /// Waits out the debounce, then asks for fresh semantic tokens —
    /// only if nothing newer was scheduled and the server is ready.
    private func refreshTokensLater(path: String, key: String) async {
        try? await Task.sleep(for: .milliseconds(300))
        guard !Task.isCancelled, let client = lspClients[key], client.isReady else { return }
        client.requestSemanticTokens(uri: fileURI(path))
    }

    func lspClient(_ client: LSPClient, didProvide tokens: [SemanticToken], for uri: String) {
        guard let target = editor.findBuffer(forNormalizedPath: pathFromUri(uri)) else { return }
        if editor.applySemanticTokens(tokens, to: target) {
            requestRender()
        }
    }

    func lspClient(_ client: LSPClient, didPublish diagnostics: [LSPDiagnostic], for uri: String) {
        // Only current publications reach here: the client drops a
        // publish older than the version it last sent.
        guard let target = editor.findBuffer(forNormalizedPath: pathFromUri(uri)) else { return }
        if editor.applyDiagnostics(diagnostics, to: target) {
            updateStatusBar()
            requestRender()
        }
    }

    func lspClient(_ client: LSPClient, didAnswer question: UUID, with result: LSPDefinitionResult) {
        // The answer names its question: it is acted on only while that
        // is the one being waited for. Anything the user did in between
        // (a modal prompt, another window, a half-typed command, an
        // armed operator, a moved cursor) cleared it, and the answer is
        // dropped silently — `gd` again re-asks.
        guard pendingDefinition == question else { return }
        pendingDefinition = nil
        switch result {
        case .notFound:
            editor.lastError = "No definition found"
            updateStatusBar()
        case .found(let definition):
            performDefinitionJump(definition)
        }
        // A jump that landed on the editor requested the external-change
        // sweep (the focus funnel): it runs here, in the job that asked.
        sweepWorldIfRequested()
        repaint()
    }

    private func performDefinitionJump(_ definition: LSPDefinition) {
        let path = pathFromUri(definition.uri)
        guard !path.isEmpty else { return }
        // A recording jump (EditorWindow.recordingJump): the gb return
        // point is the position just before the jump, pushed only once
        // the jump happened.
        editor.recordingJump { jump(to: path, line: definition.line, colUtf16: definition.charUtf16) }
    }

    func requestGoBack(path: String, line: Int, colUtf16: Int) {
        jump(to: path, line: line, colUtf16: colUtf16)
    }

    /// Tab-aware jump: opens or switches to the target file's tab (no reload
    /// of unsaved buffers) and positions the cursor. Returns false when
    /// the target was refused — a directory: the status bar carries the
    /// error, and neither the tab nor the cursor moved.
    @discardableResult
    private func jump(to path: String, line: Int, colUtf16: Int) -> Bool {
        if spaces.current.id != "editor" {
            switchToSpace("editor")
        }
        // A refused target (it became a directory on disk) lands on the
        // status bar — no cursor move for a jump that did not happen.
        if path != editor.filePath, !openFileInEditor(path) {
            repaint()
            return false
        }
        editor.goToPosition(line: line, colUtf16: colUtf16)
        updateStatusBar()
        repaint()
        return true
    }

    /// The document comes from the asking window (an unnamed one is
    /// refused before this is reached); the answer comes back through
    /// lspClient(_:didAnswer:with:), naming the question asked here.
    func requestGoToDefinition(path: String, line: Int, charUtf16: Int) {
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
        let question = UUID()
        pendingDefinition = question
        client.requestDefinition(id: question, uri: fileURI(path), line: line, character: charUtf16)
    }

    /// The one construction point of LSP document URIs — the mirror of
    /// pathFromUri. Normalizes like the buffer layer: stored buffer
    /// paths are already normalized (BufferManager.openFile), so this is
    /// idempotent for them — and defensive for a future caller passing
    /// a raw path, keeping didOpen/didChange/didClose/gd addressed to
    /// ONE document URI per file (a mismatch would silently drop the
    /// incremental sync). The spelling of the URI is `FileURI`'s
    /// (SwimCore): percent-encoded where a URI requires it.
    private func fileURI(_ path: String) -> String {
        FileURI.encode(PathResolver.normalize(path))
    }

    /// A server's URI back to a buffer path: `FileURI.decode` reads
    /// either spelling — a server's encoded one, or a raw one — and the
    /// identity is the buffer layer's, the one the tabs are keyed by.
    /// Another scheme's URI is no path of ours: it comes back as it is.
    private func pathFromUri(_ uri: String) -> String {
        guard uri.hasPrefix("file://") else { return uri }
        return PathResolver.normalize(FileURI.decode(uri))
    }

    /// What the editor needs a child for before its first frame: the
    /// explorer's root listing. The file opened from the command line
    /// reaches its server through the active-file funnel, like every
    /// other file.
    private func boot() async {
        await fileExplorer.loadDirectory(lspRootPath)
    }

    /// The client for a server key, found and started on first use: the
    /// didOpen that triggered the start rides LSPClient's own
    /// pre-initialize queue (pendingDidOpens), so the call site needs
    /// no readiness dance. nil — the server is not installed, so
    /// "No LSP server for this file type" stays accurate. Discovery is
    /// the table's own in-process lookup (fixed paths, then PATH) and
    /// costs no child, so it needs no pass of its own: nothing is looked
    /// for before a file of that language is opened. A server stays up
    /// once started (its reaping path is unchanged).
    private func lspClient(for key: String) -> LSPClient? {
        if let client = lspClients[key] { return client }
        guard let spec = LSPServers.spec(forKey: key),
              let path = LSPServers.executable(
                for: spec,
                // The home comes from the UserHome seam (the AppLocale-doctrine
                // binding set at bootstrap — an elevated run resolves the
                // INVOKING user's binaries, not /root; LSPServers deliberately
                // carries no home of its own).
                home: UserHome.path,
                searchPath: ProcessInfo.processInfo.environment["PATH"] ?? "",
                isExecutable: LSPServers.isExecutableFile(atPath:))
        else { return nil }
        let client = LSPClient()
        client.delegate = self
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
        let normalized = PathResolver.normalize(path)
        let uri = fileURI(normalized)
        let langId = LSPServers.languageId(forPath: normalized)
        client.openDocument(uri: uri, languageId: langId, text: text.getAllText())
    }

    private func handleGlobalKey(_ key: Key) {
        // Any key is a boundary: it clears the transient errors below, and
        // it abandons the `gd` question asked before it — the two rules
        // share one event, the first statement of the one key funnel.
        pendingDefinition = nil
        // Both editors share the one transient-error rule — any key
        // clears them; the commit editor's errors reach the status bar
        // (updateStatusBar reads the focused editor's), not only the
        // main editor's.
        if editor.lastError != nil { editor.lastError = nil }
        if commitWindow.lastError != nil { commitWindow.lastError = nil }
        // The window that owns the command line consumes every key while
        // it is being typed (focus cannot change mid-command).
        if let owner = commandModeWindow {
            var isEnter = false
            if case .enter = key { isEnter = true }
            let pathBefore = editor.filePath
            _ = owner.handleCommandModeKey(key)
            // A command like `:e` may have opened a file while the editor
            // was hidden or another space was active — reveal it now.
            // From whichever window the command came (`:e` typed in the
            // explorer is the editor's command too); not while the editor
            // holds a prompt of its own.
            if isEnter, editor.mode != .command,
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

        let focused = spaces.current.focused ?? editor
        // A window whose action is still running takes no keys: what a key
        // would act on is being changed right now. The key is dropped, not
        // kept: the window shows that it is busy, and the next press finds
        // it free — on the list the action left.
        if focused.isActing {
            if focused !== editor { editor.interruptPending() }
            return
        }

        if case .char(":") = key, canOpenCommandLine() {
            // The editor's enterCommandMode resets pending itself —
            // the command line is opened from here too, bypassing handleKey
            openCommandLine()
            return
        }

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
    /// any window: the manager's, as of its last status landing. No
    /// branch (no repository, a branch without commits) — there is
    /// nothing to copy.
    private func copyCurrentBranchToClipboard() {
        guard let branch = git.branch else { return }
        Terminal.shared.osc52Copy(branch)
    }

    /// Ctrl+Shift+Y — the last commit's message to the clipboard
    /// (OSC52), from any window. The FULL body (`%B` — the log's `Y`
    /// convention), not just the subject line. The branch copy's
    /// silence: outside a repository or on an unborn HEAD there is
    /// nothing to copy (git refuses `show HEAD`, the guard eats it).
    /// `show -s` is a one-commit read. A global key belongs to no window,
    /// so there is no action to hold: the copy lands when git answers —
    /// nothing moves under the user's hands, the clipboard just fills.
    private func copyLastCommitMessageToClipboard() {
        Task { @MainActor in
            guard let message = await git.commitMessage(), !message.isEmpty else { return }
            Terminal.shared.osc52Copy(message)
        }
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
            // Opening the panel signals interest in git state — the list
            // and the decorations (gutter lines, explorer marks) may be
            // stale after changes made outside swim. One request: the
            // list lands first, the decorations ride on it.
            git.refresh(inspecting: editor.filePath)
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
        gitBranches.prepare()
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
    /// last visit, and so may a branch switch made outside swim.
    func openGitLog() {
        if maximized != nil { restoreMaximized() }
        if spaces.current.id != "editor" { switchToSpace("editor") }
        gitLog.prepare()
        // Opening a git surface signals interest in the repository's
        // state — the panel's rule. The plate names the manager's
        // branch: a switch made outside swim must not leave it behind
        // the listing the window has just asked for itself.
        git.refresh(inspecting: editor.filePath)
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
        let cwd = startDirectory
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

    func openTerminal() {
        if maximized != nil { restoreMaximized() }
        if spaces.current.id != "editor" { switchToSpace("editor") }
        let cwd = startDirectory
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
    /// behind it. Serves the resize event and the first
    /// frame. Content-only refreshes deliberately do not use it: they
    /// change no geometry and diff-paint cheaply.
    private func relayoutAndRepaint() {
        renderer.needsFullRedraw = true
        relayout()
        repaint()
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

    /// The window currently owning the command line. Key-driven entry
    /// keeps it single: only the focused window can enter command mode,
    /// and focus cannot change while the command is being typed. One
    /// pre-existing exception: a background git command's credential
    /// prompt (CommandWindow.promptArrived) may arrive while another
    /// window owns the line —
    /// the pick below is then unordered (`Space.windows` is a dictionary).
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
        // owns the screen: every event's repaint funnels here, and
        // none of them may paint a degenerate frame over it.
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
        // The CURRENT space's focus decides which editor's error shows:
        // a window's `focused` flag can outlive its space (Spaces never
        // refreshes the outgoing one), so the flag alone would let a
        // stale commit focus shadow the app slot from another space.
        statusBar.errorMessage = StatusBarWindow.routedError(
            commitFocused: focused === commitWindow,
            commitError: commitWindow.lastError,
            appError: editor.lastError)
        tabBar.dirty = true
        statusBar.dirty = true
    }

    /// The write-and-quit family, executed (`WriteQuit` — spelled as vim
    /// spells it, typed in any window). A file's commands are the
    /// editor's: the tab they act on is its active one, whichever window
    /// typed them (the commit editor's are its own — it commits).
    func handleEditorCommand(_ cmd: WriteQuit) {
        // A new command ends whatever waited at the changed-on-disk
        // question before it.
        commandAwaitingWriteConfirm = nil
        switch cmd {
        case .write(let force):
            editor.write(force: force)
        case .writeQuit(let force), .exit(let force):
            // `:x` writes only when changes were made (vim). Neither
            // closes when the write did not happen — it failed, or it
            // stopped at the changed-on-disk question.
            let written = if case .exit = cmd, !editor.modified { true } else { editor.write(force: force) }
            if written {
                closeCurrentTab(force: false)
            } else {
                awaitingWriteConfirm(cmd)
            }
        case .quit(let force):
            closeFocusedWindow(force: force)
        case .quitAll(let force):
            // vim semantics: refuse to quit all while any tab has unsaved
            // changes; `!` discards them.
            if force {
                running = false
            } else if editor.tabs.anyModified {
                editor.lastError = "No write since last change (add ! to force)"
                updateStatusBar()
            } else {
                running = false
            }
        case .writeQuitAll(let force):
            writeQuitAll(force: force)
        }
    }

    /// The command that stopped at the changed-on-disk question and is to
    /// go on once the user's word has written the file — vim's confirm
    /// does not swallow a command.
    private var commandAwaitingWriteConfirm: WriteQuit?

    /// A write that wrote nothing. When it stopped at the question, its
    /// command waits there; any other answer than `w` leaves it undone.
    private func awaitingWriteConfirm(_ cmd: WriteQuit) {
        if editor.pendingWriteConfirm { commandAwaitingWriteConfirm = cmd }
    }

    /// `:wqa`: every changed tab written, and the application leaves. A
    /// tab that stops the command is the active one, its reason on the
    /// status bar.
    private func writeQuitAll(force: Bool) {
        if editor.saveAllModified(force: force) {
            running = false
        } else {
            awaitingWriteConfirm(.writeQuitAll(force: force))
        }
    }

    /// The question was answered `w` and the file is written: the command
    /// that stopped there goes on — `:wq`/`:x` close the tab, `:wqa`
    /// writes the rest and quits (and asks again for the next tab that
    /// needs the word).
    func writeConfirmAnsweredWithWrite() {
        guard let command = commandAwaitingWriteConfirm else { return }
        commandAwaitingWriteConfirm = nil
        switch command {
        case .writeQuit, .exit:
            closeCurrentTab(force: false)
        case .writeQuitAll(let force):
            writeQuitAll(force: force)
        case .write, .quit, .quitAll:
            break
        }
    }

    /// A command line no window knows is the editor's, if it is a file's
    /// (`:e`, `:s`, `:N`, `/`): it acts on the editor's active tab from
    /// whichever window it was typed. False when the editor does not
    /// know it either — the window answers "Not an editor command".
    func executeEditorCommand(_ cmd: String) -> Bool {
        editor.executeFileCommand(cmd)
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
        // A recording jump (EditorWindow.recordingJump): the gb snapshot
        // is captured before anything moves and kept only if the jump
        // happened (search-result jumps record like gd, :N and counted
        // Ngg/NG do; the stack lives in the window).
        //
        // Switch first: openFileInEditor focuses the editor, and focus must
        // land in the editor space — focusing while the search space is
        // current would leave the editor space's stale focus (explorer).
        let cameFromSearch = spaces.current.id == "search"
        if spaces.current.id != "editor" {
            switchToSpace("editor")
        }
        // A refused path (a stale result that became a directory on
        // disk) lands on the status bar — no cursor move for a jump
        // that did not happen, no return point (the recording jump
        // pushed nothing), and the user back in the search space the
        // jump was made from, rather than dumped into an unchanged
        // editor. The round trip restores every OBSERVABLE part of the
        // previous state: the refusal returns before any focus or
        // visibility changes (openFileInEditor), and a space's focus
        // derives from its own `focused`, which no switch touches.
        guard editor.recordingJump({ openFileInEditor(path) }) else {
            if cameFromSearch { switchToSpace("search") }
            return
        }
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

    /// Opens (or switches to) the file's tab and raises the editor.
    /// Returns false when the path was refused — a directory: the error
    /// is on the status bar, and THIS function changed nothing else (no
    /// reveal, no focus; a caller that switched spaces first decides
    /// for itself whether to switch back).
    @discardableResult
    private func openFileInEditor(_ path: String) -> Bool {
        // Open BEFORE revealing the editor: a refused path (a tree or
        // search entry that became a directory on disk) must not reveal
        // the editor for nothing — the status bar carries the error.
        // The LSP didOpen rides activateCurrentTab's
        // activeFileChanged funnel (idempotent per buffer).
        guard editor.openFile(path) else {
            updateStatusBar()
            return false
        }
        ensureEditorVisible()
        editor.dirty = true
        updateStatusBar()
        // Opening a file raises the editor to the top of the stack.
        focus(editor)
        return true
    }

    func fileSaved() {
        // The search session's per-file freshness: the saved file may
        // be a leaf of the current results (an O(1) check in the
        // window — nothing runs unless the space is open and the file
        // is in the tree).
        if let path = editor.filePath { searchResults.refreshFileIfInSession(path) }
        // A save changes the worktree: the panel's open list follows it
        // now, not only the marks and the gutter.
        git.refresh(inspecting: editor.filePath)
        // A file the save created is new to the explorer's listing too.
        if let path = editor.filePath {
            Task { await fileExplorer.fileSaved(at: path) }
        }
    }

    func activeFileChanged() {
        // Every path that makes a file active funnels here (openFile,
        // `:e`'s replaceCurrent, tab switches) — the LSP didOpen rides
        // the same funnel, idempotent per buffer (EditorBuffer.lspOpened).
        // With the lazy start this is what brings a server up for a
        // `:e`-opened file; it also closes the older gap where `:e`
        // files never received didOpen at all (no semantic tokens).
        if let path = editor.filePath { notifyLSPFileOpen(path) }
        // The file changed, the repository did not: the decorations of
        // the new file alone — the panel keeps its list and its open
        // diff (an inspection does not tell it).
        git.inspect(editor.filePath)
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
    /// has no path, nothing to reveal. The reveal lands on its own: a
    /// never-loaded ancestor costs a git call.
    private func revealActiveFileInExplorer() {
        Task { await revealActiveFileInExplorerNow() }
    }

    private func revealActiveFileInExplorerNow() async {
        guard fileExplorer.visible, let path = editor.filePath else { return }
        await fileExplorer.reveal(path: path)
    }

    /// A create/delete/rename/copy in the explorer changed the worktree
    /// — the repository is read again: the panel's list, the status
    /// bar, the editor gutter lines and the explorer name marks all
    /// follow that landing. (The panel's own actions refresh through
    /// the manager directly and no longer come here.)
    func gitWorktreeChanged() {
        git.refresh(inspecting: editor.filePath)
    }

    func requestClose(_ window: Window) {
        closeWindow(window)
    }

    func runGitCommand(label: String, args: [String], then followUp: (label: String, args: [String])?) {
        if maximized != nil { restoreMaximized() }
        // The command window shares the commit editor's layout slot —
        // never show both at once (they would overdraw each other).
        if commitWindow.visible { popWindow(commitWindow) }
        command.workingDirectory = startDirectory
        command.runCommand(label, args: args, then: followUp)
        focus(command)
        relayout()
    }

    /// Any finished git command (pull, push, commit) may have changed the
    /// repository — the sweep and ONE reading of it keep the status list,
    /// the branch and the decorations truthful (a commit clears the
    /// staged marks/lines); and clean tabs are swept: a pull merge may
    /// have rewritten their files.
    func gitCommandFinished(_ label: String) {
        // The sweep first, the reading after it: one reading, and of
        // the world the sweep left — a merge during pull may have
        // rewritten open files (the shell-return lane of ADR 0001).
        sweepExternalChanges(reads: true)
        // A command run while the picker stayed open (git panel focused
        // through Tab) may have moved branches — keep the list truthful.
        if gitBranches.visible { gitBranches.refresh() }
        // History is the log window's whole subject: a commit/pull/
        // push/switch changed it. The selection follows its commit by
        // hash where the commit still exists.
        if gitLog.visible { gitLog.refresh() }
    }

    /// Any finished terminal command may have changed the open file,
    /// renamed something or switched the git branch — the sweep and ONE
    /// reading of the repository resync the branch, the panel's list
    /// and the decorations, the same contract as git commands run
    /// through CommandWindow.
    func terminalCommandFinished() {
        // Every finished command is vim's `:!cmd` moment: the external
        // world may have rewritten files (a formatter, sed, a checkout)
        // — commands complete asynchronously, possibly while the user
        // already sits in the editor, so this lane cannot be dropped in
        // favor of the focus triggers (ADR 0001). The sweep first, the
        // reading after it: one reading, and of the world the sweep left.
        sweepExternalChanges(reads: true)
        // A `git commit`/`pull` typed into the terminal rewrites
        // history — the log window refreshes with the same contract
        // as git commands run through the command window.
        if gitLog.visible { gitLog.refresh() }
    }

    /// A git-panel discard rewrote a working-tree file: reload any clean
    /// editor tab for it (modified buffers keep the user's unsaved
    /// edits) and hand the LSP server the new content. The repository
    /// is not read for it here: the panel's action ends on the fresh
    /// status list (`refreshed()`), and that one reading carries the
    /// reloaded tab's gutter and the marks.
    func fileChangedOnDisk(_ path: String) {
        // Before the tab guard: the file changed on disk regardless of
        // whether a tab holds it — the search session's freshness
        // check is independent of editor tabs.
        searchResults.refreshFileIfInSession(path)
        guard let fresh = editor.tabs.reloadIfClean(path: path) else { return }
        applyBufferReload(fresh)
    }

    /// The [R]eload answer of the changed-on-disk confirm prompt: the
    /// user deliberately discards the active tab's edits. A file that
    /// cannot be read back — gone from disk, or still there and
    /// unreadable — is not reloaded: the edits stay and the user hears
    /// which of the two it was (vim's E211 for a gone file).
    func reloadActiveBufferDiscardingEdits() {
        guard let path = editor.filePath else { return }
        guard let fresh = editor.tabs.reloadDiscardingEdits(path: path) else {
            reportError(BufferManager.reloadFailureMessage(for: path))
            return
        }
        applyBufferReload(fresh)
        git.refresh(inspecting: editor.filePath)      // this trigger's one reading
    }

    /// Common post-reload resync for a swapped-in fresh buffer: repaint
    /// and hand the LSP server the full new content (a contentChange
    /// without a range replaces the whole document). The repository's
    /// reading is not asked here — once per trigger, by whoever caused
    /// the reload (`sweepExternalChanges`, or the action the reload is
    /// part of): a second request on top of one already made only
    /// supersedes it, and the superseded reading runs for nothing.
    private func applyBufferReload(_ fresh: EditorBuffer) {
        editor.bufferReloaded(fresh)
        editor.dirty = true
        tabBar.dirty = true
        updateStatusBar()
        guard let path = fresh.filePath,
              let key = lspClientKey(for: path),
              let client = lspClients[key], client.isReady else { return }
        client.reloadDocument(uri: fileURI(path),
                              text: fresh.buffer.getAllText())
    }

    /// The external-change sweep's half in the open tabs — vim's
    /// `check_timestamps` (ADR 0001). Reload every clean tab whose file
    /// changed on disk (mtime+size fingerprint; the content comparison
    /// in reload arbitrates false positives) and resync each one (dirty
    /// flags, status bar, LSP). Returns what it reloaded — the reading
    /// of the repository that follows is asked ONCE for all of them, by
    /// the sweep (`sweepExternalChanges`). Triggers: OS focus gained
    /// (terminal focus reporting), internal focus arriving at the
    /// editor window, and command completion (gitCommandFinished /
    /// terminalCommandFinished — vim's `:!cmd` moment). The ACTIVE tab
    /// is skipped while the editor holds an
    /// interactive session (`:s//c` confirm, changed-on-disk write
    /// confirm): their pending byte offsets and w/r/q/a semantics live
    /// against the exact instance — a swap underneath would corrupt
    /// them. Non-active tabs reload freely; the skipped tab is caught by
    /// the next trigger once the session ends.
    ///
    /// Deliberately does NOT paint: its callers end with a repaint (the
    /// key's tail, `requestRender()`), and a sweep must never paint from
    /// inside a handler — only after it.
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
    /// typing; a plain commit keeps the classic `Commit @ branch`. The
    /// branch is the manager's, and where there is none to name (a
    /// branch without commits, no repository) there is no "@" either —
    /// the panel's and the log's rule for all three.
    private var commitPlateTitle: String {
        if commitIsAmend {
            let target = commitAmendTarget.isEmpty ? "" : commitAmendTarget + " "
            return " Amend @ \(target)\(git.branch ?? "") "
        }
        return " Commit\(git.branchSuffix) "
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
        guard booted else { return }
        sweepWorldIfRequested()
        recalculateLayout()
        repaint()
    }

    /// Every visible window of the current space redrawn, and the frame
    /// out — what every event ends with.
    private func repaint() {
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
                // running process. stop() ends the transport, and the
                // library stops the process; without it the server would
                // outlive its client for as long as the process lives.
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
        scheduleTokenRefresh(path: path, key: key)
    }
}

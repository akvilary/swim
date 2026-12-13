import Foundation
import Testing
import SwimCore
@testable import Swim
#if canImport(Glibc)
@preconcurrency import Glibc
#else
@preconcurrency import Darwin
#endif

/// A pipe for one test: the parser's real input, swapped for a descriptor
/// the test writes into. Each descriptor is closed EXACTLY ONCE — in deinit
/// unless the test closes it first — no manual `close` anywhere. Tests run
/// in parallel and descriptors are reused at once: a stale second close
/// would hit whatever now owns that number (another test's pipe, a reader
/// thread's `dup`, or a runtime-internal one).
final class TestPipe {
    let read: Int32
    /// The write end, as a plain number: a writer on another thread
    /// captures THIS (Sendable), never the pipe object.
    let write: Int32
    private var readOpen = true
    private var writeOpen = true

    init() {
        var fds: [Int32] = [-1, -1]
        _ = pipe(&fds)
        read = fds[0]
        write = fds[1]
        // Close-on-exec, both ends: a child that another test starts
        // concurrently would otherwise inherit them, and an inherited
        // write end keeps this pipe from ever reaching its end of input.
        GlibcOrDarwin.setCloseOnExec(read)
        GlibcOrDarwin.setCloseOnExec(write)
    }

    func send(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        bytes.withUnsafeBufferPointer { _ = GlibcOrDarwin.write(write, $0.baseAddress, bytes.count) }
    }

    func send(_ data: Data) { send(Array(data)) }
    func send(_ text: String) { send(Array(text.utf8)) }

    /// End of input after what was sent; the parser reads the rest first.
    func closeWrite() {
        guard writeOpen else { return }
        writeOpen = false
        _ = GlibcOrDarwin.close(write)
    }

    /// No reader left: a write into the pipe fails (EPIPE) from now on.
    func closeRead() {
        guard readOpen else { return }
        readOpen = false
        _ = GlibcOrDarwin.close(read)
    }

    deinit {
        if readOpen { _ = GlibcOrDarwin.close(read) }
        closeWrite()
    }
}

/// The C calls, under one name for both platforms.
enum GlibcOrDarwin {
    static func write(_ fd: Int32, _ buffer: UnsafeRawPointer?, _ count: Int) -> Int {
        #if canImport(Glibc)
        return Glibc.write(fd, buffer, count)
        #else
        return Darwin.write(fd, buffer, count)
        #endif
    }

    static func read(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
        #if canImport(Glibc)
        return Glibc.read(fd, buffer, count)
        #else
        return Darwin.read(fd, buffer, count)
        #endif
    }

    static func setCloseOnExec(_ fd: Int32) {
        // The same three-argument form Terminal.swift uses: it is the typed
        // one both platforms import (the C variadic is unavailable).
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }

    static func close(_ fd: Int32) -> Int32 {
        #if canImport(Glibc)
        return Glibc.close(fd)
        #else
        return Darwin.close(fd)
        #endif
    }

    /// main.swift's policy lives in the editor's process, not in this one:
    /// the process library and `PipeWriter` write into pipes with raw
    /// write(2), and a child gone before it read its input must answer
    /// EPIPE, not kill the process. The test tools reset the disposition at
    /// startup, so it is not inherited: every suite that may reach such a
    /// write installs the policy itself, in `init()` — a listing
    /// (`git check-ignore` on stdin), stdin to a command, a server's input,
    /// the credential FIFO. Without it such a suite dies by signal wherever
    /// a child exits first (seen under CPU load, where that is the norm).
    static func ignoreSIGPIPE() {
        signal(SIGPIPE, SIG_IGN)
    }
}



/// The suite's one deadline for a condition that should hold at once. A
/// working condition holds in milliseconds; the number is what a broken
/// one takes to say so, and the room a heavily loaded machine has (a CI
/// runner is shared).
let conditionDeadline = Duration.seconds(10)

/// The server of a stop test: left alone, it lives a minute. The stop must
/// end the run while it still lives, and the bound is the sentinel's, not
/// the machine's: a busy runner delays the shell's start and every step
/// after it, and a working stop still ends the run as soon as the process
/// is gone. A broken one waits the minute out, and fails by far.
let loneServer = "sleep 60"
let endedWhileTheServerLived = Duration.seconds(50)

/// Waits until `condition` holds — on the caller's own isolation — or the
/// deadline passes; false when it never did. Yielding between the checks,
/// so the actor stays free for what the condition waits on. One wait for
/// the whole suite: a fixed sleep proves only that the machine was fast
/// enough.
@discardableResult
func eventually(timeout: Duration = conditionDeadline,
                isolation: isolated (any Actor)? = #isolation,
                _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    var pause = Duration.milliseconds(2)
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: pause)
        // Backoff: a condition that does not hold yet is asked less and
        // less often. On a loaded machine many tests wait at once, and
        // polling every one of them every two milliseconds would load the
        // very actor they all wait for: the waiting itself made them wait.
        pause = min(pause * 2, .milliseconds(32))
    }
    return condition()
}

// MARK: - Temporary directories

/// A private directory for one test's body, removed when the body ends —
/// by its return or by a thrown error. Every temporary path a test uses
/// lives inside one: the ordinary end of a run leaves nothing behind,
/// and a new test has no removal to remember. (A fixture builder that
/// must hand something out past its own return takes the directory from
/// its caller; the body's closure owns it.) A run killed outright still
/// leaves its directories: nothing runs then.
///
/// `files` are written under the directory before the body starts.
func withTempDirectory<T>(_ name: String, files: [String: String] = [:],
                          _ body: (String) throws -> T) throws -> T {
    let dir = try makeTempDirectory(name, files: files)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    return try body(dir)
}

/// The same for an asynchronous body: the directory lives until the
/// body's last `await` is over. The isolation parameter keeps the
/// function on the test's own actor, so the body — a closure that
/// inherits that isolation and is not `Sendable` — is never sent
/// across to another executor (the compiler refuses that; `eventually`
/// carries the same parameter for the same reason).
func withTempDirectory<T>(_ name: String, files: [String: String] = [:],
                          isolated _: isolated (any Actor)? = #isolation,
                          _ body: (String) async throws -> T) async throws -> T {
    let dir = try makeTempDirectory(name, files: files)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    return try await body(dir)
}

/// A fresh `swim-<name>-<uuid>` directory under the system temp dir,
/// with `files` (a relative path and its text) written below it.
func makeTempDirectory(_ name: String, files: [String: String] = [:]) throws -> String {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("swim-\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(atPath: dir.path, withIntermediateDirectories: true)
    for (path, text) in files {
        try write(text, to: dir.path + "/" + path)
    }
    return dir.path
}

/// Writes `text` to a file of a test's directory tree — the directories
/// on the way included.
func write(_ text: String, to path: String) throws {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                            withIntermediateDirectories: true)
    try text.write(toFile: path, atomically: true, encoding: .utf8)
}

/// An executable stand-in for git that a test steers: `text` written to
/// `dir/<name>`, mode 0755, its path returned.
func makeScript(_ text: String, named name: String, in dir: String) throws -> String {
    let path = dir + "/" + name
    try write(text, to: path)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return path
}

// MARK: - Git

/// A repository in `dir` with a manager over it: `main` carrying ONE
/// commit of `files` — or, with nil, nothing committed at all (a
/// branch without commits). The directory is the caller's (a test
/// body's `withTempDirectory`). The commit's identity rides each
/// command (`-c`): nothing is ever written into anybody's git config.
@MainActor
func makeRepository(in dir: String,
                    committing files: [String: String]? = ["a.txt": "one\ntwo\nthree\n"]) async throws -> GitManager {
    for (path, text) in files ?? [:] {
        try write(text, to: dir + "/" + path)
    }
    let identity = ["-c", "user.name=Swim Tests", "-c", "user.email=swim@example.invalid"]
    let git = GitManager(workingDirectory: dir)
    let initialized = await git.run(["init", "-q", "-b", "main"])
    try #require(initialized.exitCode == 0, "git init failed: \(initialized.stderr)")
    if files != nil {
        _ = await git.run(identity + ["add", "-A"])
        let committed = await git.run(identity + ["commit", "-q", "-m", "init"])
        try #require(committed.exitCode == 0, "the first commit failed: \(committed.stderr)")
    }
    return git
}

/// Stands in for the application where a headless test drives a window
/// that the manager reports to: forwards a status landing to the panel
/// the way `Application.gitStatusDidChange` does, and counts what came.
@MainActor final class GitRelay: GitManagerDelegate {
    weak var panel: GitPanelWindow?
    private(set) var statuses = 0
    private(set) var decorations = 0

    func gitStatusDidChange(_ git: GitManager) {
        statuses += 1
        panel?.gitStatusDidChange()
    }

    func gitDecorationsDidChange(_ git: GitManager) {
        decorations += 1
    }

    /// Waits until `count` landings of each kind were counted.
    func awaitStatuses(_ count: Int) async {
        await eventually { self.statuses >= count }
    }

    func awaitDecorations(_ count: Int) async {
        await eventually { self.decorations >= count }
    }
}

/// Waits until the condition holds for a window — its background work
/// lands as events on the main actor, which the wait leaves free. A
/// timeout fails AT THE CALL SITE instead of in some later assertion.
@MainActor
func waitUntil<W: Window>(_ window: W, timeout: Duration = conditionDeadline,
                          _ condition: @escaping @MainActor (W) -> Bool,
                          fileID: StaticString = #fileID, filePath: StaticString = #filePath,
                          line: UInt = #line, column: UInt = #column) async {
    let held = await eventually(timeout: timeout) { condition(window) }
    if !held {
        Issue.record(Comment(stringLiteral: "never held within the deadline"),
                     sourceLocation: SourceLocation(fileID: fileID.description, filePath: filePath.description,
                                                   line: Int(line), column: Int(column)))
    }
}

/// The other end of an LSPClient in a test, with no process behind it:
/// the client is bound to two streams, the seam a real transport gets
/// (`LSPTransport` runs a server over the same two). The frames the test
/// "sends" go in as bytes; the client's messages come out as frames, read
/// and decoded the way the transport's writer would.
@MainActor final class FakeLSPServer: LSPClientDelegate {

    enum Output: Equatable {
        case tokens(uri: String, [SemanticToken])
        case diagnostics(uri: String, [LSPDiagnostic])
        case answer(UUID, LSPDefinitionResult)
    }

    let client = LSPClient()
    /// What the client has sent, decoded, in order.
    private(set) var sent: [[String: Any]] = []
    /// What the client has reported to its owner, in order.
    private(set) var reported: [Output] = []
    /// The "server's output": what the test sends goes in here.
    private let feed: AsyncStream<Data>.Continuation
    /// Reads the client's messages as a transport does — frames, in order.
    private var collecting: Task<Void, Never>?

    init() {
        let (messages, outlet) = AsyncStream.makeStream(of: LSPWire.Outgoing.self)
        let (output, feed) = AsyncStream.makeStream(of: Data.self)
        self.feed = feed
        client.delegate = self
        client.attach(write: outlet, chunks: output, rootUri: nil)
        collecting = Task { [weak self] in
            // The wire, as it goes to the server: whole frames with their
            // headers, split into bodies the way the reader of a real
            // server's output would.
            var buffer = Data()
            for await message in messages {
                guard let frame = await LSPWire.frame(for: message) else { continue }
                buffer.append(frame)
                for body in LSPWire.frames(from: &buffer) {
                    self?.record(body)
                }
            }
        }
    }

    /// The handshake answered: the client becomes ready.
    func acceptHandshake() {
        send(["jsonrpc": "2.0", "id": 1, "result": ["capabilities": [
            "semanticTokensProvider": ["legend": ["tokenTypes": ["keyword", "string"]]]
        ]]])
    }

    /// One frame from the "server".
    func send(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        feed.yield(Data("Content-Length: \(data.count)\r\n\r\n".utf8) + data)
    }

    /// The server's output ends.
    func endOutput() { feed.finish() }

    /// The methods of the frames sent so far, in order (notifications and
    /// requests alike).
    var methods: [String] { sent.compactMap { $0["method"] as? String } }

    /// Waits until `condition` holds; a failure lands AT THE CALL SITE when
    /// it never does (an awaited `#expect` can only say "not evaluated").
    func require(_ what: @autoclosure () -> String,
                  until condition: @escaping @MainActor (FakeLSPServer) -> Bool,
                  fileID: StaticString = #fileID, filePath: StaticString = #filePath,
                  line: UInt = #line, column: UInt = #column) async {
        let held = await eventually { condition(self) }
        if !held {
            Issue.record(Comment(stringLiteral: "never held within the deadline: \(what())"),
                         sourceLocation: SourceLocation(fileID: fileID.description, filePath: filePath.description,
                                                       line: Int(line), column: Int(column)))
        }
    }

    func stop() {
        client.stop()
        feed.finish()
        collecting?.cancel()
    }

    private func record(_ frame: Data) {
        sent.append((try? JSONSerialization.jsonObject(with: frame) as? [String: Any]) ?? ["unparseable": true])
    }

    func lspClient(_ client: LSPClient, didProvide tokens: [SemanticToken], for uri: String) {
        reported.append(.tokens(uri: uri, tokens))
    }

    func lspClient(_ client: LSPClient, didPublish diagnostics: [LSPDiagnostic], for uri: String) {
        reported.append(.diagnostics(uri: uri, diagnostics))
    }

    func lspClient(_ client: LSPClient, didAnswer question: UUID, with result: LSPDefinitionResult) {
        reported.append(.answer(question, result))
    }
}

/// Captures the gb unwind; every other WindowDelegate obligation is a
/// no-op — the headless tests never trigger them. Held strongly by the
/// test (the window's delegate is weak).
@MainActor final class StubDelegate: WindowDelegate {
    var goBackTargets: [(path: String, line: Int, colUtf16: Int)] = []
    var reported: [String] = []
    var worktreeChanges = 0
    /// Buffers the window reported closed — a `:e` replacement, a
    /// close, a `[No Name]` reset: the caller sends LSP didClose for
    /// each; the tests pin who was reported.
    var closedBuffers: [EditorBuffer] = []
    /// Every git invocation the delegate was asked to run — the
    /// primary command and a `then:` follow-up as separate rows, in
    /// order. The branch name tests assert on the exact args the
    /// picker hands over.
    var gitCommands: [(label: String, args: [String])] = []
    /// Every command of the write-and-quit family the windows handed
    /// over (`:q`, `:wqa`, …), in order, parsed.
    var editorCommands: [WriteQuit] = []
    var terminalOpens = 0
    var logOpens = 0
    /// Paths a window reported changed on disk (a discard that rewrote
    /// a working-tree file) — the tests pin that the app is told.
    var reloadedFromDisk: [String] = []
    /// Every `gd` that reached the app: the asking window's document
    /// and cursor — the tests pin WHO asked and about WHICH file.
    var definitionRequests: [(path: String, line: Int, charUtf16: Int)] = []

    func openFile(_ path: String) {}
    func openFileAtLine(_ path: String, line: Int) {}
    func handleEditorCommand(_ cmd: WriteQuit) { editorCommands.append(cmd) }
    func openTerminal() { terminalOpens += 1 }
    func openGitLog() { logOpens += 1 }
    /// The editor standing behind the stub, if a test sets one: a
    /// command no window knows is handed to it, the way the application
    /// hands it to the real one.
    weak var editor: EditorWindow?
    func executeEditorCommand(_ cmd: String) -> Bool { editor?.executeFileCommand(cmd) ?? false }
    func runGitCommand(label: String, args: [String], then followUp: (label: String, args: [String])?) {
        gitCommands.append((label, args))
        if let followUp { gitCommands.append(followUp) }
    }
    func gitCommandFinished(_ label: String) {}
    func terminalCommandFinished() {}
    func requestCommitMessage(prefill: String, amend: Bool, amendTarget: String) {}
    var commitRequests = 0
    func requestCommit() { commitRequests += 1 }
    /// How many times the changed-on-disk question was answered `w` and
    /// the file was written.
    var writeConfirmAnswers = 0
    func writeConfirmAnsweredWithWrite() { writeConfirmAnswers += 1 }
    func reportError(_ message: String) { reported.append(message) }
    /// How many repaints were asked for: the spinner tests count ticks,
    /// the action tests count the one a landing asks for.
    var renders = 0
    func requestRender() { renders += 1 }
    func updatePreview(path: String?, highlightLine: Int) {}
    func bufferClosed(_ buffer: EditorBuffer) { closedBuffers.append(buffer) }
    /// How many `fileSaved` reports came: a command that wrote several
    /// tabs reports once.
    var saves = 0
    func fileSaved() { saves += 1 }
    func gitWorktreeChanged() { worktreeChanges += 1 }
    func fileChangedOnDisk(_ path: String) { reloadedFromDisk.append(path) }
    func reloadActiveBufferDiscardingEdits() {}
    func activeFileChanged() {}
    func requestClose(_ window: Window) {}
    func requestGoToDefinition(path: String, line: Int, charUtf16: Int) {
        definitionRequests.append((path, line, charUtf16))
    }
    func requestGoBack(path: String, line: Int, colUtf16: Int) {
        goBackTargets.append((path, line, colUtf16))
    }
}

/// A headless editor window over synthetic content: geometry set by
/// hand (no layout manager), no delegate, no terminal. The fresh
/// window starts with one empty unnamed [No Name] tab in normal mode —
/// exactly the state the app's commit editor builds on.
/// contentHeight = height (no header plate): height 31 → 1/3 floor 10.
@discardableResult
@MainActor func makeTestEditor(lineCount: Int, width: Int = 80, height: Int = 31) -> EditorWindow {
    let w = EditorWindow()
    w.width = width
    w.height = height
    if lineCount > 0, let buf = w.buffer {
        buf.insert((0..<lineCount).map { "line \($0)" }.joined(separator: "\n"), at: 0)
    }
    return w
}

/// Feeds a key sequence through the REAL dispatch (pending counts, the
/// g-prefix machine) — the same path a keystroke takes in the app.
@MainActor func press(_ keys: String, on window: Window) {
    for c in keys {
        _ = window.handleKey(.char(c))
    }
}

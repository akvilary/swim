import Testing
import Foundation
#if canImport(Glibc)
@preconcurrency import Glibc
#else
@preconcurrency import Darwin
#endif
import SwimCore
@testable import Swim

/// `LSPClient` against a server that is a stream of frames — the protocol's
/// life cycle as its owner sees it, with no process and no timing.
@MainActor struct LSPClientTests {
    init() {
        // May write into a server's input (GlibcOrDarwin.ignoreSIGPIPE).
        GlibcOrDarwin.ignoreSIGPIPE()
    }


    private static let a = "file:///a.go"
    private static let b = "file:///b.go"
    private static let definition = "textDocument/definition"
    private static let tokens = "textDocument/semanticTokens/full"

    /// A client with the handshake done — the flag and the wire both.
    private func readyServer() async -> FakeLSPServer {
        let server = FakeLSPServer()
        await eventually { server.methods == ["initialize"] }
        server.acceptHandshake()
        await eventually { server.client.isReady && server.methods == ["initialize", "initialized"] }
        return server
    }

    private func parameter(_ frame: [String: Any], _ key: String) -> [String: Any]? {
        (frame["params"] as? [String: Any])?[key] as? [String: Any]
    }

    private func method(_ frame: [String: Any]) -> String? { frame["method"] as? String }

    // MARK: - Life cycle

    @Test func theHandshake() async {
        let server = FakeLSPServer()
        defer { server.stop() }
        await server.require("the initialize request on the wire") { $0.sent.count == 1 }
        #expect(server.methods == ["initialize"])
        #expect(server.sent.first?["id"] as? Int == 1)
        #expect(server.client.isAlive)
        #expect(server.client.isReady == false, "asked, not yet answered")
        server.acceptHandshake()
        await server.require("`initialized` after the handshake") { $0.methods == ["initialize", "initialized"] }
        #expect(server.client.isReady)
    }

    @Test func opensBeforeTheHandshakeWaitForIt() async {
        let server = FakeLSPServer()
        defer { server.stop() }
        server.client.openDocument(uri: Self.a, languageId: "go", text: "one")
        server.client.openDocument(uri: Self.a, languageId: "go", text: "two")     // a re-open replaces the stashed text
        server.client.openDocument(uri: Self.b, languageId: "go", text: "bee")
        server.client.changeDocument(uri: Self.a, changes: [])                     // nothing to sync against yet
        server.acceptHandshake()
        await server.require("the handshake, then both documents") { $0.methods.count == 6 }
        #expect(server.methods == ["initialize", "initialized",
                                   "textDocument/didOpen", Self.tokens,
                                   "textDocument/didOpen", Self.tokens])
        let documents = server.sent.filter { method($0) == "textDocument/didOpen" }.map { parameter($0, "textDocument") }
        #expect(documents.map { ($0?["text"] as? String) ?? "" } == ["two", "bee"])
        #expect(documents.compactMap { $0?["version"] as? Int } == [1, 1], "versions are per document")
    }

    /// Opened and closed before the handshake: the server never saw the
    /// document, so afterwards there is no didOpen to replay — and no
    /// didClose went out ahead of `initialized` for a document unknown.
    @Test func aDocumentClosedBeforeTheHandshakeIsForgotten() async {
        let server = FakeLSPServer()
        defer { server.stop() }
        server.client.openDocument(uri: Self.a, languageId: "go", text: "one")
        server.client.openDocument(uri: Self.b, languageId: "go", text: "bee")
        server.client.closeDocument(uri: Self.a)
        server.acceptHandshake()
        await server.require("only the surviving document opens") { $0.methods.count == 4 }
        #expect(server.methods == ["initialize", "initialized", "textDocument/didOpen", Self.tokens])
        #expect(server.sent.contains { method($0) == "textDocument/didClose" } == false)
        #expect(server.sent.filter { method($0) == "textDocument/didOpen" }
            .compactMap { parameter($0, "textDocument")?["uri"] as? String } == [Self.b])
    }

    @Test func changesCarryRisingVersionsInOrder() async {
        let server = await readyServer()
        defer { server.stop() }
        let before = server.sent.count
        let change = LSPTextChange(startLine: 0, startChar: 0, endLine: 0, endChar: 1, text: "y")
        server.client.openDocument(uri: Self.a, languageId: "go", text: "x")
        server.client.changeDocument(uri: Self.a, changes: [change])
        server.client.changeDocument(uri: Self.a, changes: [change])
        server.client.reloadDocument(uri: Self.a, text: "whole")
        server.client.closeDocument(uri: Self.a)
        await server.require("the whole sync on the wire") { $0.sent.count == before + 7 }
        let tail = Array(server.sent.dropFirst(before))
        #expect(tail.map(method) == ["textDocument/didOpen", Self.tokens, "textDocument/didChange",
                                     "textDocument/didChange", "textDocument/didChange", Self.tokens,
                                     "textDocument/didClose"])
        // Open, two incremental changes, then the full sync: 1, 2, 3, 4.
        #expect(tail.compactMap { parameter($0, "textDocument")?["version"] as? Int } == [1, 2, 3, 4])
        // The full sync is a change without a range.
        #expect((tail[4]["params"] as? [String: Any])?["contentChanges"] as? [[String: String]] == [["text": "whole"]])
    }

    @Test func aRejectedHandshakeEndsTheClient() async {
        let server = FakeLSPServer()
        defer { server.stop() }
        await server.require("the handshake asked") { $0.sent.count == 1 }
        server.send(["jsonrpc": "2.0", "id": 1, "error": ["code": -32602, "message": "no"]])
        await server.require("the client dead after the rejection") { $0.client.isAlive == false }
        #expect(server.client.isReady == false)
    }

    @Test func endOfOutputEndsTheClient() async {
        let server = FakeLSPServer()
        defer { server.stop() }
        server.endOutput()
        await server.require("the client dead after end of output") { $0.client.isAlive == false }
    }

    /// One client, one transport: a second binding is refused, and the
    /// first keeps working (a second reader would cut its frames).
    @Test func aClientIsBoundOnce() async {
        let server = await readyServer()
        defer { server.stop() }
        let (_, otherMessages) = AsyncStream.makeStream(of: LSPWire.Outgoing.self)
        let (stream, _) = AsyncStream.makeStream(of: Data.self)
        #expect(server.client.attach(write: otherMessages, chunks: stream, rootUri: nil) == false)
        server.client.requestSemanticTokens(uri: Self.a)
        await server.require("the first binding still works") { $0.methods.last == Self.tokens }
    }

    @Test func aStoppedClientAcceptsNothing() async {
        let server = await readyServer()
        defer { server.stop() }
        let before = server.sent.count
        server.client.stop()
        server.client.openDocument(uri: Self.a, languageId: "go", text: "late")
        server.client.requestSemanticTokens(uri: Self.a)
        server.client.requestDefinition(id: UUID(), uri: Self.a, line: 0, character: 0)
        server.client.applyWorkspaceSettings(["pyright": [:]])
        server.client.closeDocument(uri: Self.a)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(server.sent.count == before)
    }

    @Test func settingsWaitForTheHandshake() async {
        let server = FakeLSPServer()
        defer { server.stop() }
        server.client.applyWorkspaceSettings(["pyright": ["typeCheckingMode": "standard"]])
        await server.require("the handshake asked first") { $0.sent.count == 1 }
        #expect(server.methods == ["initialize"], "nothing leaves before the handshake")
        server.acceptHandshake()
        await server.require("the settings after `initialized`") {
            $0.methods == ["initialize", "initialized", "workspace/didChangeConfiguration"]
        }
    }

    // MARK: - Questions

    @Test func anAnswerNamesItsQuestion() async {
        let server = await readyServer()
        defer { server.stop() }
        let question = UUID()
        server.client.requestDefinition(id: question, uri: Self.a, line: 2, character: 5)
        await server.require("the question on the wire") { method($0.sent.last ?? [:]) == Self.definition }
        let request = server.sent.last ?? [:]
        #expect(request["id"] as? Int == 2)
        #expect(parameter(request, "position") as? [String: Int] == ["line": 2, "character": 5])
        server.send(["jsonrpc": "2.0", "id": 2, "result": [
            "uri": Self.b, "range": ["start": ["line": 7, "character": 1]]
        ]])
        await server.require("the answer delivered") { $0.reported.count == 1 }
        #expect(server.reported == [.answer(question, .found(LSPDefinition(uri: Self.b, line: 7, charUtf16: 1)))])
    }

    /// A null result and one that does not read as a location are both
    /// "not found" — each delivered, each naming its own question.
    @Test func notFoundAndUnreadableAreBothNotFound() async {
        let server = await readyServer()
        defer { server.stop() }
        let byNull = UUID()
        server.client.requestDefinition(id: byNull, uri: Self.a, line: 0, character: 0)      // wire id 2
        await server.require("the first question on the wire") { method($0.sent.last ?? [:]) == Self.definition }
        server.send(["jsonrpc": "2.0", "id": 2, "result": NSNull()])
        let unreadable = UUID()
        server.client.requestDefinition(id: unreadable, uri: Self.a, line: 1, character: 0)  // wire id 3
        server.send(["jsonrpc": "2.0", "id": 3, "result": ["uri": Self.b, "range": ["start": ["line": "three"]]]])
        await server.require("both answers delivered") { $0.reported.count == 2 }
        #expect(server.reported == [.answer(byNull, .notFound), .answer(unreadable, .notFound)])
    }

    /// The newest answer first, the older one after it — the order that
    /// once lost the current answer behind the stale one.
    @Test func twoQuestionsAnsweredInReverseEachReachTheirOwn() async {
        let server = await readyServer()
        defer { server.stop() }
        let first = UUID()
        let second = UUID()
        server.client.requestDefinition(id: first, uri: Self.a, line: 0, character: 0)      // wire id 2
        server.client.requestDefinition(id: second, uri: Self.a, line: 1, character: 0)     // wire id 3
        await server.require("both questions on the wire") { $0.methods.filter { $0 == Self.definition }.count == 2 }
        server.send(["jsonrpc": "2.0", "id": 3, "result": ["uri": Self.b, "range": ["start": ["line": 3, "character": 0]]]])
        server.send(["jsonrpc": "2.0", "id": 2, "result": ["uri": Self.a, "range": ["start": ["line": 9, "character": 0]]]])
        await server.require("both answers delivered") { $0.reported.count == 2 }
        #expect(server.reported == [.answer(second, .found(LSPDefinition(uri: Self.b, line: 3, charUtf16: 0))),
                                    .answer(first, .found(LSPDefinition(uri: Self.a, line: 9, charUtf16: 0)))])
    }

    /// `id` WITH `method` is the server's own request even when the number
    /// is one of ours: it is refused, and the answer it collided with still
    /// arrives.
    @Test func aServerRequestIsRefusedAndSparesThePendingAnswer() async {
        let server = await readyServer()
        defer { server.stop() }
        let question = UUID()
        server.client.requestDefinition(id: question, uri: Self.a, line: 0, character: 0)   // wire id 2, pending
        await server.require("the question on the wire") { $0.methods.last == Self.definition }
        server.send(["jsonrpc": "2.0", "id": 2, "method": "workspace/configuration", "params": [:]])
        await server.require("the refusal after it") { $0.sent.count == 4 }        // initialize, initialized, definition, the refusal
        let refusal = server.sent.last ?? [:]
        #expect(refusal["id"] as? Int == 2)
        #expect(method(refusal) == nil, "no method: a response, not a request")
        #expect((refusal["error"] as? [String: Any])?["code"] as? Int == -32601)
        server.send(["jsonrpc": "2.0", "id": 2, "result": ["uri": Self.b, "range": ["start": ["line": 4, "character": 0]]]])
        await server.require("the pending answer still arrives") {
            $0.reported == [.answer(question, .found(LSPDefinition(uri: Self.b, line: 4, charUtf16: 0)))]
        }
    }

    // MARK: - Publications

    /// One slot used to hold the tokens of the whole client: two answers
    /// close together lost the first. Every answer is its own delivery now.
    @Test func tokensForTwoDocumentsBothArrive() async {
        let server = await readyServer()
        defer { server.stop() }
        server.client.requestSemanticTokens(uri: Self.a)        // wire id 2
        server.client.requestSemanticTokens(uri: Self.b)        // wire id 3
        await server.require("both requests on the wire") { $0.methods.filter { $0 == Self.tokens }.count == 2 }
        server.send(["jsonrpc": "2.0", "id": 2, "result": ["data": [0, 0, 4, 0, 0]]])
        server.send(["jsonrpc": "2.0", "id": 3, "result": ["data": [1, 2, 3, 1, 0]]])
        await server.require("both token answers delivered") { $0.reported.count == 2 }
        #expect(server.reported == [
            .tokens(uri: Self.a, [SemanticToken(line: 0, startChar: 0, length: 4, type: "keyword", modifiers: 0)]),
            .tokens(uri: Self.b, [SemanticToken(line: 1, startChar: 2, length: 3, type: "string", modifiers: 0)]),
        ])
    }

    /// An answer that outlived an edit describes the text before it: its
    /// positions are stale by exactly what the edit moved. Dropped by the
    /// diagnostics rule; the request made for the current version is the
    /// one that reaches the owner.
    @Test func onlyCurrentTokensReachTheOwner() async throws {
        let server = await readyServer()
        defer { server.stop() }
        let string = SemanticToken(line: 1, startChar: 2, length: 3, type: "string", modifiers: 0)

        server.client.openDocument(uri: Self.a, languageId: "go", text: "x")        // version 1, asked for it
        await server.require("the request on the wire") { $0.methods.last == Self.tokens }
        let staleID = try #require(server.sent.last?["id"] as? Int)
        let lineAdded = LSPTextChange(startLine: 0, startChar: 0, endLine: 0, endChar: 1, text: "y\nz")
        server.client.changeDocument(uri: Self.a, changes: [lineAdded])            // version 2
        server.client.requestSemanticTokens(uri: Self.a)                            // asked for version 2
        await server.require("the fresh request on the wire") { $0.methods.filter { $0 == Self.tokens }.count == 2 }
        let freshID = try #require(server.sent.last?["id"] as? Int)

        // Answered in order: the stale one is handled first, and the fresh
        // delivery proves it was handled — not merely not yet arrived.
        server.send(["jsonrpc": "2.0", "id": staleID, "result": ["data": [0, 0, 4, 0, 0]]])
        server.send(["jsonrpc": "2.0", "id": freshID, "result": ["data": [1, 2, 3, 1, 0]]])
        await server.require("the current answer delivered") { $0.reported.contains(.tokens(uri: Self.a, [string])) }
        #expect(server.reported == [.tokens(uri: Self.a, [string])], "the answer for the version before the edit reached the owner")
    }

    @Test func onlyCurrentDiagnosticsReachTheOwner() async {
        let server = await readyServer()
        defer { server.stop() }
        server.client.openDocument(uri: Self.a, languageId: "go", text: "x")            // version 1 sent
        await server.require("the document open on the wire") { $0.methods.last == Self.tokens }
        let item: [String: Any] = ["range": ["start": ["line": 0, "character": 0], "end": ["line": 0, "character": 1]],
                                   "message": "m"]
        func publish(_ version: Int?) {
            var params: [String: Any] = ["uri": Self.a, "diagnostics": [item]]
            if let version { params["version"] = version }
            server.send(["jsonrpc": "2.0", "method": "textDocument/publishDiagnostics", "params": params])
        }
        publish(0)            // older than what was sent: superseded content
        publish(1)            // the version sent
        publish(nil)          // no version at all (sourcekit-lsp): taken as current
        publish(7)            // from ahead of what was sent
        await server.require("the three current publications delivered") { $0.reported.count == 3 }
        let expected = [LSPDiagnostic(startLine: 0, startChar: 0, endLine: 0, endChar: 1, severity: 1,
                                      unnecessary: false, message: "m")]
        #expect(server.reported == Array(repeating: .diagnostics(uri: Self.a, expected), count: 3))
    }

    // MARK: - The pipe

    // MARK: - Real processes

    /// Launches a real program as the "server". The client may write into
    /// the stdin of a server that is already gone: swift-subprocess writes
    /// with raw write(2) and relies on the caller for SIGPIPE, as the
    /// editor does (main.swift).
    private func launch(_ program: String, arguments: [String] = []) -> LSPClient {
        let client = LSPClient()
        client.start(executable: program, arguments: arguments, rootUri: nil)
        return client
    }

    /// No process is ever started for a path that is not an executable:
    /// the client never comes alive, and the owner's next edit reaps it.
    @Test func aMissingExecutableNeverComesAlive() {
        let client = LSPClient()
        client.start(executable: "/nonexistent/swim-test-server", rootUri: nil)
        #expect(client.isAlive == false)
    }

    /// The launch path itself, with a real process: the server's exit is
    /// the end of its output for the reader — and the client marks itself
    /// dead.
    @Test func aServerThatExitsAtOnceEndsTheClient() async {
        guard FileManager.default.isExecutableFile(atPath: "/bin/true") else { return }
        let client = launch("/bin/true")
        defer { client.stop() }
        #expect(client.isAlive)
        await eventually { client.isAlive == false }
        #expect(client.isAlive == false, "the exit was not noticed through the end of the server's output")
    }

    /// `cat` hands the client its own words back: the initialize request
    /// reads as a request FROM the server (refused), the refusal comes back
    /// as a rejected handshake. The whole path, a real process and all.
    @Test func anEchoingServerEndsAsARejectedHandshake() async {
        guard FileManager.default.isExecutableFile(atPath: "/bin/cat") else { return }
        let client = launch("/bin/cat")
        defer { client.stop() }
        await eventually { client.isAlive == false }
        #expect(client.isAlive == false, "cat never saw its own words come back")
    }

    /// A half-open server — its input closed, its output still open — must
    /// not sit ready forever, swallowing every frame: the next write finds
    /// the input gone, and that ends the session at once (the transport
    /// tears the process down), long before the server would have exited.
    ///
    /// The server first reads one line — the head of the `initialize`
    /// frame, so that write is done with — then closes its input and
    /// says so in a file. The test's own write thus lands after the close,
    /// on a slow machine too, while the client is still alive: were the
    /// input closed any earlier, it would be the handshake's write that
    /// found it gone, and the client would be dead before the test began.
    @Test func aHalfOpenServerEndsTheClientAtOnce() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/bin/sh") else { return }
        try await withTempDirectory("lsp-closed") { dir in
            let flag = dir + "/closed"
            let client = launch("/bin/sh",
                                arguments: ["-c", "IFS= read -r line; exec 0<&-; : > \(flag); \(loneServer)"])
            defer { client.stop() }
            await eventually { FileManager.default.fileExists(atPath: flag) }
            #expect(client.isAlive, "nothing was written since — nothing could notice")
            client.requestSemanticTokens(uri: Self.a)          // the write that fails
            // The server lives a minute: a client dead within the suite's
            // deadline died on that write, not on the server's exit.
            let dead = await eventually { client.isAlive == false }
            #expect(dead, "the half-open server was waited for")
        }
    }

    /// `stop()` ends the server and returns at once; `settled()` is when
    /// it is really gone — the process no longer exists.
    @Test func stopEndsTheServer() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/bin/sh") else { return }
        try await withTempDirectory("lsp-pid") { dir in
            let pidFile = dir + "/pid"
            let client = launch("/bin/sh", arguments: ["-c", "echo $$ > \(pidFile); exec \(loneServer)"])
            defer { client.stop() }
            await eventually { FileManager.default.fileExists(atPath: pidFile) }
            let pid = Int32((try? String(contentsOfFile: pidFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
            guard pid > 0 else { return }
            #expect(kill(pid, 0) == 0, "the server is not running")
            let before = ContinuousClock.now
            client.stop()
            #expect(!client.isAlive)
            await client.settled()
            #expect(kill(pid, 0) == -1, "the server survived its stop")
            #expect(ContinuousClock.now - before < endedWhileTheServerLived, "the stop waited for the server's natural end")
        }
    }

    /// The writer waits for room, not the owner: a server that leaves its
    /// input unread has the owner's calls return at once, with a document
    /// far larger than any pipe.
    @Test func aServerThatReadsLateNeverParksTheOwner() async {
        guard FileManager.default.isExecutableFile(atPath: "/bin/sh") else { return }
        let client = launch("/bin/sh", arguments: ["-c", "\(loneServer); exec cat"])
        defer { client.stop() }
        let before = ContinuousClock.now
        client.openDocument(uri: Self.a, languageId: "go", text: String(repeating: "x", count: 4_000_000))
        client.openDocument(uri: Self.b, languageId: "go", text: String(repeating: "y", count: 4_000_000))
        // The server starts reading only after its minute; an owner parked on
        // the full pipe would return then, and not before.
        let parked = ContinuousClock.now - before
        #expect(parked < endedWhileTheServerLived, "the owner was parked on a full pipe for \(parked)")
    }
}

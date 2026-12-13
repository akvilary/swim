import Testing
import Foundation
import SwimCore
@testable import Swim

/// `LSPWire` — the codec, with no I/O: every message the editor sends,
/// framed exactly; every shape the server answers with, decoded.
struct LSPWireTests {

    /// Whether `container[key]` holds exactly `expected`, as JSON — the
    /// types the decoder produced aside. (Typed arguments, not `Any?`:
    /// #expect captures its arguments for the failure message.)
    private func same(_ container: [String: Any], _ key: String, _ expected: Any) -> Bool {
        NSDictionary(dictionary: ["value": container[key] ?? NSNull()]).isEqual(to: ["value": expected])
    }

    private func isNil(_ container: [String: Any], _ key: String) -> Bool {
        container[key] == nil
    }

    /// The frame's `Content-Length` claim and its body.
    private func opened(_ frame: Data?) throws -> (length: Int, body: [String: Any]) {
        let frame = try #require(frame)
        let split = try #require(frame.range(of: Data("\r\n\r\n".utf8)), "no header separator")
        let header = String(decoding: frame[..<split.lowerBound], as: UTF8.self)
        let length = try #require(Int(header.dropFirst("Content-Length: ".count)))
        let body = try #require(try JSONSerialization.jsonObject(with: frame[split.upperBound...]) as? [String: Any])
        return (length, body)
    }

    /// A message body, as `frames(from:)` hands it to `decode`.
    private func body(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    /// The same, behind its `Content-Length` header — what is on the wire.
    private func framed(_ object: [String: Any]) -> Data {
        let body = body(object)
        return Data("Content-Length: \(body.count)\r\n\r\n".utf8) + body
    }

    // MARK: - Outgoing

    @Test func theHandshake() async throws {
        let options = try JSONSerialization.data(withJSONObject: ["fallbackFlags": ["-std=c++20"]])
        let frame = await LSPWire.frame(for: .request(id: 7, .initialize(rootUri: "file:///work", options: options)))
        let (length, body) = try opened(frame)
        #expect(length > 0)
        #expect(body["jsonrpc"] as? String == "2.0")
        #expect(body["id"] as? Int == 7)
        #expect(body["method"] as? String == "initialize")
        let params = try #require(body["params"] as? [String: Any])
        #expect(params["rootUri"] as? String == "file:///work")
        #expect(same(params, "initializationOptions", ["fallbackFlags": ["-std=c++20"]]))
        #expect(same(params, "workspaceFolders", [["uri": "file:///work", "name": "work"]]))
        #expect(params["processId"] as? Int32 == ProcessInfo.processInfo.processIdentifier)
        #expect(params["locale"] as? String == AppLocale.current.id)
        // The shapes the strict servers reject anything else for (sourcekit-lsp).
        #expect(same(params, "capabilities", ["textDocument": [
            "semanticTokens": ["requests": ["full": true], "tokenTypes": [], "tokenModifiers": [], "formats": ["relative"]],
            "publishDiagnostics": ["tagSupport": ["valueSet": [1]], "versionSupport": true]
        ]]))
    }

    @Test func initializeWithoutARootOrOptions() async throws {
        let (_, body) = try opened(await LSPWire.frame(for: .request(id: 1, .initialize(rootUri: nil, options: nil))))
        let params = try #require(body["params"] as? [String: Any])
        #expect(isNil(params, "rootUri"))
        #expect(isNil(params, "initializationOptions"))
        #expect(isNil(params, "workspaceFolders"))
    }

    @Test func documentSync() async throws {
        let (length, open) = try opened(await LSPWire.frame(for: .didOpen(uri: "file:///a", languageId: "go", version: 3, text: "x\r\ny\"")))
        #expect(length > 0)
        #expect(open["method"] as? String == "textDocument/didOpen")
        #expect(isNil(open, "id"), "a notification carries no id")
        #expect(same(open, "params", ["textDocument": ["uri": "file:///a", "languageId": "go", "version": 3, "text": "x\r\ny\""]]))

        let change = LSPTextChange(startLine: 1, startChar: 2, endLine: 1, endChar: 4, text: "ab")
        let (_, incremental) = try opened(await LSPWire.frame(for: .didChange(uri: "file:///a", version: 4, changes: [change])))
        #expect(same(incremental, "params", ["textDocument": ["uri": "file:///a", "version": 4], "contentChanges": [[
            "range": ["start": ["line": 1, "character": 2], "end": ["line": 1, "character": 4]],
            "text": "ab"
        ]]]))

        let (_, full) = try opened(await LSPWire.frame(for: .didChangeFully(uri: "file:///a", version: 5, text: "whole")))
        #expect(full["method"] as? String == "textDocument/didChange")
        #expect(same(full, "params", ["textDocument": ["uri": "file:///a", "version": 5], "contentChanges": [["text": "whole"]]]))

        let (_, close) = try opened(await LSPWire.frame(for: .didClose(uri: "file:///a")))
        #expect(close["method"] as? String == "textDocument/didClose")
        #expect(same(close, "params", ["textDocument": ["uri": "file:///a"]]))
    }

    @Test func questionsAndReplies() async throws {
        let (_, tokens) = try opened(await LSPWire.frame(for: .request(id: 9, .semanticTokens(uri: "file:///t", version: 4))))
        #expect(tokens["id"] as? Int == 9)
        #expect(same(tokens, "params", ["textDocument": ["uri": "file:///t"]]))

        let (_, definition) = try opened(await LSPWire.frame(for: .request(
            id: 10, .definition(question: UUID(), uri: "file:///t", line: 2, character: 5))))
        #expect(definition["method"] as? String == "textDocument/definition")
        #expect(same(definition, "params", ["textDocument": ["uri": "file:///t"], "position": ["line": 2, "character": 5]]))

        let (_, initialized) = try opened(await LSPWire.frame(for: .initialized))
        #expect(initialized["method"] as? String == "initialized")

        let settings = try #require(LSPWire.frame(method: "workspace/didChangeConfiguration",
                                                  params: ["settings": ["pyright": ["typeCheckingMode": "standard"]]]))
        let (_, settingsBody) = try opened(await LSPWire.frame(for: .settings(settings)))
        #expect(settingsBody["method"] as? String == "workspace/didChangeConfiguration")
        #expect(same(settingsBody, "params", ["settings": ["pyright": ["typeCheckingMode": "standard"]]]))

        let (_, notFound) = try opened(await LSPWire.frame(for: .methodNotFound(id: 77)))
        #expect(notFound["id"] as? Int == 77)
        #expect(isNil(notFound, "method"), "no method: a response, not a request")
        #expect(same(notFound, "error", ["code": -32601, "message": "method not found"]))
    }

    // MARK: - Framing

    /// The body inside a framed message, cut at its own header — byte for
    /// byte what was framed, never a second serialization (the order of a
    /// dictionary's keys is nobody's guarantee).
    private func body(inside framed: Data) -> Data {
        let split = framed.range(of: Data("\r\n\r\n".utf8))!
        return Data(framed[split.upperBound...])
    }

    @Test func framesSplitAtTheirHeadersAndKeepTheTail() {
        let first = framed(["jsonrpc": "2.0", "id": 1])
        let second = framed(["jsonrpc": "2.0", "method": "x", "params": [:]])
        var buffer = first + second.prefix(10)
        // Bodies come out, never headers.
        #expect(LSPWire.frames(from: &buffer) == [body(inside: first)])
        buffer += second.dropFirst(10)
        #expect(LSPWire.frames(from: &buffer) == [body(inside: second)])
        #expect(buffer.isEmpty)
    }

    @Test func aHeaderThatIsNotAContentLengthOneIsSkipped() {
        var buffer = Data("garbage without a length\r\n\r\n".utf8) + framed(["jsonrpc": "2.0", "id": 2])
        #expect(LSPWire.frames(from: &buffer).count == 1)
        #expect(buffer.isEmpty)
    }

    @Test func aNegativeLengthIsNotALength() {
        // It once built an invalid body range and took the editor down.
        var buffer = Data("Content-Length: -5\r\n\r\n".utf8)
        #expect(LSPWire.frames(from: &buffer).isEmpty)
        #expect(buffer.isEmpty, "the header is skipped, not retried forever")
    }

    @Test func anEmptyBufferHoldsNoFrames() {
        var buffer = Data()
        #expect(LSPWire.frames(from: &buffer).isEmpty)
    }

    /// A length no frame can have is garbage, skipped like one: `Int.max`
    /// once overflowed the body's end, and a length past any frame made the
    /// parser wait forever for a body that could never arrive.
    @Test func aLengthNoFrameCanHaveIsGarbage() {
        let absurd = Data("Content-Length: 9223372036854775807\r\n\r\n".utf8)
        let beyond = Data("Content-Length: \(LSPWire.maximumFrameBytes + 1)\r\n\r\n".utf8)
        let follow = framed(["jsonrpc": "2.0", "id": 3])
        var buffer = absurd + beyond + follow
        #expect(LSPWire.frames(from: &buffer) == [body(inside: follow)])
        #expect(buffer.isEmpty)
    }

    @Test func theLargestBelievableLengthStillWaitsForItsBody() {
        var buffer = Data("Content-Length: \(LSPWire.maximumFrameBytes)\r\n\r\n".utf8)
        #expect(LSPWire.frames(from: &buffer).isEmpty)
        #expect(!buffer.isEmpty, "believed, so the header stays until its body arrives")
    }

    // MARK: - Incoming

    /// What a client with three requests out is waiting for, by wire id.
    private var waiting: [Int: LSPWire.Request] {
        [0: .initialize(rootUri: nil, options: nil),
         1: .semanticTokens(uri: "file:///u", version: 1),
         2: .definition(question: UUID(), uri: "file:///u", line: 0, character: 0)]
    }

    @Test func anInitializeAnswerCarriesTheLegend() async {
        let frame = body(["jsonrpc": "2.0", "id": 0, "result": ["capabilities": [
            "semanticTokensProvider": ["legend": ["tokenTypes": ["keyword", "string"], "tokenModifiers": ["declaration"]]]
        ]]])
        #expect(await LSPWire.decode(frame, answering: waiting, legend: []) == .answered(id: 0, answer: .initialize(tokenTypes: ["keyword", "string"])))
        let bare = body(["jsonrpc": "2.0", "id": 0, "result": ["capabilities": [:]]])
        #expect(await LSPWire.decode(bare, answering: waiting, legend: []) == .answered(id: 0, answer: .initialize(tokenTypes: [])))
    }

    @Test func aRejectedHandshakeIsToldFromAnUnreadableOne() async {
        let rejected = body(["jsonrpc": "2.0", "id": 0, "error": ["code": -32602, "message": "no"]])
        #expect(await LSPWire.decode(rejected, answering: waiting, legend: []) == .answered(id: 0, answer: .rejected))
        let unreadable = body(["jsonrpc": "2.0", "id": 0])
        #expect(await LSPWire.decode(unreadable, answering: waiting, legend: []) == .answered(id: 0, answer: .unreadable))
    }

    /// The semtok deltas are resolved against the legend, and a type the
    /// legend does not know is "unknown", never a crash.
    @Test func tokensAreDecodedFromTheirDeltas() async {
        let frame = body(["jsonrpc": "2.0", "id": 1, "result": ["data": [
            0, 0, 4, 0, 0,      // line 0, col 0, len 4, type 0
            0, 5, 3, 1, 0,      // line 0, col 5, len 3, type 1
            2, 2, 7, 9, 0       // line 2, col 2, len 7, type 9 (outside the legend)
        ]]])
        let expected: [SemanticToken] = [
            SemanticToken(line: 0, startChar: 0, length: 4, type: "keyword", modifiers: 0),
            SemanticToken(line: 0, startChar: 5, length: 3, type: "string", modifiers: 0),
            SemanticToken(line: 2, startChar: 2, length: 7, type: "unknown", modifiers: 0),
        ]
        #expect(await LSPWire.decode(frame, answering: waiting, legend: ["keyword", "string"]) == .answered(id: 1, answer: .tokens(expected)))
    }

    /// The server is not trusted with its own arithmetic. A type index
    /// below zero once indexed the legend from behind, a huge delta
    /// overflowed the running position; both trapped. Each is refused here,
    /// and the tokens before it stand.
    @Test func tokensTheServerGetsWrongAreRefused() async {
        let legend = ["keyword"]
        let first = SemanticToken(line: 0, startChar: 0, length: 3, type: "keyword", modifiers: 0)

        func decoded(_ data: [Int]) async -> [SemanticToken] {
            let frame = body(["jsonrpc": "2.0", "id": 1, "result": ["data": data]])
            guard case .answered(_, .tokens(let tokens)) = await LSPWire.decode(frame, answering: waiting, legend: legend) else {
                Issue.record("not a tokens answer")
                return []
            }
            return tokens
        }
        // A type index below zero is outside the legend.
        #expect(await decoded([0, 0, 3, -1, 0]) == [SemanticToken(line: 0, startChar: 0, length: 3, type: "unknown", modifiers: 0)])
        // A line no LSP position can name (the protocol's are 32-bit unsigned).
        #expect(await decoded([0, 0, 3, 0, 0,  9_223_372_036_854_775_807, 0, 1, 0, 0]) == [first])
        // A negative length, a negative delta.
        #expect(await decoded([0, 0, 3, 0, 0,  1, 0, -1, 0, 0]) == [first])
        #expect(await decoded([0, 0, 3, 0, 0,  -1, 2, 1, 0, 0]) == [first])
        // What is merely far is a token.
        #expect(await decoded([0, 0, 3, 0, 0,  1_000_000, 4_000_000_000, 1, 0, 0]).count == 2)
    }

    @Test func aTokensAnswerWithoutDataIsUnreadable() async {
        let frame = body(["jsonrpc": "2.0", "id": 1, "result": [:]])
        #expect(await LSPWire.decode(frame, answering: waiting, legend: []) == .answered(id: 1, answer: .unreadable))
    }

    /// Location | Location[] | LocationLink[] | null — every shape the
    /// answer may take; anything unreadable is "not found".
    @Test func definitionAnswers() async {
        let location: [String: Any] = ["uri": "file:///b", "range": ["start": ["line": 3, "character": 1]]]
        let link: [String: Any] = ["targetUri": "file:///c", "targetSelectionRange": ["start": ["line": 9, "character": 0]]]
        let shapes: [Any] = [location, [location], link, [link]]
        let expected: [LSPDefinitionResult] = [
            .found(LSPDefinition(uri: "file:///b", line: 3, charUtf16: 1)),
            .found(LSPDefinition(uri: "file:///b", line: 3, charUtf16: 1)),
            .found(LSPDefinition(uri: "file:///c", line: 9, charUtf16: 0)),
            .found(LSPDefinition(uri: "file:///c", line: 9, charUtf16: 0)),
        ]
        for (shape, result) in zip(shapes, expected) {
            let frame = body(["jsonrpc": "2.0", "id": 2, "result": shape])
            #expect(await LSPWire.decode(frame, answering: waiting, legend: []) == .answered(id: 2, answer: .definition(result)))
        }
        let null = body(["jsonrpc": "2.0", "id": 2, "result": NSNull()])
        #expect(await LSPWire.decode(null, answering: waiting, legend: []) == .answered(id: 2, answer: .definition(.notFound)))
        let broken = body(["jsonrpc": "2.0", "id": 2, "result": ["uri": "file:///b", "range": ["start": ["line": "three"]]]])
        #expect(await LSPWire.decode(broken, answering: waiting, legend: []) == .answered(id: 2, answer: .definition(.notFound)))
        // A position the protocol cannot name is no position.
        let belowZero = body(["jsonrpc": "2.0", "id": 2, "result": ["uri": "file:///b", "range": ["start": ["line": -1, "character": 0]]]])
        #expect(await LSPWire.decode(belowZero, answering: waiting, legend: []) == .answered(id: 2, answer: .definition(.notFound)))
    }

    @Test func diagnosticsAreDecodedWithTheirVersion() async {
        let frame = body(["jsonrpc": "2.0", "method": "textDocument/publishDiagnostics", "params": [
            "uri": "file:///d", "version": 6, "diagnostics": [
                ["range": ["start": ["line": 1, "character": 0], "end": ["line": 1, "character": 2]], "severity": 2, "message": "warn"],
                ["range": ["start": ["line": 2, "character": 0], "end": ["line": 2, "character": 1]], "tags": [1], "message": "unused"],
                ["message": "no range: dropped"],
                ["range": ["start": ["line": -1, "character": 0], "end": ["line": 0, "character": 1]], "message": "before the first line: dropped"],
            ]
        ]])
        let items = [
            LSPDiagnostic(startLine: 1, startChar: 0, endLine: 1, endChar: 2, severity: 2, unnecessary: false, message: "warn"),
            LSPDiagnostic(startLine: 2, startChar: 0, endLine: 2, endChar: 1, severity: 1, unnecessary: true, message: "unused"),
        ]
        #expect(await LSPWire.decode(frame, answering: [:], legend: []) == .diagnostics(uri: "file:///d", version: 6, items: items))
    }

    /// `id` WITH `method` is a request from the server — it must never
    /// consume the pending answer of a request that happens to share the id.
    @Test func aServerRequestIsNotMistakenForAnAnswer() async {
        let frame = body(["jsonrpc": "2.0", "id": 0, "method": "workspace/configuration", "params": [:]])
        #expect(await LSPWire.decode(frame, answering: waiting, legend: []) == .request(id: 0))
    }

    @Test func whatIsNotForThisClientIsIgnored() async {
        let orphan = body(["jsonrpc": "2.0", "id": 0, "result": ["capabilities": [:]]])
        #expect(await LSPWire.decode(orphan, answering: [:], legend: []) == .ignored, "a response to a request nobody waits for")
        #expect(await LSPWire.decode(Data("not json".utf8), answering: waiting, legend: []) == .ignored)
        let textId = body(["jsonrpc": "2.0", "id": "text", "method": "window/showMessage"])
        #expect(await LSPWire.decode(textId, answering: waiting, legend: []) == .ignored, "a string id, like a notification")
        let progress = body(["jsonrpc": "2.0", "method": "$/progress", "params": [:]])
        #expect(await LSPWire.decode(progress, answering: waiting, legend: []) == .ignored)
    }

    // MARK: - The premise

    /// The premise of the whole model, pinned: a function marked
    /// `@concurrent`, awaited from the main actor, runs elsewhere. A job
    /// queued on the actor before the call must get in before the call
    /// returns — had the work stayed on the actor, it could not have.
    /// (`NonisolatedNonsendingByDefault` is what would break it without the
    /// attribute, with no compile error.)
    @Test @MainActor func decodingLeavesTheMainActorFree() async {
        let frame = body(["jsonrpc": "2.0", "id": 1, "result": ["data": Array(repeating: 0, count: 400_000)]])
        var gotIn = false
        let queued = Task { @MainActor in gotIn = true }
        _ = await LSPWire.decode(frame, answering: waiting, legend: [])
        #expect(gotIn, "the decode kept the main actor")
        await queued.value
    }

    @Test @MainActor func framingALargeDocumentLeavesTheMainActorFree() async {
        var gotIn = false
        let queued = Task { @MainActor in gotIn = true }
        _ = await LSPWire.frame(for: .didOpen(uri: "file:///big", languageId: "go", version: 1,
                                              text: String(repeating: "x", count: 4_000_000)))
        #expect(gotIn, "the framing kept the main actor")
        await queued.value
    }
}

import Foundation
import SwimCore

/// The LSP wire format — JSON-RPC 2.0 over `Content-Length: N\r\n\r\n`
/// frames — and nothing else: pure functions from values to frames and
/// back. No state, no I/O and no isolation of its own, which is the point:
/// the heavy half of talking to a server (serializing a didOpen's text,
/// parsing a semantic-tokens answer) is awaited from the main actor and so
/// runs off it, while the protocol's state machine stays in LSPClient.
///
/// The two heavy functions leave the actor by `@concurrent`: a function
/// with no isolation runs on the generic executor under today's default,
/// but on the CALLER's actor under `NonisolatedNonsendingByDefault`, with
/// no compile error to warn. The attribute holds in both modes, and
/// LSPWireTests pins what it promises (decodingLeavesTheMainActorFree).
///
/// The server is not trusted. A length that cannot be a frame's, a token
/// delta that cannot be a position, a range below zero — each is refused
/// here, where the wire ends, instead of trapping further in.
///
/// Dictionaries are raw `[String: Any]` on purpose — simplicity over
/// Codable. Each is built and consumed within one function call, so none
/// crosses an isolation boundary: what crosses is values and `Data`.
enum LSPWire {

    /// A request on its way out — and, once sent, what the client remembers
    /// about it: one value tells the writer how to frame the request and
    /// the reader how to decode its answer.
    enum Request: Sendable {
        /// The handshake. `options` is the server row's
        /// initializationOptions, serialized by the caller.
        case initialize(rootUri: String?, options: Data?)
        /// `version` is the document's version at the request — the editor's
        /// own number, not on the wire. It rides the request like a
        /// question's id, so that the answer can be judged when it lands:
        /// the tokens describe that version's text, and nothing newer.
        case semanticTokens(uri: String, version: Int)
        /// `question` is the application's own id of the ask. It rides the
        /// request and comes back with the answer, so that an answer names
        /// the question it answers.
        case definition(question: UUID, uri: String, line: Int, character: Int)
    }

    /// One message from the editor to the server.
    enum Outgoing: Sendable {
        case request(id: Int, Request)
        case initialized
        /// workspace/didChangeConfiguration, already framed by the caller.
        case settings(Data)
        case didOpen(uri: String, languageId: String, version: Int, text: String)
        case didChange(uri: String, version: Int, changes: [LSPTextChange])
        /// A full-sync didChange: a contentChange without a range replaces
        /// the whole document.
        case didChangeFully(uri: String, version: Int, text: String)
        case didClose(uri: String)
        /// The reply to a request from the server that this client does not
        /// implement.
        case methodNotFound(id: Int)
    }

    /// A request's answer, decoded.
    enum Answer: Sendable, Equatable {
        /// The handshake succeeded; the legend is what token type indices
        /// mean (empty when the server declares none).
        case initialize(tokenTypes: [String])
        /// The server rejected the handshake (an error response).
        case rejected
        case tokens([SemanticToken])
        case definition(LSPDefinitionResult)
        /// Nothing in it could be read — for the two requests whose answer
        /// cannot be "not found".
        case unreadable
    }

    /// One message from the server, decoded.
    enum Incoming: Sendable, Equatable {
        case answered(id: Int, answer: Answer)
        /// A request from the server (client/registerCapability,
        /// workspace/configuration, ...).
        case request(id: Int)
        case diagnostics(uri: String, version: Int?, items: [LSPDiagnostic])
        /// Nothing for this client: unparseable, or a response to a
        /// request it is no longer waiting for.
        case ignored
    }

    // --- Outgoing: values → frames ---

    /// Frames one message. Nil when it does not serialize — nothing is
    /// sent then.
    @concurrent
    static func frame(for message: Outgoing) async -> Data? {
        switch message {
        case .request(let id, let request):
            switch request {
            case .initialize(let rootUri, let options):
                return frame(id: id, method: "initialize",
                             params: initializeParams(rootUri: rootUri, options: options))
            case .semanticTokens(let uri, _):
                return frame(id: id, method: "textDocument/semanticTokens/full",
                             params: ["textDocument": ["uri": uri] as [String: Any]])
            case .definition(_, let uri, let line, let character):
                return frame(id: id, method: "textDocument/definition", params: [
                    "textDocument": ["uri": uri] as [String: Any],
                    "position": ["line": line, "character": character] as [String: Any]
                ])
            }
        case .initialized:
            return frame(method: "initialized", params: ["capabilities": [:] as [String: Any]])
        case .settings(let framed):
            return framed
        case .didOpen(let uri, let languageId, let version, let text):
            return frame(method: "textDocument/didOpen", params: [
                "textDocument": [
                    "uri": uri,
                    "languageId": languageId,
                    "version": version,
                    "text": text
                ] as [String: Any]
            ])
        case .didChange(let uri, let version, let changes):
            let contentChanges: [[String: Any]] = changes.map { change in
                [
                    "range": [
                        "start": ["line": change.startLine, "character": change.startChar] as [String: Any],
                        "end": ["line": change.endLine, "character": change.endChar] as [String: Any]
                    ] as [String: Any],
                    "text": change.text
                ] as [String: Any]
            }
            return frame(method: "textDocument/didChange", params: [
                "textDocument": ["uri": uri, "version": version] as [String: Any],
                "contentChanges": contentChanges
            ])
        case .didChangeFully(let uri, let version, let text):
            return frame(method: "textDocument/didChange", params: [
                "textDocument": ["uri": uri, "version": version] as [String: Any],
                "contentChanges": [["text": text] as [String: Any]]
            ])
        case .didClose(let uri):
            return frame(method: "textDocument/didClose",
                         params: ["textDocument": ["uri": uri] as [String: Any]])
        case .methodNotFound(let id):
            return errorResponse(id: id, code: -32601, message: "method not found")
        }
    }

    /// The `initialize` parameters.
    ///
    /// LSP 3.16: client semanticTokens capabilities require the `requests`
    /// object; `full`/`delta` live inside it. Putting them at the top level
    /// (server-provider shape) makes sourcekit-lsp 6.2+ reject initialize
    /// with "missing expected parameter: requests".
    ///
    /// Same strictness, one field over: publishDiagnostics is
    /// PublishDiagnosticsClientCapabilities — an object. A bare `true` made
    /// sourcekit-lsp reject initialize with -32602 ("Expected to decode
    /// Dictionary<String, Any> but found bool instead") while basedpyright
    /// tolerates it, which is why python worked and swift did not. Declare
    /// exactly what the client uses: semantic tokens — full requests only
    /// (delta is never requested and the decoder reads only the `data`
    /// shape), tagSupport [1] — the Unnecessary tag the client renders
    /// (servers do not send tags outside the declared set) — and
    /// versionSupport: basedpyright attaches the document version the
    /// client's freshness guard compares; sourcekit-lsp omits version
    /// either way, and the guard treats a missing version as fresh.
    ///
    /// Server-specific options (clangd: fallbackFlags) go in
    /// `initializationOptions` — servers that do not know the field ignore
    /// it. pyright ignores rootUri and requires workspaceFolders; without
    /// them it assumes "/" as the workspace root and analyzes nothing.
    private static func initializeParams(rootUri: String?, options: Data?) -> [String: Any] {
        let capabilities: [String: Any] = [
            "textDocument": [
                "semanticTokens": [
                    "requests": [
                        "full": true
                    ] as [String: Any],
                    "tokenTypes": [] as [String],
                    "tokenModifiers": [] as [String],
                    "formats": ["relative"] as [String]
                ] as [String: Any],
                "publishDiagnostics": [
                    "tagSupport": ["valueSet": [1]] as [String: Any],
                    "versionSupport": true
                ] as [String: Any]
            ] as [String: Any]
        ]

        var params: [String: Any] = [
            "processId": ProcessInfo.processInfo.processIdentifier,
            "capabilities": capabilities,
            // Diagnostics language: the app locale, regardless of the
            // system one (a French terminal must not get French
            // pyright messages) — see AppLocale.
            "locale": AppLocale.current.id
        ]
        if let uri = rootUri {
            params["rootUri"] = uri
            let name = (uri as NSString).lastPathComponent
            params["workspaceFolders"] = [["uri": uri, "name": name.isEmpty ? "workspace" : name]]
        }
        if let options, let parsed = try? JSONSerialization.jsonObject(with: options) {
            params["initializationOptions"] = parsed
        }
        return params
    }

    /// A request frame (with an id) or a notification frame (without
    /// one), serialized where the caller stands: the settings payload is
    /// the caller's own dictionary.
    static func frame(id: Int? = nil, method: String, params: [String: Any]) -> Data? {
        var message: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
        if let id { message["id"] = id }
        return wire(message)
    }

    /// A JSON-RPC error RESPONSE frame — no `method`, which is exactly
    /// what makes it a response rather than a request.
    private static func errorResponse(id: Int, code: Int, message: String) -> Data? {
        wire([
            "jsonrpc": "2.0",
            "id": id,
            "error": ["code": code, "message": message] as [String: Any]
        ])
    }

    /// The single point a message dictionary becomes a wire frame:
    /// serialize, then the `Content-Length` wrap — the serialization
    /// rules and the header format each exist exactly once (requests,
    /// notifications and error responses share them).
    private static func wire(_ message: [String: Any]) -> Data? {
        guard let body = try? JSONSerialization.data(withJSONObject: message) else { return nil }
        var frame = "Content-Length: \(body.count)\r\n\r\n".data(using: .ascii)!
        frame.append(body)
        return frame
    }

    // --- Incoming: frames → values ---

    /// The largest frame the client believes in. Beyond it a length is not
    /// a length but garbage: a real one is megabytes at most (didOpen stops
    /// at 5 MB, and an answer stays in that order).
    static let maximumFrameBytes = 256 * 1024 * 1024

    /// Splits the whole frames off the head of `buffer`, which keeps the
    /// tail of a frame still arriving. A header that does not carry a
    /// believable `Content-Length` is skipped up to its end — the stream
    /// resyncs at the next blank line.
    static func frames(from buffer: inout Data) -> [Data] {
        let separator = Data("\r\n\r\n".utf8)
        var frames: [Data] = []
        while let header = buffer.range(of: separator) {
            let bodyStart = header.upperBound
            guard let length = contentLength(ofHeader: buffer.subdata(in: 0..<header.lowerBound)) else {
                buffer.removeSubrange(0..<bodyStart)
                continue
            }
            // Compared without adding: the body's end cannot overflow, and
            // the parser never waits for a body that cannot arrive.
            guard length <= buffer.count - bodyStart else { break }
            frames.append(buffer.subdata(in: bodyStart..<(bodyStart + length)))
            buffer.removeSubrange(0..<(bodyStart + length))
        }
        return frames
    }

    /// `Content-Length: N` of a frame header; nil for anything else. A
    /// negative length is no length at all (it once made the body range
    /// invalid and took the editor down), and neither is one beyond any
    /// frame.
    private static func contentLength(ofHeader header: Data) -> Int? {
        guard let text = String(data: header, encoding: .ascii),
              let field = text.range(of: "Content-Length: ") else { return nil }
        let rest = text[field.upperBound...]
        let parts = rest.split(separator: "\r\n", maxSplits: 1, omittingEmptySubsequences: false)
        guard let value = parts.first, let length = Int(value),
              (0...maximumFrameBytes).contains(length) else { return nil }
        return length
    }

    /// Decodes one frame from the server. A response is read as the answer
    /// to the request it names: `requests` is what the client was waiting
    /// for when the frame was taken, `legend` what token type indices mean.
    @concurrent
    static func decode(_ frame: Data, answering requests: [Int: Request], legend: [String]) async -> Incoming {
        guard let json = try? JSONSerialization.jsonObject(with: frame) as? [String: Any] else { return .ignored }
        // JSON-RPC: a frame with `id` is a RESPONSE to our request only
        // when it carries no `method`. `id` + `method` is a REQUEST from
        // the server (client/registerCapability, workspace/configuration,
        // window/workDoneProgress/create) whose id comes from the
        // server's own counter: consuming a pending request on it would
        // probabilistically drop the colliding request's parse (an
        // initialize lost this way leaves the client forever
        // uninitialized). Spec-compliant servers send such requests only
        // when the matching client capability is declared — swim declares
        // none today, so this branch is spec correctness plus armor for
        // the day one is (or a sloppy server appears). The client replies
        // MethodNotFound — servers must tolerate it (LSP 3.17), while an
        // unanswered request can block the server feature waiting on it.
        // Requests with string ids are ignored like notifications.
        let method = json["method"] as? String
        if let id = json["id"] as? Int {
            if method != nil { return .request(id: id) }
            guard let request = requests[id] else { return .ignored }
            return .answered(id: id, answer: answer(to: request, in: json, legend: legend))
        }
        if method == "textDocument/publishDiagnostics",
           let params = json["params"] as? [String: Any],
           let uri = params["uri"] as? String {
            return .diagnostics(uri: uri,
                                version: params["version"] as? Int,
                                items: (params["diagnostics"] as? [Any] ?? []).compactMap(decodeDiagnostic))
        }
        return .ignored
    }

    private static func answer(to request: Request, in json: [String: Any], legend: [String]) -> Answer {
        switch request {
        case .initialize:
            guard let result = json["result"] as? [String: Any] else {
                // No result: a rejected handshake (error response) — the
                // server process often keeps running while never becoming
                // initialized. Anything else is simply unreadable.
                return json["error"] == nil ? .unreadable : .rejected
            }
            let legend = (result["capabilities"] as? [String: Any])
                .flatMap { $0["semanticTokensProvider"] as? [String: Any] }
                .flatMap { $0["legend"] as? [String: Any] }
            return .initialize(tokenTypes: legend?["tokenTypes"] as? [String] ?? [])
        case .semanticTokens:
            guard let result = json["result"] as? [String: Any],
                  let data = result["data"] as? [Int] else { return .unreadable }
            return .tokens(tokens(data, legend: legend))
        case .definition:
            // Handles Location | Location[] | LocationLink[] | null result
            // shapes; whatever does not read as a location is "not found".
            return .definition(definition(json["result"]))
        }
    }

    /// The semtok protocol: runs of five ints — Δline, Δstart, length,
    /// type, modifiers — each relative to the token before it. The server
    /// is not trusted: a type the legend does not know is "unknown", and a
    /// delta that cannot be a position ends the list — what follows such a
    /// one would be relative to nothing.
    private static func tokens(_ data: [Int], legend: [String]) -> [SemanticToken] {
        var tokens = [SemanticToken]()
        var line = 0
        var char = 0
        var i = 0
        while i + 4 < data.count {
            let deltaLine = data[i]
            let deltaStart = data[i + 1]
            let length = data[i + 2]
            let type = data[i + 3]
            let modifiers = data[i + 4]

            // No token starts before the first line or column, or has a
            // negative length: the protocol's numbers are unsigned.
            guard deltaLine >= 0, deltaStart >= 0, length >= 0 else { return tokens }
            if deltaLine > 0 {
                guard let nextLine = moved(line, by: deltaLine) else { return tokens }
                line = nextLine
                char = deltaStart
            } else {
                guard let nextChar = moved(char, by: deltaStart) else { return tokens }
                char = nextChar
            }
            guard isPosition(char) else { return tokens }
            tokens.append(SemanticToken(
                line: line,
                startChar: char,
                length: length,
                type: legend.indices.contains(type) ? legend[type] : "unknown",
                modifiers: modifiers
            ))
            i += 5
        }
        return tokens
    }

    /// `position + delta` when the result is an LSP position; nil when the
    /// sum overflows or names no position the protocol can.
    private static func moved(_ position: Int, by delta: Int) -> Int? {
        let (sum, overflow) = position.addingReportingOverflow(delta)
        return overflow || !isPosition(sum) ? nil : sum
    }

    /// An LSP position or length: unsigned 32-bit, says the protocol. What
    /// lies beyond is not a number this editor will do arithmetic on.
    private static func isPosition(_ value: Int) -> Bool {
        (0...Int(UInt32.max)).contains(value)
    }

    private static func definition(_ result: Any?) -> LSPDefinitionResult {
        guard let result, !(result is NSNull) else { return .notFound }
        var location = result as? [String: Any]
        if location == nil, let array = result as? [Any] {
            location = array.first as? [String: Any]
        }
        guard let loc = location,
              let uri = (loc["uri"] as? String) ?? (loc["targetUri"] as? String),
              let range = (loc["range"] as? [String: Any])
                  ?? (loc["targetSelectionRange"] as? [String: Any])
                  ?? (loc["targetRange"] as? [String: Any]),
              let start = range["start"] as? [String: Any],
              let line = start["line"] as? Int,
              let character = start["character"] as? Int,
              isPosition(line), isPosition(character) else {   // a position the protocol cannot name is no position
            return .notFound
        }
        return .found(LSPDefinition(uri: uri, line: line, charUtf16: character))
    }

    /// One publishDiagnostics entry: its range must be complete, the rest
    /// has defaults.
    static func decodeDiagnostic(_ raw: Any) -> LSPDiagnostic? {
        guard let dict = raw as? [String: Any],
              let range = dict["range"] as? [String: Any],
              let start = range["start"] as? [String: Any],
              let startLine = start["line"] as? Int,
              let startChar = start["character"] as? Int,
              let end = range["end"] as? [String: Any],
              let endLine = end["line"] as? Int,
              let endChar = end["character"] as? Int,
              isPosition(startLine), isPosition(startChar),
              isPosition(endLine), isPosition(endChar) else { return nil }
        return LSPDiagnostic(
            startLine: startLine,
            startChar: startChar,
            endLine: endLine,
            endChar: endChar,
            severity: dict["severity"] as? Int ?? 1,
            unnecessary: (dict["tags"] as? [Int])?.contains(1) ?? false,
            message: dict["message"] as? String ?? ""
        )
    }
}

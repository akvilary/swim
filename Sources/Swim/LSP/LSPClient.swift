import Foundation
import SwimCore

/// What a client hands its owner — on the main actor, in the order it
/// arrived, nothing coalesced.
@MainActor
protocol LSPClientDelegate: AnyObject {
    func lspClient(_ client: LSPClient, didProvide tokens: [SemanticToken], for uri: String)
    func lspClient(_ client: LSPClient, didPublish diagnostics: [LSPDiagnostic], for uri: String)
    /// The answer to `requestDefinition`, naming its question.
    func lspClient(_ client: LSPClient, didAnswer question: UUID, with result: LSPDefinitionResult)
}

/// One language-server session over stdio JSON-RPC.
///
/// The protocol's state is main-actor state, like everything else that
/// acts on the editor: the owner asks `isReady`, sends a didChange and
/// stops the server synchronously, so the truth has to be where the owner
/// is. The process itself is not its business — `LSPTransport` runs the
/// server and hands over two streams (the client's messages out, the
/// server's bytes in); the tests bind the same seam to streams of their own.
///
/// Only what must not happen on the main actor leaves it:
///
/// - building a frame (a didOpen is megabytes of JSON) is pure work in
///   LSPWire, awaited — it runs off the actor, and the state it comes
///   back to is re-read after the await;
/// - decoding a frame (a semantic-tokens answer is megabytes of JSON) the
///   same way.
///
/// Results go straight to the delegate, in arrival order. There is no
/// queue, no lock and no polling: an actor runs one job at a time, and
/// every job here is synchronous between its awaits.
@MainActor
final class LSPClient {
    weak var delegate: LSPClientDelegate?

    /// The transport while the server runs: cancelling it stops the server
    /// (LSPTransport). Kept after a stop — `settled()` waits on it.
    private var transport: Task<Void, Never>?
    /// Consumes the server's output, in order; ends with it.
    private var receiving: Task<Void, Never>?
    /// Where queued messages go — the transport's writer reads the other
    /// end. Nil once the client is stopped: a stopped client sends nothing.
    private var outlet: AsyncStream<LSPWire.Outgoing>.Continuation?
    private var buffer = Data()
    private var alive = false
    private var initialized = false

    /// Sent requests nobody has answered yet, by their wire id — and what
    /// their answer means. A dead client registers none: the answer can
    /// never come.
    private var pendingRequests: [Int: LSPWire.Request] = [:]
    private var nextRequestId = 1
    private var tokenTypes: [String] = []
    /// didOpens requested before initialize completed, replayed after. An
    /// array with per-URI dedup (latest text wins): opening a second file
    /// during startup must not swallow the first one's session.
    private var pendingDidOpens: [(uri: String, languageId: String, text: String)] = []
    /// A workspace/didChangeConfiguration frame requested before
    /// initialize completed — sent right before the didOpen replay, so
    /// replayed documents are analyzed under the final settings. Single
    /// slot, last write wins (settings are all-or-nothing per server).
    private var pendingConfiguration: Data?
    /// Last document version SENT per URI. Versions are per-document and
    /// only increase, across re-opens — a tab closed and re-opened never
    /// restarts at 0, so a late publishDiagnostics from its previous
    /// incarnation cannot pass the freshness guard.
    private var documentVersions: [String: Int] = [:]

    init() {}

    var isReady: Bool { initialized && alive }
    var isAlive: Bool { alive }

    /// Starts the server and opens the handshake on its transport. The
    /// executable is checked here, synchronously — a path that is not one
    /// never comes alive, and the owner's next edit reaps the client.
    func start(executable: String, arguments: [String] = [], rootUri: String?,
               initializationOptions: [String: Any]? = nil) {
        guard FileManager.default.fileExists(atPath: executable),
              FileManager.default.isExecutableFile(atPath: executable) else { return }
        let (messages, outlet) = AsyncStream.makeStream(of: LSPWire.Outgoing.self)
        let (output, inlet) = AsyncStream.makeStream(of: Data.self)
        guard attach(write: outlet, chunks: output, rootUri: rootUri,
                     initializationOptions: initializationOptions) else { return }
        transport = Task {
            await LSPTransport.run(executable: executable, arguments: arguments,
                                   messages: messages, output: inlet)
        }
    }

    /// Binds the client to a transport — what `start` does with a server
    /// process — and opens the handshake: from here the client is alive and
    /// `initialize` is out. False when the client is already bound (one
    /// transport to a client: a second reader would cut the first one's
    /// frames). Internal for the tests, which bind it to streams of their own.
    @discardableResult
    func attach(write outlet: AsyncStream<LSPWire.Outgoing>.Continuation,
                chunks: AsyncStream<Data>,
                rootUri: String?, initializationOptions: [String: Any]? = nil) -> Bool {
        guard receiving == nil else { return false }
        self.outlet = outlet
        alive = true
        receiving = Task { [weak self] in
            for await chunk in chunks { await self?.receive(chunk) }
            self?.outputEnded()
        }
        sendRequest(.initialize(rootUri: rootUri,
                                options: initializationOptions.flatMap { try? JSONSerialization.data(withJSONObject: $0) }))
        return true
    }

    /// Stops the server: nothing more is sent, and the transport is told to
    /// end — the library closes the server's input, then terminates it
    /// (SIGTERM, a second's grace, SIGKILL). Returns at once; `settled()`
    /// is how a shutdown waits for the processes.
    func stop() {
        alive = false
        outlet?.finish()
        outlet = nil
        transport?.cancel()
    }

    /// Returns when the server is gone and nothing of this client runs —
    /// after `stop()`, or by itself once the server died.
    func settled() async {
        await transport?.value
        await receiving?.value
    }

    // MARK: - Outgoing: the editor's commands

    /// Pushes workspace settings (e.g. `{"pyright": {...}}`) via
    /// workspace/didChangeConfiguration — the only settings channel
    /// basedpyright actually reads: its initializationOptions carries
    /// nothing but disablePullDiagnostics. Safe before initialize: the
    /// frame is kept and replayed once the handshake completes.
    func applyWorkspaceSettings(_ sections: [String: Any]) {
        guard let frame = LSPWire.frame(method: "workspace/didChangeConfiguration", params: ["settings": sections]) else { return }
        guard initialized else {
            pendingConfiguration = frame
            return
        }
        send(.settings(frame))
    }

    func openDocument(uri: String, languageId: String, text: String) {
        // A dead client accepts nothing — not even the pre-init stash:
        // initialize will never complete now, and stashed didOpens would
        // sit inert until the owner drops the whole client. Same guard in
        // changeDocument/reloadDocument keeps them from bumping
        // documentVersions for frames that cannot be written.
        guard alive else { return }
        guard initialized else {
            // Not initialized yet: stash for replay after initialize. A
            // re-open of the same URI replaces the stashed text.
            pendingDidOpens.removeAll { $0.uri == uri }
            pendingDidOpens.append((uri: uri, languageId: languageId, text: text))
            return
        }
        let version = nextVersion(uri)
        send(.didOpen(uri: uri, languageId: languageId, version: version, text: text))
        requestSemanticTokens(uri: uri)
    }

    func changeDocument(uri: String, changes: [LSPTextChange]) {
        guard alive, initialized else { return }
        send(.didChange(uri: uri, version: nextVersion(uri), changes: changes))
    }

    /// Full-sync didChange after an external rewrite (e.g. a git discard
    /// from the panel reloaded the buffer): the server's cached semantic
    /// tokens are stale — they are re-requested.
    func reloadDocument(uri: String, text: String) {
        guard alive, initialized else { return }
        send(.didChangeFully(uri: uri, version: nextVersion(uri), text: text))
        requestSemanticTokens(uri: uri)
    }

    func closeDocument(uri: String) {
        guard alive else { return }
        // Closed before the handshake: the server never saw the document,
        // so there is nothing to tell it — only a didOpen to unstash. A
        // didClose sent ahead of `initialized` would be refused by nobody
        // and the replay that follows would open what was just closed.
        guard initialized else {
            pendingDidOpens.removeAll { $0.uri == uri }
            return
        }
        send(.didClose(uri: uri))
    }

    /// The tokens name their document's current version (see
    /// `LSPWire.Request.semanticTokens`): an answer that outlives an edit
    /// is dropped in `handle`, not painted.
    func requestSemanticTokens(uri: String) {
        sendRequest(.semanticTokens(uri: uri, version: documentVersions[uri] ?? 0))
    }

    /// Asks where the symbol at `line`/`character` (UTF-16) of `uri` is
    /// defined. The answer comes back to the delegate naming `question`.
    func requestDefinition(id question: UUID, uri: String, line: Int, character: Int) {
        sendRequest(.definition(question: question, uri: uri, line: line, character: character))
    }

    /// Advances the per-document version.
    private func nextVersion(_ uri: String) -> Int {
        let version = (documentVersions[uri] ?? 0) + 1
        documentVersions[uri] = version
        return version
    }

    /// Registers a request under the next wire id, then queues it: the
    /// frame is not even built before the answer can arrive.
    private func sendRequest(_ request: LSPWire.Request) {
        guard alive else { return }
        let id = nextRequestId
        nextRequestId += 1
        pendingRequests[id] = request
        send(.request(id: id, request))
    }

    /// Queues a message for the server. The transport's writer delivers
    /// everything that was queued before it first: one reader, in order.
    private func send(_ message: LSPWire.Outgoing) {
        guard alive, let outlet else { return }
        outlet.yield(message)
    }

    // MARK: - Incoming: the server's output

    private func receive(_ chunk: Data) async {
        buffer.append(chunk)
        for frame in LSPWire.frames(from: &buffer) {
            guard alive else { return }     // stopped meanwhile: a megabyte answer is not worth parsing
            await handle(frame)
        }
    }

    private func handle(_ frame: Data) async {
        // Decoding is the heavy step and runs off the actor. Anything may
        // have happened to this client meanwhile — a stop, a new request —
        // so everything below is read again from the current state.
        let incoming = await LSPWire.decode(frame, answering: pendingRequests, legend: tokenTypes)
        guard alive else { return }
        switch incoming {
        case .ignored:
            break
        case .request(let id):
            send(.methodNotFound(id: id))
        case .diagnostics(let uri, let version, let items):
            // A publish tagged with a version older than what we last
            // sent describes superseded content — drop it instead of
            // flashing stale underlines at the user. A missing version
            // is fresh (sourcekit-lsp sends none).
            if let version, let lastSent = documentVersions[uri], version < lastSent { return }
            delegate?.lspClient(self, didPublish: items, for: uri)
        case .answered(let id, let answer):
            switch (pendingRequests.removeValue(forKey: id), answer) {
            case (.initialize?, .initialize(let legend)):
                becameReady(legend: legend)
            case (.initialize?, .rejected):
                // A rejected handshake: the server process often keeps
                // running while never becoming initialized. Mark dead,
                // mirroring the end of output — the owner then reports
                // honestly and removes the client instead of the silence
                // that hid this.
                alive = false
            case (.semanticTokens(let uri, let version)?, .tokens(let tokens)):
                // The diagnostics rule: an answer to a request made for an
                // older version describes superseded content — its
                // positions are the old document's, and after an edit that
                // changed the line count the editor has just dropped its
                // whole token set for exactly that reason. Dropped here;
                // the builtin layer paints meanwhile, and a request for
                // the current version is out or follows.
                if let lastSent = documentVersions[uri], version < lastSent { break }
                delegate?.lspClient(self, didProvide: tokens, for: uri)
            case (.definition(let question, _, _, _)?, .definition(let result)):
                delegate?.lspClient(self, didAnswer: question, with: result)
            default:
                break       // an answer that does not read, or to a request nobody waits for
            }
        }
    }

    private func becameReady(legend: [String]) {
        tokenTypes = legend
        initialized = true

        send(.initialized)
        if let configuration = pendingConfiguration {
            pendingConfiguration = nil
            send(.settings(configuration))
        }
        let replay = pendingDidOpens
        pendingDidOpens.removeAll()
        for document in replay {
            openDocument(uri: document.uri, languageId: document.languageId, text: document.text)
        }
    }

    /// End of the server's output: the server is gone. Marking dead here
    /// is what makes `isAlive` false — without it a crashed server stays
    /// alive forever, `isReady` never recovers, and the owner's dead-client
    /// removal never fires. After `stop()` it still runs — the reader's
    /// task ends there too — and finds `alive` already cleared.
    private func outputEnded() {
        guard alive else { return }
        alive = false
    }
}

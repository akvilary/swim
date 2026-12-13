import Testing
import Foundation
#if canImport(Glibc)
@preconcurrency import Glibc
#else
@preconcurrency import Darwin
#endif
@testable import Swim

/// `LSPTransport` over real processes: the client's messages must reach the
/// server as whole frames, in order, whatever the server does with its
/// input — and a server that cannot be written to, or is stopped, must
/// really end.
@MainActor
@Suite struct LSPTransportTests {
    init() {
        // May write into a server's input (GlibcOrDarwin.ignoreSIGPIPE).
        GlibcOrDarwin.ignoreSIGPIPE()
    }


    private static let big = "file:///big.go"

    /// The messages as JSON bodies, built independently of the transport.
    private func bodies(of messages: [LSPWire.Outgoing]) async -> [[String: Any]] {
        var data = Data()
        for message in messages {
            if let frame = await LSPWire.frame(for: message) { data.append(frame) }
        }
        return bodies(in: data)
    }

    /// The JSON bodies inside a stretch of wire.
    private func bodies(in data: Data) -> [[String: Any]] {
        var buffer = data
        return LSPWire.frames(from: &buffer).compactMap {
            (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any]
        }
    }

    /// Same frames, same order. Compared as JSON: two serializations of one
    /// dictionary need not agree on key order.
    private func sameFrames(_ a: [[String: Any]], _ b: [[String: Any]]) -> Bool {
        a.count == b.count
            && zip(a, b).allSatisfy { ($0 as NSDictionary).isEqual(to: $1) }
    }

    /// Runs `program` as the server with `messages` for it; returns what
    /// the server wrote, once the transport has ended.
    private func served(_ program: String, arguments: [String] = [],
                        _ messages: [LSPWire.Outgoing]) async -> (output: Data, transport: Task<Void, Never>) {
        let (stream, outlet) = AsyncStream.makeStream(of: LSPWire.Outgoing.self)
        let (output, inlet) = AsyncStream.makeStream(of: Data.self)
        for message in messages { outlet.yield(message) }
        outlet.finish()
        let transport = Task {
            await LSPTransport.run(executable: program, arguments: arguments, messages: stream, output: inlet)
        }
        var received = Data()
        for await chunk in output { received.append(chunk) }
        return (received, transport)
    }

    /// The process id a server script wrote for its own pid.
    private func pid(in file: String) -> Int32? {
        Int32((try? String(contentsOfFile: file, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
    }

    private func messages() -> [LSPWire.Outgoing] {
        [.request(id: 1, .initialize(rootUri: nil, options: nil)),
         .initialized,
         // Far more than a pipe holds.
         .didOpen(uri: Self.big, languageId: "go", version: 1, text: String(repeating: "x", count: 300_000)),
         .didClose(uri: Self.big)]
    }

    @Test func everyFrameReachesTheServerWholeAndInOrder() async {
        guard FileManager.default.isExecutableFile(atPath: "/bin/sh"),
              FileManager.default.isExecutableFile(atPath: "/bin/cat") else { return }
        // The server leaves its input unread for a while: the writer waits
        // for room and loses nothing.
        let (output, transport) = await served("/bin/sh", arguments: ["-c", "sleep 0.3; exec cat"], messages())
        #expect(sameFrames(bodies(in: output), await bodies(of: messages())))
        await transport.value
    }

    @Test func theMessagesOfAQuietServerArriveToo() async {
        guard FileManager.default.isExecutableFile(atPath: "/bin/cat") else { return }
        let (output, transport) = await served("/bin/cat", messages())
        #expect(sameFrames(bodies(in: output), await bodies(of: messages())))
        await transport.value
    }

    /// A half-open server — input closed, output still open — must not sit
    /// ready forever: the frame that cannot be written ends the run, and
    /// the process with it.
    @Test func aHalfOpenServerEndsTheRunAtOnce() async {
        guard FileManager.default.isExecutableFile(atPath: "/bin/sh") else { return }
        let before = ContinuousClock.now
        let (output, transport) = await served("/bin/sh", arguments: ["-c", "exec 0<&-; \(loneServer)"], messages())
        #expect(output.isEmpty)
        await transport.value
        #expect(ContinuousClock.now - before < endedWhileTheServerLived, "the half-open server was waited for")
    }

    @Test func aMissingExecutableEndsTheOutputAtOnce() async {
        let (output, transport) = await served("/nonexistent/swim-test-server", messages())
        #expect(output.isEmpty)
        await transport.value
    }

    @Test func anExitedServerEndsTheOutput() async {
        guard FileManager.default.isExecutableFile(atPath: "/bin/true") else { return }
        let (output, transport) = await served("/bin/true", messages())
        #expect(output.isEmpty)
        await transport.value
    }

    /// Cancelling the transport is how a client stops its server: the run
    /// returns long before the server would have exited, and the server is
    /// gone — not merely signalled.
    @Test func cancellingEndsTheServer() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/bin/sh") else { return }
        try await withTempDirectory("transport-pid") { dir in
            let pidFile = dir + "/pid"
            let (stream, outlet) = AsyncStream.makeStream(of: LSPWire.Outgoing.self)
            let (output, inlet) = AsyncStream.makeStream(of: Data.self)
            let transport = Task {
                await LSPTransport.run(executable: "/bin/sh",
                                       arguments: ["-c", "echo $$ > \(pidFile); exec \(loneServer)"],
                                       messages: stream, output: inlet)
            }
            await eventually { FileManager.default.fileExists(atPath: pidFile) }
            guard let pid = pid(in: pidFile) else { transport.cancel(); return }
            #expect(kill(pid, 0) == 0, "the server is not running")

            let before = ContinuousClock.now
            transport.cancel()
            await transport.value
            for await _ in output {}                 // the output ends with the run
            #expect(kill(pid, 0) == -1, "the server survived its stop")
            #expect(ContinuousClock.now - before < endedWhileTheServerLived, "the stop waited for the server's natural end")
            _ = outlet
        }
    }

    /// A server that ignores SIGTERM still dies: the grace ends in SIGKILL.
    @Test func aServerThatIgnoresSIGTERMIsKilledAnyway() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/bin/sh") else { return }
        try await withTempDirectory("transport-pid") { dir in
            let pidFile = dir + "/pid"
            let (stream, outlet) = AsyncStream.makeStream(of: LSPWire.Outgoing.self)
            let (output, inlet) = AsyncStream.makeStream(of: Data.self)
            let transport = Task {
                await LSPTransport.run(executable: "/bin/sh",
                                       arguments: ["-c", "trap '' TERM; echo $$ > \(pidFile); exec \(loneServer)"],
                                       messages: stream, output: inlet)
            }
            await eventually { FileManager.default.fileExists(atPath: pidFile) }
            guard let pid = pid(in: pidFile) else { transport.cancel(); return }

            let before = ContinuousClock.now
            transport.cancel()
            await transport.value
            for await _ in output {}
            #expect(kill(pid, 0) == -1, "the server survived SIGTERM and the grace")
            #expect(ContinuousClock.now - before < endedWhileTheServerLived)
            _ = outlet
        }
    }
}

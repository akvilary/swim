import Foundation
import Subprocess
import SwimCore

/// Runs a language server as two streams: the client's messages become
/// frames on the server's standard input, the server's standard output
/// comes back as bytes. The one place a server process exists —
/// `LSPClient` keeps the protocol, this keeps the process.
enum LSPTransport {

    /// Runs the server until it is over. `output` ends when the server is
    /// gone or could not be started — and when this task is cancelled,
    /// which is how `LSPClient.stop()` ends a server: the library tears
    /// the process down (see `PlatformOptions.swimSession`).
    ///
    /// A frame that cannot be written — the server closed its input while
    /// keeping its output open — ends the run at once: a half-open server
    /// must not sit ready forever, swallowing every frame. The run throws
    /// then, and the library terminates the process.
    @concurrent
    static func run(executable: String, arguments: [String],
                    messages: AsyncStream<LSPWire.Outgoing>,
                    output: AsyncStream<Data>.Continuation) async {
        do {
            _ = try await Subprocess.run(
                .at(executable),
                arguments: Arguments(arguments),
                // Every subprocess speaks the app locale, the server
                // included (its children, and non-compliant servers
                // that ignore the locale the handshake declares).
                environment: .swim(),
                platformOptions: .swimSession,
                input: .inputWriter,
                output: .sequence,
                error: .discarded
            ) { execution in
                // Which side of the relay a finished task was.
                enum Side { case written, read }
                try await withThrowingTaskGroup(of: Side.self, returning: Void.self) { group in
                    group.addTask {
                        // Built and written strictly in queue order, by
                        // this one writer — off the main actor.
                        do {
                            for await message in messages {
                                if let frame = await LSPWire.frame(for: message) {
                                    _ = try await execution.standardInputWriter.write(frame)
                                }
                            }
                            // No more messages (the client stopped): the
                            // server sees the end of its input and may
                            // leave by itself — the polite first step of
                            // a stop.
                            try await execution.standardInputWriter.finish()
                        } catch is CancellationError {
                            // The server's output ended: nothing is
                            // written any more.
                        }
                        return .written
                    }
                    group.addTask {
                        do {
                            for try await chunk in execution.standardOutput {
                                output.yield(chunk.withUnsafeBytes { Data($0) })
                            }
                        } catch is CancellationError {
                            // A write failed: the run is over.
                        }
                        return .read
                    }
                    // The reader's end (the server's output is over) ends
                    // the writer. The writer's plain end does NOT end the
                    // reader — the server goes on speaking. A write that
                    // FAILS is neither: its error leaves this loop, ends
                    // the body, and the library terminates the process.
                    while let ended = try await group.next() {
                        if ended == .read { group.cancelAll() }
                    }
                }
            }
        } catch {
            // The server could not be launched, or its input is gone
            // while its output is still open: over either way. The
            // stream ends, and the client marks itself dead.
        }
        output.finish()
    }
}

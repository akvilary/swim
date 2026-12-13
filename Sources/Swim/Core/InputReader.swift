import Foundation

/// The terminal's input on its own thread: the main actor must never sit in
/// a blocking read. The thread waits for input, parses one key and hands it
/// over — nothing else. It owns nothing but the descriptor and the stream:
/// the one blocking read of the editor that is not a child process (it is
/// the user's terminal), so it gets the one thread the editor starts itself.
///
/// While the parser is parked inside a sequence (an Escape that is still
/// becoming a key, a paste that has not ended) this thread yields nothing:
/// signals are NOT its business — they arrive on pipes of their own
/// (Terminal.signalEvents), so a SIGTERM is seen even now.
///
/// It is not stopped explicitly and holds nothing back: it ends by itself
/// at end of input, and otherwise lives exactly as long as the process
/// (it touches only the input descriptor, which `Terminal.restore()` does
/// not close).
enum InputReader {

    /// Starts the reader thread over `input` and returns its keys, in
    /// order, unbounded: the consumer may be slow, nothing is dropped. The
    /// stream ends at end of input.
    static func start(input: Int32 = TerminalInput.standardInput) -> AsyncStream<Key> {
        let (stream, continuation) = AsyncStream.makeStream(of: Key.self)
        let thread = Thread {
            while true {
                switch TerminalInput.availability(input, timeoutMs: -1) {
                case .readable:
                    guard let key = Key.parse(from: input) else {
                        continuation.finish()      // end of input
                        return
                    }
                    continuation.yield(key)
                case .silent:
                    continue                       // a signal interrupted the wait
                case .closed:
                    continuation.finish()
                    return
                }
            }
        }
        thread.name = "terminal-input"
        thread.qualityOfService = .userInitiated
        thread.start()
        return stream
    }
}

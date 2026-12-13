import Testing
import Foundation
@testable import Swim

/// `InputReader` — the input thread and its stream, over a pipe: keys come
/// out in order and none is lost, a silent or parked input yields nothing,
/// and the stream ends at end of input.
///
/// Every wait here is for a CONDITION with a deadline, not a fixed sleep:
/// the whole suite runs in parallel and the main actor is shared.
@MainActor struct InputReaderTests {

    /// What the stream delivered — one main-actor object, so the collector
    /// task and the test share it without a race.
    private final class Log {
        var keys: [Key] = []
        var finished = false
    }

    /// What the stream had delivered when the wait ended.
    private struct Outcome {
        var keys: [Key]
        var finished: Bool
    }

    /// Runs the reader over a fresh pipe. `drive` writes into it (and may
    /// close the write end) as the reader starts; the test then waits until
    /// `done` holds, or `timeout` passes — whichever is first.
    // The wait for an end of input that takes no time at all gets the
    // suite's whole deadline anyway: on a loaded machine the main actor
    // itself may be seconds late, and that is no statement about the reader.
    private func read(timeout: Duration = conditionDeadline, _ drive: (TestPipe) -> Void,
                      until done: @escaping @MainActor (Log) -> Bool) async -> Outcome {
        let pipe = TestPipe()
        let stream = InputReader.start(input: pipe.read)
        let log = Log()
        let collector = Task { @MainActor in
            for await key in stream {
                log.keys.append(key)
            }
            log.finished = true
        }
        drive(pipe)
        await eventually(timeout: timeout) { done(log) }
        let outcome = Outcome(keys: log.keys, finished: log.finished)
        // End of input ends the stream, and the reader thread with it — the
        // contract, and the only stop the reader has. Only once that has
        // happened may the pipe go: until then its read end is a live
        // thread's, and a closed number is somebody else's at once (the
        // tests run in parallel).
        pipe.closeWrite()
        let ended = await eventually { log.finished }
        if !ended { Issue.record("the stream did not end at end of input") }
        collector.cancel()
        _ = await collector.value
        return outcome
    }

    @Test func keysArriveInOrderAndNoneIsLost() async {
        let seen = await read({ pipe in
            pipe.send("a")
            pipe.send("\r")
            pipe.send("\u{1b}[A")
            pipe.closeWrite()
        }, until: { $0.finished })
        #expect(seen.keys == [.char("a"), .enter, .up])
        #expect(seen.finished, "the closed write end ends the stream after the keys")
    }

    @Test func aBurstWrittenAtOnceIsNotLost() async {
        let seen = await read({ pipe in
            pipe.send("xyz")
            pipe.closeWrite()
        }, until: { $0.finished })
        #expect(seen.keys == [.char("x"), .char("y"), .char("z")])
        #expect(seen.finished)
    }

    /// An open, silent input is neither a key nor end of input.
    @Test func aSilentInputYieldsNothingAndStaysOpen() async {
        let seen = await read(timeout: .milliseconds(80), { _ in }, until: { _ in false })
        #expect(seen.keys.isEmpty)
        #expect(seen.finished == false)
    }

    /// `poll` reports a closed write end on an empty pipe as a hang-up
    /// without readability — the reader must still see the end.
    @Test func endOfInputEndsTheStream() async {
        let seen = await read({ pipe in pipe.closeWrite() }, until: { $0.finished })
        #expect(seen.keys.isEmpty)
        #expect(seen.finished, "nothing to read and no writer: the stream ends")
    }

    /// A sequence that never completes: the parser is parked waiting for its
    /// next byte. The reader then hands over NOTHING — no key, no end — so
    /// nothing can act on a half-arrived key (a signal is still seen: it
    /// arrives on a pipe of its own).
    @Test func aParkedParserYieldsNothing() async {
        let seen = await read(timeout: .milliseconds(80), { pipe in pipe.send("\u{1b}[") }, until: { _ in false })
        #expect(seen.keys.isEmpty)
        #expect(seen.finished == false)
    }

    /// A byte with no key is not the end of the input: the reader goes on
    /// and the stream stays open. Were it to end there, the editor would
    /// leave on a stray byte (Ctrl+Space, Ctrl+], an undecodable pair).
    @Test func aByteWithNoKeyIsNotTheEndOfTheInput() async {
        let pipe = TestPipe()
        let stream = InputReader.start(input: pipe.read)
        let log = Log()
        let collector = Task { @MainActor in
            for await key in stream {
                log.keys.append(key)
            }
            log.finished = true
        }
        pipe.send([0x00, 0xFF, 0x1D, 0xC3, 0x28])
        await eventually(timeout: .milliseconds(150)) { log.keys.count > 0 || log.finished }
        #expect(log.finished == false, "a byte with no key ended the stream: the editor would leave")
        #expect(log.keys.allSatisfy { if case .unknown = $0 { return true } else { return false } })
        pipe.send("x")
        await eventually { log.keys.last == .char("x") }
        pipe.closeWrite()
        await eventually { log.finished }
        collector.cancel()
        _ = await collector.value
    }
}

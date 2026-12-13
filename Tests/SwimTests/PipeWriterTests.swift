import Testing
import Foundation
@testable import Swim

/// `PipeWriter.writeAll` — the editor's one remaining raw writer (the
/// credential FIFO of an interactive git session) — over a real pipe.
struct PipeWriterTests {

    init() {
        // The closed-pipe case needs EPIPE as a return value in this
        // process too (the editor ignores the signal in main.swift).
        GlibcOrDarwin.ignoreSIGPIPE()
    }

    /// A payload with a position-dependent pattern, so a reordered or
    /// duplicated chunk cannot pass for the right one.
    private func pattern(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
    }

    /// Against a reader that takes its time, everything arrives — on a
    /// thread, where a blocking write belongs.
    @Test func writeAllDeliversEverythingToASlowReader() async {
        let pipe = TestPipe()
        let sent = pattern(300_000)
        let readEnd = pipe.read               // a plain number: the pipe itself is not Sendable
        let reader = Task {
            var received = Data()
            var buffer = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = GlibcOrDarwin.read(readEnd, &buffer, buffer.count)
                if n <= 0 { break }
                received.append(contentsOf: buffer[0..<n])
                try? await Task.sleep(for: .milliseconds(2))
            }
            return received
        }
        let writeEnd = pipe.write
        let delivered = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            Thread { continuation.resume(returning: PipeWriter.writeAll(sent, to: writeEnd)) }.start()
        }
        pipe.closeWrite()
        #expect(delivered)
        #expect(await reader.value == sent)
    }

    @Test func writeAllOnAClosedPipeIsFalse() {
        let pipe = TestPipe()
        pipe.closeRead()
        #expect(PipeWriter.writeAll(Data("x".utf8), to: pipe.write) == false)
    }
}

/// `Syscall.uninterrupted`: the one EINTR rule of the editor.
struct SyscallTests {

    /// The error is the call's own, captured where the call returned: a
    /// descriptor not open for reading reports EBADF, not whatever errno
    /// held before. (The write end, still owned by its pipe — never a
    /// closed number, which another test's pipe may have taken already.)
    @Test func aFailedCallReportsItsOwnError() {
        let pipe = TestPipe()
        var byte: UInt8 = 0
        let failed = Syscall.uninterrupted { read(pipe.write, &byte, 1) }
        #expect(failed.value == -1)
        #expect(failed.error == EBADF)
        #expect(Syscall.uninterrupted { 42 } == Syscall.Return(value: 42, error: 0), "a success carries no error")
    }
}

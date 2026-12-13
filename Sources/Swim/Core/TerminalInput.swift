#if canImport(Glibc)
@preconcurrency import Glibc
#elseif canImport(Darwin)
@preconcurrency import Darwin
#endif
import Foundation

/// The terminal's INPUT primitives: functions of a file descriptor and
/// nothing else — no state of their own, so any thread may call them (the
/// input reader thread owns them). `Terminal` keeps the output side and
/// everything that needs shared state; nothing there reads input.
enum TerminalInput {

    /// The editor reads its keys from the standard input; tests feed the
    /// same functions a pipe.
    static let standardInput: Int32 = STDIN_FILENO

    /// How long the parser waits for a byte that would complete an Escape
    /// into a sequence before deciding the Escape stands alone.
    static let escapeDecisionMs: Int32 = 5

    /// What a wait on the input found.
    enum Availability: Sendable, Equatable {
        /// A byte can be read now.
        case readable
        /// Nothing within the window — the input is still open and silent.
        case silent
        /// The writer is gone and nothing is left to read: end of input.
        /// (`poll` reports a hang-up WITHOUT `POLLIN` on an empty pipe whose
        /// write end closed — a readability check alone cannot see it.)
        case closed
    }

    /// The editor's one input wait: looks at the input for up to `timeoutMs`.
    static func availability(_ fd: Int32 = standardInput, timeoutMs: Int32) -> Availability {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&pfd, 1, timeoutMs)
        if ready < 0 {
            // A signal with a handler interrupted the wait; nothing was read.
            return errno == EINTR ? .silent : .closed
        }
        if ready == 0 { return .silent }
        if pfd.revents & Int16(POLLIN) != 0 { return .readable }
        return .closed
    }

    /// One byte, blocking until it arrives. A signal landing on the read
    /// is retried (Syscall): a resize or a termination signal during a
    /// keystroke or a long bracketed-paste read must not truncate the
    /// input — the termination pipe is checked by the main actor between
    /// events. Nil — end of input, or an error that is not a signal.
    static func readByte(_ fd: Int32 = standardInput) -> UInt8? {
        var byte: UInt8 = 0
        let result = Syscall.uninterrupted { read(fd, &byte, 1) }
        return result.value == 1 ? byte : nil
    }
}

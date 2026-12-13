#if canImport(Glibc)
@preconcurrency import Glibc
#else
@preconcurrency import Darwin
#endif

/// One descriptor syscall, run until a signal stops interrupting it.
///
/// Every signal with a handler in swim (SIGWINCH, the termination trio) is
/// installed without SA_RESTART, so a read or a write it lands on returns -1
/// with EINTR — routine, not an error, and never information: the handlers
/// only write a byte to a self-pipe, which its reader looks at in its own
/// turn. Retrying is therefore always the right reaction, and this is the
/// one place that rule lives. The exception proves it: where a signal IS
/// the message (TerminalInput.availability), the poll is handled by hand.
enum Syscall {

    /// A finished call: what it returned and, when that is an error, which
    /// one. `error` is 0 after success — a call that did not fail leaves
    /// errno holding whatever was there before (probed: 65536 bytes written
    /// by a partial write, errno still an old EACCES).
    struct Return: Equatable {
        let value: Int
        let error: Int32
    }

    /// The error is captured HERE, right after the call returned with a
    /// negative result — never read by the caller afterwards, where any
    /// inserted call could have replaced it.
    static func uninterrupted(_ call: () -> Int) -> Return {
        while true {
            let value = call()
            if value >= 0 { return Return(value: value, error: 0) }
            let error = errno
            if error != EINTR { return Return(value: value, error: error) }
        }
    }

    /// Whole-buffer write(2) — THE one loop behind every descriptor the
    /// editor writes itself: the terminal's output, the credential FIFO,
    /// the staged file of a save. Everything of `buffer` goes out, or the
    /// loop stops at the first write that made no progress. Nil when all
    /// of it went out; otherwise the return of the write that stopped the
    /// loop — an error, or the 0 a closed reader can give. Each write
    /// retries its own EINTR (`uninterrupted`).
    static func writeAll(_ buffer: UnsafeRawBufferPointer, to fd: Int32) -> Return? {
        var offset = 0
        while offset < buffer.count {
            guard let base = buffer.baseAddress else { return nil }
            let written = uninterrupted { write(fd, base + offset, buffer.count - offset) }
            guard written.value > 0 else { return written }
            offset += written.value
        }
        return nil
    }
}

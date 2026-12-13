import Foundation
#if canImport(Glibc)
@preconcurrency import Glibc
#else
@preconcurrency import Darwin
#endif

/// Whole-buffer write(2) to a descriptor of the editor's own — the
/// credential FIFO of an `InteractiveShell`, where the typed answer goes.
/// Not for a child's pipes: those are the process library's now, and its
/// writer never fails the way FileHandle.write does (corelibs wraps the
/// syscall in `try!`, so any error return — EPIPE first among them —
/// fatal-errors the whole editor). The loop retries EINTR and stops
/// quietly on any other error: a line into the FIFO is short and the
/// session holds a reader of its own, so neither a partial write nor
/// EPIPE is expected — liveness truth belongs to the session, not to the
/// writer. SIGPIPE is ignored process-wide in main.swift, so an error
/// arrives as a return value, not a signal.
enum PipeWriter {

    /// True when the whole buffer was delivered; false when a hard error
    /// stopped the loop — a partial write before the error is simply what
    /// made it out. The loop is `Syscall.writeAll`, the one every
    /// descriptor of the editor's is written through.
    @discardableResult
    static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            Syscall.writeAll(raw, to: fd) == nil
        }
    }
}

import Foundation
import SwimCore
#if canImport(Glibc)
@preconcurrency import Glibc
#else
@preconcurrency import Darwin
#endif

/// THE one atomic file writer — the raw-syscall shape Foundation's
/// `String.write(toFile:atomically:)` cannot offer: Foundation's
/// replace is temp+rename with a umask-mode inode (probed: a 0640
/// file lands 0664 under umask 002), which silently rewrites
/// permissions and REPLACES symlinks on every save, elevated or not
/// (the file being edited keeps its permissions; `/etc`'s symlink
/// farms survive). It also silently clobbers a FIFO or device node
/// with a regular file — the one deliberate tightening this writer
/// refuses. The rename-over-a-directory-failure contract matches
/// Foundation's (probed: both need a writable destination directory).
///
/// Resolution follows the OWNER policy — a symlinked path writes its
/// TARGET (the link survives; a DANGLING link's target is created,
/// vim semantics) where the file is the user's, and never follows
/// the final component where the NAME is swim's own.
///
/// Security shape: the staged temp is dot-prefixed (the explorer
/// filters hidden entries — a save never flashes a row into the
/// tree) and created in the destination's directory (same
/// filesystem, rename-atomic) already carrying the mode it will land
/// with — the umask applied, never wider — so the staged content is
/// never more exposed than the file it replaces, not even while it is
/// being written. Then chown (FIRST — it clears setuid/setgid) and
/// chmod on the open descriptor, then the raw `rename()`.
enum FileWriter {

    /// Who owns the written file — and, inseparably, what the path's
    /// final component MEANS and what mode the result carries: one
    /// trust decision, one enum, so BOTH off-contract combinations
    /// are inexpressible ("our name, but follow the link" and "our
    /// name, but no enforced mode").
    enum Owner: Equatable {
        /// The file the path RESOLVES to belongs to its owner: the
        /// path is resolved — symlinks are written through, a
        /// dangling link's target is created (vim semantics) — and
        /// the written file keeps the original's uid/gid/mode; a NEW
        /// file takes open(2)'s own umask default (Foundation's exact
        /// new-file semantics). Root: exact. Non-root: best-effort (a
        /// chown the process cannot make — a foreign gid — is
        /// skipped, not fatal; the temp already carries the writing
        /// uid, and an inode replacement never preserved the old
        /// owner anyway).
        case preserve
        /// The NAME is swim's own (fixed or freshly generated), and
        /// the written file carries the mode the case brings: the
        /// final component is never followed — the rename replaces
        /// whatever entry sits at the name. A regular file planted
        /// at a fixed world-writable path would otherwise hand
        /// OWNERSHIP — and with it root code execution through
        /// GIT_ASKPASS — to any local user; a SYMLINK planted there
        /// would otherwise redirect the write at an arbitrary root
        /// file (Foundation's old write was accidentally immune to
        /// the link: it replaced the entry). Both vectors are closed
        /// by taking the name. The file belongs to the writing
        /// process with the enforced mode.
        case current(mode: UInt32)
    }

    enum WriteError: Error, LocalizedError {
        /// The resolved destination is not a regular file (FIFO,
        /// device node, directory) — a rename would REPLACE it; the
        /// one silent destruction this writer refuses.
        case notARegularFile(String)
        /// Staging or the rename failed — the message carries the
        /// errno-based reason for the status bar.
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .notARegularFile(let path):
                return "not a regular file: \(path)"
            case .failed(let message):
                return message
            }
        }
    }

    /// Writes `text` to `path` per the owner policy — the mode lives
    /// IN the policy (`.current` carries its enforced value;
    /// `.preserve` restores the original's or lets a new file take
    /// open(2)'s umask default — no umask(0) dance).
    static func write(_ text: String, to path: String, owner: Owner = .preserve) throws {
        let data = Data(text.utf8)
        let fm = FileManager.default

        let real: String
        let attrs: [FileAttributeKey: Any]?
        switch owner {
        case .preserve:
            real = PathResolver.real(path)
            // ONE stat drives both decisions: the non-regular refusal
            // and the preserve metadata — the same snapshot, no
            // window between two reads. A missing original (nil
            // attrs) is the new-file path: no refusal, nothing to
            // preserve.
            attrs = try? fm.attributesOfItem(atPath: real)
            if let type = attrs?[.type] as? FileAttributeType, type != .typeRegular {
                throw WriteError.notARegularFile(real)
            }
        case .current:
            // Never resolve the final component: the rename replaces
            // the entry itself, so a planted symlink redirects
            // nothing. A planted directory still fails the rename
            // with EISDIR — the honest refusal for a name we own. No
            // attrs: nothing to preserve, the case carries the mode.
            real = path
            attrs = nil
        }

        // The metadata to restore (preserve branch).
        var preserveUid: uid_t?
        var preserveGid: gid_t?
        if owner == .preserve {
            if let uid = attrs?[.ownerAccountID] as? NSNumber { preserveUid = uid_t(uid.intValue) }
            if let gid = attrs?[.groupOwnerAccountID] as? NSNumber { preserveGid = gid_t(gid.intValue) }
        }
        // The mode to land: the case's enforced value, or the
        // original's (nil for a new file — open(2)'s umask default).
        var targetMode: UInt32?
        if case .current(let mode) = owner {
            targetMode = mode
        } else if let m = attrs?[.posixPermissions] as? NSNumber {
            targetMode = UInt32(m.int16Value)
        }

        // Stage the temp in the destination's directory (same
        // filesystem, rename-atomic). It is created with the mode it
        // will land with — the original's, or the case's enforced one;
        // a new file takes open(2)'s own umask default — so the umask
        // applies once, at creation, and nothing widens the file before
        // its content is complete. A bare single-component path (no
        // caller passes one — they are absolutized upstream — but the
        // writer must not quietly fall into "/") stages in the CWD.
        let dir = (real as NSString).deletingLastPathComponent
        let stageDir = dir.isEmpty ? "." : dir
        let temp = stageDir + "/.swim-\(getpid())-\(UUID().uuidString).tmp"
        let fd = try Self.createStage(atPath: temp, creation: targetMode.map { mode_t($0) } ?? 0o666)

        do {
            try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                if let stopped = Syscall.writeAll(raw, to: fd) {
                    throw WriteError.failed("write \(temp): errno \(stopped.error)")
                }
            }
            // chown FIRST (it clears setuid/setgid on Linux; the chmod
            // after restores them). Best-effort by design: a uid/gid
            // the process cannot set — a foreign gid for a non-root
            // saver — must not fail the save. gid_t.max is POSIX's
            // "leave the group unchanged" — a stat that yielded the
            // uid but not the gid must not invent one.
            if owner == .preserve, let uid = preserveUid {
                _ = fchown(fd, uid, preserveGid ?? gid_t.max)
            }
            // chmod on the process's OWN staged file: a failure is a real
            // filesystem problem, not metadata best-effort — fail the
            // save loudly rather than land the file at the wrong mode.
            if let mode = targetMode {
                guard fchmod(fd, mode_t(mode)) == 0 else {
                    // errno first — string building may touch it.
                    let e = errno
                    throw WriteError.failed("chmod \(String(format: "%o", mode)) on \(temp): errno \(e)")
                }
            }
        } catch {
            // Exactly one close on every path: the descriptor number is
            // reused at once, and a second close would hit its next owner.
            _ = close(fd)
            // Cleanup must not mask the original failure.
            try? fm.removeItem(atPath: temp)
            throw error
        }
        _ = close(fd)
        guard rename(temp, real) == 0 else {
            // Same discipline as the chmod branch.
            let e = errno
            try? fm.removeItem(atPath: temp)
            throw WriteError.failed("rename \(temp) -> \(real): errno \(e)")
        }
    }

    /// Creates the staged file with the narrowest mode it will ever
    /// carry: `creation` is what it lands with, the umask applied the
    /// way open(2) applies it. `O_EXCL` — a planted entry at the staged
    /// name is an error, never something the write goes through.
    static func createStage(atPath path: String, creation: mode_t) throws -> Int32 {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, creation)
        guard fd >= 0 else {
            let e = errno
            throw WriteError.failed("cannot create \(path): errno \(e)")
        }
        return fd
    }
}

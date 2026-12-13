import Testing
import Foundation
@testable import Swim
#if canImport(Glibc)
@preconcurrency import Glibc
#else
@preconcurrency import Darwin
#endif

/// FileWriter — the ONE atomic write. The pins are the behaviors
/// Foundation's `String.write(toFile:atomically:)` provably lacks
/// (mode reset to umask — a 0640 file landed 0664; the inode replaced
/// — symlinks broken, dangling links replaced by files): mode
/// preservation on rewrite, new-file umask semantics, write-through
/// to the symlink's target, vim's create-the-target for a dangling
/// link, the enforced-mode contract the askpass helper depends on,
/// and the non-regular refusal. Ownership is pinned to the writing
/// uid where `.current` is asked — the askpass security contract
/// (review F1).
struct SaveMetadataTests {

    private func mode(of path: String) -> Int? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let m = attrs[.posixPermissions] as? NSNumber else { return nil }
        return Int(m.int16Value)
    }

    private func owner(of path: String) -> Int? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let uid = attrs[.ownerAccountID] as? NSNumber else { return nil }
        return uid.intValue
    }

    private func content(of path: String) -> String {
        (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    }

    private func isSymbolicLink(_ path: String) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let type = attrs[.type] as? FileAttributeType else { return false }
        return type == .typeSymbolicLink
    }

    private func makeFile(_ path: String, _ text: String, mode fileMode: Int) {
        _ = FileManager.default.createFile(atPath: path, contents: Data(text.utf8))
        try? FileManager.default.setAttributes([.posixPermissions: fileMode], ofItemAtPath: path)
    }

    // MARK: - Preservation on rewrite

    @Test func preservesTheOriginalMode() throws {
        try withTempDirectory("writer") { dir in
            let f = dir + "/conf"
            makeFile(f, "old", mode: 0o640)
            #expect(mode(of: f) == 0o640, "fixture: the 0640 must be set before the save")
            try FileWriter.write("new content", to: f)
            #expect(content(of: f) == "new content")
            #expect(mode(of: f) == 0o640, "the save must not reset the mode to umask")
        }
    }

    @Test func preservesASecondModeShape() throws {
        // The private-key shape — 0600 must survive a save too.
        try withTempDirectory("writer") { dir in
            let f = dir + "/secret"
            makeFile(f, "old", mode: 0o600)
            try FileWriter.write("rotated", to: f)
            #expect(mode(of: f) == 0o600)
        }
    }

    @Test func preservesSetuidBits() throws {
        // chown clears setuid/setgid on Linux — the chmod AFTER it
        // restores them; the ORDER is the contract (a future refactor
        // that swaps the two strips 4755-style bits silently).
        try withTempDirectory("writer") { dir in
            let f = dir + "/setuid-tool"
            makeFile(f, "x", mode: 0o4755)
            try FileWriter.write("y", to: f)
            #expect(mode(of: f) == 0o4755)
        }
    }

    @Test func leavesNoTempBehind() throws {
        try withTempDirectory("writer") { dir in
            let f = dir + "/conf"
            makeFile(f, "old", mode: 0o644)
            try FileWriter.write("new", to: f)
            let entries = try FileManager.default.contentsOfDirectory(atPath: dir)
            #expect(entries == ["conf"], "the rename must consume the staged temp")
        }
    }

    /// The staged file is narrow from its FIRST byte — created with the
    /// mode it will land with — so the content is never more exposed
    /// while it is being written than the file it replaces. Pinned on the
    /// creation itself: a writer that staged under a wider mode and
    /// narrowed only before the rename would fail here. (0600 survives
    /// every ordinary umask, so the test needs none set.)
    @Test func theStagedFileIsCreatedAlreadyNarrow() throws {
        try withTempDirectory("writer") { dir in
            let temp = dir + "/.swim-staged.tmp"
            let fd = try FileWriter.createStage(atPath: temp, creation: 0o600)
            defer { _ = close(fd) }
            #expect(mode(of: temp) == 0o600)
            // A planted entry at the staged name is an error, never written through.
            #expect(throws: FileWriter.WriteError.self) {
                _ = try FileWriter.createStage(atPath: temp, creation: 0o600)
            }
        }
    }

    // MARK: - New files

    @Test func newFileKeepsTheUmaskMode() throws {
        try withTempDirectory("writer") { dir in
            // The reference: a file created the plain Foundation way —
            // whatever the process umask yields, the writer must yield
            // the same.
            let reference = dir + "/reference"
            _ = FileManager.default.createFile(atPath: reference, contents: Data("x".utf8))
            let fresh = dir + "/fresh"
            try FileWriter.write("created", to: fresh)
            #expect(content(of: fresh) == "created")
            #expect(mode(of: fresh) == mode(of: reference))
        }
    }

    // MARK: - Symlinks

    @Test func writesTheTargetsContentAndKeepsTheLink() throws {
        try withTempDirectory("writer") { dir in
            let target = dir + "/target.conf"
            makeFile(target, "original", mode: 0o644)
            try FileManager.default.createSymbolicLink(atPath: dir + "/alias", withDestinationPath: target)
            try FileWriter.write("rewritten through the link", to: dir + "/alias")
            #expect(isSymbolicLink(dir + "/alias"), "the link must stay a link")
            #expect(content(of: target) == "rewritten through the link")
            #expect(mode(of: target) == 0o644, "the target keeps its mode through the link")
        }
    }

    @Test func danglingLinkCreatesTheTarget() throws {
        // vim semantics: the write lands at the link's destination;
        // the link itself survives.
        try withTempDirectory("writer") { dir in
            try FileManager.default.createSymbolicLink(atPath: dir + "/dang", withDestinationPath: dir + "/yet-absent.conf")
            try FileWriter.write("materialized", to: dir + "/dang")
            #expect(isSymbolicLink(dir + "/dang"))
            #expect(content(of: dir + "/yet-absent.conf") == "materialized")
        }
    }

    // MARK: - The enforced-mode / current-owner contract

    @Test func enforcedModeWinsOverTheExisting() throws {
        try withTempDirectory("writer") { dir in
            let f = dir + "/helper.sh"
            makeFile(f, "stale", mode: 0o644)
            try FileWriter.write("#!/bin/sh\n", to: f, owner: .current(mode: 0o700))
            #expect(mode(of: f) == 0o700, "the askpass contract: executable, enforced")
        }
    }

    @Test func currentOwnerKeepsTheWritingUid() throws {
        // The F1 pin: a pre-planted file at a fixed /tmp path must
        // not hand ownership (and with it, root code execution
        // through GIT_ASKPASS) to whoever created it. As a normal
        // test user the original uid is ours, so the observable is
        // the writer's uid — as root it is 0 either way.
        try withTempDirectory("writer") { dir in
            let f = dir + "/fixed-name.sh"
            makeFile(f, "planted", mode: 0o644)
            try FileWriter.write("ours now", to: f, owner: .current(mode: 0o700))
            #expect(owner(of: f) == Int(getuid()))
            #expect(mode(of: f) == 0o700)
        }
    }

    // MARK: - The planted-entry contract (.current)

    /// THE regression pin for the fixed-/tmp-name security contract:
    /// a symlink planted at a fixed helper path must redirect
    /// NOTHING — the write replaces the link entry itself, the
    /// victim behind it untouched (the pre-fix writer resolved the
    /// final component and atomically overwrote the link's target
    /// with the helper script — arbitrary file destruction as root).
    @Test func currentNeverFollowsAPlantedSymlink() throws {
        try withTempDirectory("writer") { dir in
            let victim = dir + "/victim.conf"
            makeFile(victim, "precious", mode: 0o644)
            let fixed = dir + "/helper.sh"
            try FileManager.default.createSymbolicLink(atPath: fixed, withDestinationPath: victim)
            try FileWriter.write("#!/bin/sh\n", to: fixed, owner: .current(mode: 0o700))
            #expect(content(of: victim) == "precious", "the link's target must be untouched")
            #expect(!isSymbolicLink(fixed), "the link entry is replaced by our file")
            #expect(content(of: fixed) == "#!/bin/sh\n")
            #expect(mode(of: fixed) == 0o700)
        }
    }

    @Test func refusesAFifoTarget() throws {
        try withTempDirectory("writer") { dir in
            let fifo = dir + "/pipe"
            guard mkfifo(fifo, 0o600) == 0 else {
                Issue.record("mkfifo failed — cannot pin the FIFO refusal")
                return
            }
            do {
                try FileWriter.write("text", to: fifo)
                Issue.record("a FIFO target must be refused")
            } catch let error as FileWriter.WriteError {
                guard case .notARegularFile = error else {
                    Issue.record("wrong error shape: \(error)")
                    return
                }
            }
        }
    }

    @Test func refusesASelfLoopingSymlink() throws {
        // The resolver terminates (ELOOP-bounded — it returns the
        // link path); the WRITER's half of that fail-safe is the
        // non-regular refusal, unpinned until now.
        try withTempDirectory("writer") { dir in
            try FileManager.default.createSymbolicLink(atPath: dir + "/loop",
                                                       withDestinationPath: dir + "/loop")
            do {
                try FileWriter.write("text", to: dir + "/loop")
                Issue.record("a self-looping link must be refused, not spun on")
            } catch let error as FileWriter.WriteError {
                guard case .notARegularFile = error else {
                    Issue.record("wrong error shape: \(error)")
                    return
                }
            }
        }
    }

    @Test func currentTakesTheNameOverAPlantedFifo() throws {
        // The contrast with .preserve's refusal: at swim's OWN fixed
        // name, a non-regular, non-directory entry is REPLACED —
        // take-the-name semantics, nothing redirected.
        try withTempDirectory("writer") { dir in
            let fixed = dir + "/helper.sh"
            guard mkfifo(fixed, 0o600) == 0 else {
                Issue.record("mkfifo failed — cannot pin the FIFO takeover")
                return
            }
            try FileWriter.write("#!/bin/sh\n", to: fixed, owner: .current(mode: 0o700))
            #expect(content(of: fixed) == "#!/bin/sh\n")
            #expect(mode(of: fixed) == 0o700)
        }
    }

    // MARK: - Refusals

    @Test func refusesANonRegularTarget() throws {
        try withTempDirectory("writer") { dir in
            do {
                try FileWriter.write("text", to: dir)
                Issue.record("a directory target must be refused")
            } catch let error as FileWriter.WriteError {
                guard case .notARegularFile = error else {
                    Issue.record("wrong error shape: \(error)")
                    return
                }
            }
            let entries = try FileManager.default.contentsOfDirectory(atPath: dir)
            #expect(entries.isEmpty, "a refused write must stage nothing")
        }
    }
}

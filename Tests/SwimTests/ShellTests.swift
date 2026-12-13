import Testing
import Foundation
#if canImport(Glibc)
@preconcurrency import Glibc
#else
@preconcurrency import Darwin
#endif
import SwimCore
@testable import Swim

/// `/proc` is Linux's: elsewhere a test that reads it is SKIPPED —
/// visibly, not passed for want of looking. (At file scope: an enabling
/// condition is evaluated outside the suite's isolation.)
private func needsProc() -> Bool {
    FileManager.default.fileExists(atPath: "/proc/self/status")
}

/// `Shell` over real processes, through swift-subprocess: what every git
/// call of the editor rests on. The facts the old Foundation transport
/// needed fences for are the library's by design — a child starts with
/// nothing blocked, inherits nothing of ours, and its exit is always
/// taken — and are pinned here on the real binary.
@MainActor
@Suite struct ShellTests {
    init() {
        // May write into a command's stdin (GlibcOrDarwin.ignoreSIGPIPE).
        GlibcOrDarwin.ignoreSIGPIPE()
    }


    private var hasSh: Bool { FileManager.default.isExecutableFile(atPath: "/bin/sh") }
    private var hasGit: Bool { FileManager.default.isExecutableFile(atPath: gitExecutable) }

    @Test func outputExitCodeAndStreamsApart() async {
        guard hasSh else { return }
        let r = await Shell.run(executable: "/bin/sh", args: ["-c", "echo out; echo err >&2; exit 3"])
        #expect(r.stdout == "out\n")
        #expect(r.stderr == "err\n")
        #expect(r.exitCode == 3)
        #expect(r.combined == "out\nerr\n")
    }

    @Test func stdinReachesTheCommand() async {
        guard FileManager.default.isExecutableFile(atPath: "/bin/cat") else { return }
        let r = await Shell.run(executable: "/bin/cat", stdin: "hello\nworld\n")
        #expect(r.stdout == "hello\nworld\n")
        #expect(r.exitCode == 0)
    }

    @Test func theWorkingDirectoryIsTheCommands() async throws {
        guard hasSh else { return }
        // The PHYSICAL path, both sides through the ONE resolver: on
        // macOS the temp dir sits behind a symlink (/var → /private/var),
        // which `pwd -P` names with the /private and Foundation's
        // resolver without it — the same resolver on both sides is what
        // makes them agree (the first macOS run of this suite failed on
        // exactly that).
        try await withTempDirectory("shell-pwd") { dir in
            let r = await Shell.run(executable: "/bin/sh", args: ["-c", "pwd -P"], workDir: dir)
            let printed = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(PathResolver.real(printed) == PathResolver.real(dir))
        }
    }

    @Test func theChildSpeaksTheAppLocale() async {
        guard hasSh else { return }
        // The environment is the editor's policy (AppLocale), not whatever
        // this test inherited: every override reaches the child.
        let expected = AppLocale.current.childEnvironment()
        let r = await Shell.run(executable: "/usr/bin/env")
        let child = Dictionary(uniqueKeysWithValues: r.stdout.split(separator: "\n").compactMap { line -> (String, String)? in
            guard let eq = line.firstIndex(of: "=") else { return nil }
            return (String(line[..<eq]), String(line[line.index(after: eq)...]))
        })
        for (name, value) in expected {
            #expect(child[name] == value, "\(name) did not reach the child")
        }
    }

    @Test func outputFarLargerThanThePipeArrivesWhole() async {
        guard hasSh else { return }
        let r = await Shell.run(executable: "/bin/sh",
                                 args: ["-c", "head -c 3000000 /dev/zero | tr '\\0' x"])
        #expect(r.stdout.count == 3_000_000)
        #expect(r.exitCode == 0)
    }

    @Test func invalidUTF8IsNotALostOutput() async {
        guard hasSh else { return }
        // One stray byte used to blank the whole output (a strict decode
        // returned nil); now the rest survives.
        let r = await Shell.run(executable: "/bin/sh", args: ["-c", "printf 'a\\377b\\376'"])
        #expect(r.stdout.contains("a") && r.stdout.contains("b"))
        #expect(r.exitCode == 0)
    }

    @Test func aMissingExecutableIsMinusOne() async {
        let r = await Shell.run(executable: "/nonexistent/swim-test-program")
        #expect(r.exitCode == -1)
        #expect(r.stdout.isEmpty && r.stderr.isEmpty)
    }

    @Test func aMissingWorkingDirectoryIsMinusOne() async {
        guard hasSh else { return }
        let r = await Shell.run(executable: "/bin/sh", args: ["-c", "true"], workDir: "/no/such/dir")
        #expect(r.exitCode == -1)
    }

    @Test func deathBySignalIsTheSignalsNumber() async {
        guard hasSh else { return }
        let r = await Shell.run(executable: "/bin/sh", args: ["-c", "kill -TERM $$"])
        #expect(r.exitCode == 15)
    }

    /// A runaway tool: output over the ceiling is not collected, it is
    /// reported — the ceiling's own sentence in the standard error's
    /// place, with -1. Exactly the ceiling is still fine. (The ceiling is
    /// narrowed here: the path is the app's, reached in a kilobyte.)
    @Test func outputOverTheCeilingIsReported() async {
        guard hasSh else { return }
        let within = await Shell.run(executable: "/bin/sh", args: ["-c", "head -c 1024 /dev/zero | tr '\\0' x"],
                                     limit: 1024)
        #expect(within.exitCode == 0)
        #expect(within.stdout.count == 1024, "the ceiling itself is not over it")
        let over = await Shell.run(executable: "/bin/sh", args: ["-c", "printf '%1025s' x | tr ' ' x"],
                                   limit: 1024)
        #expect(over.exitCode == -1)
        #expect(over.stdout.isEmpty)
        #expect(over.stderr == Shell.outputLimitExceeded(1024))
    }

    /// The signal mask a child starts with is decided by the library, not
    /// inherited from the launching thread — the main actor's jobs run on
    /// runtime threads that keep nearly every signal blocked (Linux).
    @Test(.enabled(if: needsProc(), "needs /proc"))
    func aChildStartsWithNothingBlocked() async {
        guard hasSh else { return }
        let r = await Shell.run(executable: "/bin/sh",
                                 args: ["-c", "grep SigBlk /proc/self/status | tr -d ' \\t'"])
        #expect(r.stdout == "SigBlk:0000000000000000\n")
    }

    /// The child gets exactly its own standard streams — none of the
    /// editor's descriptors (a leaked one would keep an end of somebody
    /// else's pipe open).
    @Test(.enabled(if: needsProc(), "needs /proc"))
    func aChildInheritsNothingOfOurs() async {
        guard hasSh else { return }
        // The listing's own descriptor is the only one beyond the three.
        let r = await Shell.run(executable: "/bin/sh",
                                 args: ["-c", "ls -1 /proc/self/fd | sort -n | tr '\\n' ' '"])
        #expect(r.stdout == "0 1 2 3 ", "\(r.stdout)")
    }

    /// A child runs in a process group of its own: the terminal's signals
    /// and its input belong to the editor.
    @Test func aChildRunsInItsOwnProcessGroup() async {
        guard hasSh else { return }
        let r = await Shell.run(executable: "/bin/sh", args: ["-c", "ps -o pgid= -p $$ | tr -d ' '"])
        let childGroup = Int32(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
        #expect(childGroup > 0)
        #expect(childGroup != getpgrp())
    }

    @Test func gitOutsideARepositoryFailsHonestly() async throws {
        guard hasGit else { return }
        try await withTempDirectory("shell") { dir in
            let r = await Shell.run(executable: gitExecutable, args: ["rev-parse", "--abbrev-ref", "HEAD"], workDir: dir)
            #expect(r.exitCode == 128)
            #expect(r.stderr.contains("not a git repository"))
            #expect(r.stdout.isEmpty)
        }
    }

    /// The main actor is not held for the life of the child: a command
    /// that waits for something only a main-actor job can provide gets it
    /// — were the actor held, the job could never run and the command
    /// would run into its own timeout.
    @Test func theCallerStaysFreeWhileTheCommandRuns() async throws {
        guard hasSh else { return }
        try await withTempDirectory("shell-flag") { dir in
            let flag = dir + "/flag"
            let signer = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(100))
                _ = FileManager.default.createFile(atPath: flag, contents: nil)
            }
            // Up to forty seconds of waiting: the job's sleep may be served late
            // on a loaded machine. Were the actor held, the job could never run
            // and the command would run into that wait before saying so.
            let r = await Shell.run(executable: "/bin/sh", args: ["-c",
                "i=0; while [ ! -f \'\(flag)\' ] && [ $i -lt 4000 ]; do sleep 0.01; i=$((i+1)); done; "
                + "[ -f \'\(flag)\' ] && echo done || echo timeout"])
            _ = await signer.value
            #expect(r.stdout == "done\n", "the main actor was held for the command's life")
        }
    }
}

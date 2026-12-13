import Testing
import Foundation
#if canImport(Glibc)
@preconcurrency import Glibc
#else
@preconcurrency import Darwin
#endif
@testable import Swim

/// `InteractiveShell` over real processes: a `/bin/sh` script stands in for
/// git — it asks the way the askpass helper does (a prompt line on its
/// standard error, the answer from the FIFO), and prints what it got.
@MainActor
@Suite struct InteractiveShellTests {
    init() {
        // May write into the credential FIFO (GlibcOrDarwin.ignoreSIGPIPE).
        GlibcOrDarwin.ignoreSIGPIPE()
    }


    private var hasSh: Bool { FileManager.default.isExecutableFile(atPath: "/bin/sh") }

    /// What the session told its owner.
    private final class Heard {
        var prompts: [CredentialKind] = []
        var texts: [String] = []
        var results: [Shell.Result] = []
    }

    /// Starts `script` as the command and returns once its first output is
    /// in — a prompt, or the end. `outputLimit` narrows the session's
    /// ceiling for a test.
    private func start(_ script: String, outputLimit: Int = Shell.maximumOutputBytes) -> (InteractiveShell, Heard) {
        let heard = Heard()
        let session = InteractiveShell(outputLimit: outputLimit)
        session.onPrompt = { prompt in
            heard.prompts.append(prompt.kind)
            heard.texts.append(prompt.text)
        }
        session.onEnd = { heard.results.append($0) }
        session.start(executable: "/bin/sh", args: ["-c", script], workDir: nil)
        return (session, heard)
    }

    /// The askpass helper's shape, to the letter: the prompt on stderr as
    /// one line (`printf '%s\\n' "$1"`), then the answer read from the FIFO.
    private static func asks(_ prompt: String) -> String {
        "printf '%s\\n' \"\(prompt) \" >&2; IFS= read -r ans < \"$SWIM_CRED_FIFO\" || exit 9; printf 'got:%s\\n' \"$ans\""
    }

    @Test func aPromptIsReportedWhileTheCommandRunsAndTheAnswerReachesIt() async {
        guard hasSh else { return }
        let (session, heard) = start(Self.asks("Username for 'https://example.invalid':"))
        await eventually { !heard.prompts.isEmpty }
        // Mid-command: nothing has ended, the prompt is the live one.
        #expect(heard.prompts == [.login])
        #expect(heard.results.isEmpty)
        #expect(session.isAwaitingInput)
        #expect(heard.texts.first == "Username for 'https://example.invalid':")

        session.answer("alice")
        await eventually { !heard.results.isEmpty }
        #expect(heard.results.first?.stdout == "got:alice\n")
        #expect(heard.results.first?.exitCode == 0)
        #expect(!session.isAwaitingInput)
        #expect(!session.cancelled)
    }

    @Test func loginThenPasswordEachAskedInTurn() async {
        guard hasSh else { return }
        let (session, heard) = start(Self.asks("Username for 'https://example.invalid':") + "; "
                                   + Self.asks("Password for 'https://example.invalid':"))
        await eventually { heard.prompts == [.login] }
        session.answer("alice")
        // The second prompt is reported only once the first is answered:
        // one live prompt at a time.
        await eventually { heard.prompts == [.login, .password] }
        #expect(session.isAwaitingInput)
        session.answer("s3cret")
        await eventually { heard.results.count == 1 }
        #expect(heard.results.first?.stdout == "got:alice\ngot:s3cret\n")
        #expect(heard.results.first?.exitCode == 0)
    }

    @Test func outputIsCollectedAndTheExitReported() async {
        guard hasSh else { return }
        let (session, heard) = start("printf out; printf err >&2; exit 3")
        await eventually { heard.results.count == 1 }
        #expect(heard.results.first?.stdout == "out")
        #expect(heard.results.first?.stderr == "err")
        #expect(heard.results.first?.exitCode == 3)
        #expect(heard.prompts.isEmpty)
        #expect(!session.isAwaitingInput)
    }

    /// The standard error is read as it arrives, so its ceiling is the
    /// loop's own to hold: over it the run ends the way `Shell.run` ends
    /// a runaway command — stopped, reported with the ceiling's sentence,
    /// nothing more collected — and it is not a cancellation of the
    /// user's. (The ceiling is narrowed here: 4 KiB of short lines cover
    /// the per-line scan too.)
    @Test func standardErrorOverTheCeilingEndsTheRun() async {
        guard hasSh else { return }
        let (session, heard) = start("yes 'remote: noise' >&2", outputLimit: 4096)
        await eventually { heard.results.count == 1 }
        #expect(heard.results.first?.exitCode == -1)
        #expect(heard.results.first?.stderr == Shell.outputLimitExceeded(4096))
        #expect(!session.cancelled)
    }

    /// Prompt-like text that is not an askpass echo is no prompt: git's
    /// own failure line, and anything a remote prints with a sideband
    /// prefix (a spoofed prompt through transfer output).
    @Test func onlyAnAskpassEchoIsAPrompt() async {
        guard hasSh else { return }
        let (session, heard) = start(
            "printf \"fatal: could not read Username for 'x': terminal prompts disabled\\n\" >&2; "
            + "printf \"remote: Password for 'https://x': \\n\" >&2; "
            + "printf \"Password for 'https://real': \\n\" >&2; sleep 0.2; echo late >&2")
        await eventually { heard.results.count == 1 }
        #expect(heard.prompts == [.password])
        #expect(!session.isAwaitingInput, "the command is over; nothing waits for input")
    }

    @Test func cancelStopsTheCommand() async {
        guard hasSh else { return }
        let (session, heard) = start(Self.asks("Password for 'https://example.invalid':"))
        await eventually { heard.prompts == [.password] }
        session.cancel()
        #expect(!session.isAwaitingInput)
        // Two stops race, and either may end the command first: the closed
        // FIFO fails the helper's read (the script's own exit 9), or the
        // SIGTERM of the teardown does (reported as 15). The contract is
        // that one of them did — within the suite's deadline, and as a
        // cancellation. Nothing in the script ends it on its own.
        let ended = await eventually { heard.results.count == 1 }
        #expect(ended, "the command outlived its cancel")
        #expect([9, 15].contains(heard.results.first?.exitCode), "\(heard.results.first?.exitCode)")
        #expect(session.cancelled)
    }

    /// A command that ignores SIGTERM still ends: the grace ends in SIGKILL.
    @Test func aCommandThatIgnoresSIGTERMIsKilledAnyway() async throws {
        guard hasSh else { return }
        try await withTempDirectory("session-term") { dir in
            // The script says when its ignore is in place, in a file: on a slow
            // machine the stop must not arrive before the trap does (the ignore
            // survives the exec below, so `sleep` carries it too).
            let flag = dir + "/trapped"
            // The command lives a minute on its own: the stop must end it while
            // it still lives (the bound is the sentinel's, not the machine's).
            let (session, heard) = start("trap '' TERM; : > \(flag); exec \(loneServer)")
            await eventually { FileManager.default.fileExists(atPath: flag) }
            let before = ContinuousClock.now
            session.cancel()
            await session.settled()
            await eventually { heard.results.count == 1 }
            #expect(heard.results.first?.exitCode == 9)
            #expect(ContinuousClock.now - before < endedWhileTheServerLived)
        }
    }

    @Test func aLaunchFailureIsReportedNotHung() async {
        let heard = Heard()
        let session = InteractiveShell()
        session.onEnd = { heard.results.append($0) }
        session.start(executable: "/nonexistent/swim-test-git", args: [], workDir: nil)
        await eventually { heard.results.count == 1 }
        #expect(heard.results.first?.exitCode == -1)
        #expect(heard.results.first?.stderr.isEmpty == false)
    }

    @Test func answerWithNoPromptIsIgnored() async {
        guard hasSh else { return }
        let (session, heard) = start("sleep 0.1; printf done")
        session.answer("nobody asked")             // no prompt, no FIFO write
        await eventually { heard.results.count == 1 }
        #expect(heard.results.first?.stdout == "done")
        #expect(heard.prompts.isEmpty)
    }

    /// The prompt rules, line by line. They run on bytes now — a runaway
    /// output must not cost the main actor a String per line — so the
    /// corpus pins that the rules themselves did not move.
    @Test func promptLinesAreClassifiedByTheirMarkers() {
        func line(_ text: String) -> ArraySlice<UInt8> { Array(text.utf8)[...] }
        func prompt(_ text: String) -> CredentialPrompt? { InteractiveShell.classifyPromptLine(line(text)) }

        // The four markers, each as its caller prints it.
        #expect(prompt("Username for 'https://example.invalid': ")?.kind == .login)
        #expect(prompt("Password for 'https://example.invalid': ")?.kind == .password)
        #expect(prompt("git@example.invalid's password: ")?.kind == .password)
        #expect(prompt("Enter passphrase for key '/home/u/.ssh/id_ed25519': ")?.kind == .password)
        // Leading and trailing spaces and tabs are not part of the prompt.
        #expect(prompt(" \t Password for 'https://example.invalid': \t")?.text == "Password for 'https://example.invalid':")
        // The text is decoded whole: a non-ASCII host survives.
        #expect(prompt("Username for 'https://hôte.example.invalid': ")?.text == "Username for 'https://hôte.example.invalid':")
        // A prefixed line is never a prompt, wherever the prefix sits.
        for prefix in ["fatal: ", "error: ", "remote: ", "warning: ", "hint: "] {
            #expect(prompt(prefix + "Password for 'https://example.invalid': ") == nil)
            #expect(prompt(" \t" + prefix + "Enter passphrase for key 'k': ") == nil)
        }
        // Not prompts.
        for noise in ["", " \t ", "Password", "password", "Username for", "fatal:",
                      "fatal: could not read Username for 'https://x': "] {
            #expect(prompt(noise) == nil)
        }
        // A non-ASCII space is not whitespace to the byte rules — the one
        // difference from trimming as text; git and ssh print ASCII.
        #expect(prompt("\u{00A0}Password for 'https://example.invalid': ") == nil)
    }

    /// The scan walks the whole standard error, line by line: a prompt
    /// after a flood of ordinary output is found as surely as the first.
    @Test func aPromptAfterAFloodOfOutputIsStillFound() async {
        guard hasSh else { return }
        let flood = "yes 'remote: noise' | head -n 200000 >&2; "
        let (session, heard) = start(flood + Self.asks("Password for 'https://example.invalid':"))
        await eventually { !heard.prompts.isEmpty }
        #expect(heard.prompts == [.password])
        #expect(heard.texts.first == "Password for 'https://example.invalid':")
        session.cancel()
        await eventually { !heard.results.isEmpty }
    }

    /// The askpass routing is what the command sees: both helper variables,
    /// a FIFO that exists while the command runs — and is gone after.
    @Test func theAskpassRoutingIsInTheEnvironmentAndTheFifoIsRemovedAfter() async throws {
        guard hasSh else { return }
        let (_, heard) = start(
            "printf '%s\\n' \"$GIT_ASKPASS\"; [ -p \"$SWIM_CRED_FIFO\" ] && echo fifo; printf '%s\\n' \"$SWIM_CRED_FIFO\"")
        await eventually { heard.results.count == 1 }
        let lines = heard.results.first?.stdout.split(separator: "\n").map(String.init) ?? []
        guard lines.count == 3, lines[1] == "fifo" else {
            Issue.record("askpass routing incomplete: \(lines)")
            return
        }
        #expect(lines[0].hasSuffix("swim-askpass-\(getuid()).sh"))
        #expect(FileManager.default.fileExists(atPath: lines[2]) == false, "the FIFO outlived its session")
    }
}

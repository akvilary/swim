#if canImport(Glibc)
@preconcurrency import Glibc
#else
@preconcurrency import Darwin
#endif
import Foundation
import Subprocess
import SwimCore

/// The credential kind a pending askpass prompt asks for.
enum CredentialKind {
    case login
    case password

    /// Plate/center label: "login" / "password".
    var label: String { self == .login ? "login" : "password" }
    /// The same for narrow terminals: "login" / "pass".
    var narrowLabel: String { self == .login ? "login" : "pass" }

    /// Status-bar mode label replacing COMMAND while the credential is typed.
    var statusLabel: String { self == .login ? "LOGIN" : "PASSWORD" }
    var statusLabelNarrow: String { self == .login ? "LOGIN" : "PASS" }
}

/// A credential prompt surfaced by an `InteractiveShell` session.
struct CredentialPrompt: Sendable {
    let kind: CredentialKind
    let text: String
}

/// A git command that may stop to ask for credentials (`git pull`, `git
/// push`) — a subprocess whose standard error is watched while it runs.
/// Prompting is routed through a generated askpass helper (GIT_ASKPASS /
/// SSH_ASKPASS):
///
///     #!/bin/sh
///     printf '%s\n' "$1" >&2                        # prompt -> stderr
///     IFS= read -r ans < "$SWIM_CRED_FIFO" || exit 1 # answer channel
///     printf '%s\n' "$ans"                          # -> git (stdout)
///
/// The prompt reaches swim through stderr (inherited by every helper
/// child), but the ANSWER cannot ride the session's stdin: for HTTP(S)
/// remotes git asks credentials inside the git-remote-https transport
/// helper, whose stdin is the protocol pipe to the parent git process —
/// an askpass inheriting it reads protocol junk, and a write to the
/// nobody-reads session stdin hits EPIPE. ssh's askpass gets /dev/null
/// instead of stdin for the same reason. The answer channel is therefore
/// a per-session FIFO named in `SWIM_CRED_FIFO`, opened O_RDWR eagerly:
/// the open never blocks, a written line buffers until the asking
/// helper consumes it, and writes cannot EPIPE while the session holds
/// the fd (it is a reader itself). The password never touches disk.
///
/// Concurrency: the session is main-actor state, like everything else
/// that acts on the editor. The process runs through `swift-subprocess`
/// (`ChildProcess`); its output is read on the session's own task and
/// what it finds — a prompt, the end — is reported to the owner right
/// there, in arrival order. Cancelling closes the FIFO (every blocked
/// helper read fails, which also releases the descriptors they inherited)
/// and stops the process: SIGTERM, a second's grace, SIGKILL.
@MainActor
final class InteractiveShell {

    /// A prompt the process is blocked on — delivered once, when it is
    /// first seen in the standard error.
    var onPrompt: ((CredentialPrompt) -> Void)?
    /// The command is over: its whole output and how it ended.
    var onEnd: ((Shell.Result) -> Void)?

    private var run: Task<Void, Never>?
    private var fifoFd: Int32 = -1
    private var fifoPath: String?
    /// The exit was taken: nothing signals the process any more.
    private var ended = false
    private(set) var cancelled = false
    /// The prompt the process is waiting on, nil when there is none: set
    /// when the prompt arrives, cleared when it is answered or the
    /// command is cancelled.
    private(set) var prompt: CredentialPrompt?

    /// The most output the session collects of either stream — the
    /// app-wide ceiling (`Shell.maximumOutputBytes`). A narrower one serves
    /// the tests, which then reach it in kilobytes.
    private let outputLimit: Int

    init(outputLimit: Int = Shell.maximumOutputBytes) {
        self.outputLimit = outputLimit
    }

    var isAwaitingInput: Bool { prompt != nil }

    /// Submits the typed credential — one line into the FIFO; the
    /// asking helper consumes it. EPIPE is impossible while the session
    /// holds the O_RDWR descriptor; any other hard error ends the write
    /// quietly (PipeWriter).
    func answer(_ text: String) {
        guard prompt != nil, fifoFd >= 0 else { return }
        prompt = nil
        PipeWriter.writeAll(Data((text + "\n").utf8), to: fifoFd)
    }

    /// Aborts the operation: closes the FIFO (every helper child blocked
    /// on its read fails — releasing the descriptors they inherited) and
    /// stops the process.
    func cancel() {
        cancelled = true
        prompt = nil
        closeFifo()
        run?.cancel()
    }

    /// Returns when nothing of the session runs — after `cancel()`, or by
    /// itself once the command ended.
    func settled() async {
        await run?.value
    }

    func start(executable: String, args: [String], workDir: String?) {
        guard run == nil else { return }
        var askpass: [String: String] = [:]
        if let askpassHelper = Self.askpassHelperPath {
            let path = FileManager.default.temporaryDirectory
                .appendingPathComponent("swim-cred-\(getpid())-\(UUID().uuidString).fifo").path
            if mkfifo(path, 0o600) == 0 {
                let fd = open(path, O_RDWR)
                if fd >= 0 {
                    fifoFd = fd
                    fifoPath = path
                    askpass["SWIM_CRED_FIFO"] = path
                } else {
                    // The session unlinks the FIFO at its end, and only a
                    // session that holds it open ever ends: unopened, the
                    // name is litter from here.
                    unlink(path)
                }
            }
            askpass["GIT_ASKPASS"] = askpassHelper
            askpass["SSH_ASKPASS"] = askpassHelper
            // OpenSSH >= 8.4: use askpass even though a tty is attached
            // (ours is busy being a TUI). Older ssh ignores the variable.
            askpass["SSH_ASKPASS_REQUIRE"] = "force"
        }
        // Without the askpass routing (the helper could not be written)
        // git must still never ask on the terminal: the child runs in a
        // background process group, and a read from the tty would only
        // stop it for good. It fails, and the failure is the output.
        askpass["GIT_TERMINAL_PROMPT"] = "0"
        // The askpass routing on top of the child-environment policy
        // every swim subprocess gets (ChildProcess): the locale vars
        // must not stay inherited here — git pull/push output lands in
        // swim's UI (AppLocale).
        let environment = Subprocess.Environment.swim(adding: askpass)
        run = Task {
            await self.serve(executable: executable, args: args, workDir: workDir, environment: environment)
        }
    }

    /// Runs the command to its end and reports it. The standard output is
    /// collected whole; the standard error is read as it arrives, for the
    /// askpass prompts in it.
    private func serve(executable: String, args: [String], workDir: String?,
                       environment: Subprocess.Environment) async {
        var stderr = [UInt8]()
        var scanned = 0
        /// The standard error went over the ceiling: the run is stopped
        /// and reported as `Shell.run` reports a runaway command.
        var overflowed = false
        do {
            let result = try await Subprocess.run(
                .at(executable),
                arguments: Arguments(args),
                environment: environment,
                workingDirectory: workDir?.asFilePath,
                platformOptions: .swimSession,
                // Not the answer channel (see the type comment): no
                // input at all, so the child can never reach the
                // terminal's stdin.
                input: .none,
                output: .bytes(limit: outputLimit),
                error: .sequence
            ) { execution in
                do {
                    for try await chunk in execution.standardError {
                        let bytes = chunk.withUnsafeBytes { [UInt8]($0) }
                        // The ceiling the library holds the standard output
                        // to. This stream is read as it arrives, so the
                        // ceiling is this loop's to hold — and over it the
                        // run ends as the library ends one: stopped,
                        // reported, nothing more collected.
                        guard stderr.count + bytes.count <= outputLimit else {
                            overflowed = true
                            // The stop `cancel()` gives, without its mark:
                            // a runaway output ended this, not the user.
                            run?.cancel()
                            break
                        }
                        stderr.append(contentsOf: bytes)
                        // Every complete line since the last look; a prompt
                        // is reported as soon as it is seen, while the
                        // process is still running.
                        while scanned < stderr.count {
                            let (found, next) = Self.scanPrompt(in: stderr, from: scanned)
                            if next == scanned { break }          // the tail is not a line yet
                            scanned = next
                            if let found, !cancelled, prompt == nil {
                                prompt = found
                                onPrompt?(found)
                            }
                        }
                    }
                } catch is CancellationError {
                    // The session was cancelled: the stop is the library's
                    // now (the teardown), and the run still ends with what
                    // was collected and the status the stop gave.
                }
            }
            end(stdout: overflowed ? [] : result.standardOutput,
                stderr: overflowed ? Array(Shell.outputLimitExceeded(outputLimit).utf8) : stderr,
                exitCode: overflowed ? -1 : ChildProcess.exitCode(of: result.terminationStatus))
        } catch {
            // Not launched, or an output went over the ceiling: over,
            // with the reason in the standard error's place.
            let reason = overflowed
                ? Shell.outputLimitExceeded(outputLimit)
                : Shell.outputLimitMessage(for: error, limit: outputLimit) ?? error.localizedDescription
            end(stdout: [], stderr: Array(reason.utf8), exitCode: -1)
        }
    }

    /// The command is over, however it ended: the FIFO goes first (it is
    /// the session's), then the owner is told — once.
    private func end(stdout: [UInt8], stderr: [UInt8], exitCode: Int32) {
        guard !ended else { return }
        ended = true
        prompt = nil               // nothing waits for an answer any more
        closeFifo()
        if let fifoPath { unlink(fifoPath) }
        onEnd?(Shell.Result(stdout: String(decoding: stdout, as: UTF8.self),
                            stderr: String(decoding: stderr, as: UTF8.self),
                            exitCode: exitCode))
    }

    private func closeFifo() {
        guard fifoFd >= 0 else { return }
        close(fifoFd)
        fifoFd = -1
    }

    // MARK: - Prompt detection

    /// Scans complete lines from `from` for an askpass prompt, stopping
    /// at the first match; returns the advanced scan offset (a line is
    /// never matched twice, an incomplete tail waits for more bytes).
    private static func scanPrompt(in errBuf: [UInt8], from scanned: Int) -> (CredentialPrompt?, Int) {
        var start = scanned
        while let nl = errBuf[start...].firstIndex(of: 0x0A) {
            let line = errBuf[start..<nl]
            start = nl + 1
            if let prompt = classifyPromptLine(line) {
                return (prompt, start)
            }
        }
        return (nil, start)
    }

    /// git askpass prompts: `Username for 'https://…': ` /
    /// `Password for 'https://…': `; ssh (SSH_ASKPASS):
    /// `user@host's password: ` / `Enter passphrase for key '…': `.
    /// Matched by stable ASCII markers. Prefixed lines are excluded:
    /// git's own `fatal: could not read Username for …` (a failed auth
    /// must not rearm a prompt) and the sideband prefixes (`remote:`,
    /// `warning:`, `hint:`) — a remote can print spoofed prompt text
    /// through the transfer output, and only a real askpass echo arrives
    /// unprefixed. The markers assume git speaks English: true today
    /// (the askpass templates are untranslated and the app locale pins
    /// the child environment — AppLocale); revisit here before the
    /// locale config ever ships a non-English default.
    ///
    /// The rules run on bytes, and only a line that matched becomes a
    /// String: a runaway tool can pour the whole output ceiling through
    /// the scan (millions of short lines), and the scan runs on the main
    /// actor — a String per line cost seconds there, the same rules on
    /// bytes tens of milliseconds. Every marker is ASCII, one byte per
    /// character in UTF-8, so the comparison is exact. The one difference
    /// from trimming as text: a non-ASCII space (U+00A0) no longer counts
    /// as whitespace — git and ssh print ASCII.
    static func classifyPromptLine(_ line: ArraySlice<UInt8>) -> CredentialPrompt? {
        var start = line.startIndex
        var end = line.endIndex
        while start < end, isSpaceOrTab(line[start]) { start += 1 }
        while end > start, isSpaceOrTab(line[end - 1]) { end -= 1 }
        let trimmed = line[start..<end]
        guard start < end,
              !excludedPromptPrefixes.contains(where: { trimmed.starts(with: $0) }) else { return nil }
        let kind: CredentialKind
        if trimmed.starts(with: loginMarker) {
            kind = .login
        } else if trimmed.starts(with: passwordMarker) {
            kind = .password
        } else if trimmed.suffix(passwordSuffix.count).elementsEqual(passwordSuffix) {
            kind = .password
        } else if trimmed.starts(with: passphraseMarker) {
            kind = .password
        } else {
            return nil
        }
        return CredentialPrompt(kind: kind, text: String(decoding: trimmed, as: UTF8.self))
    }

    private static func isSpaceOrTab(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09
    }

    private static let excludedPromptPrefixes: [[UInt8]] =
        ["fatal:", "error:", "remote:", "warning:", "hint:"].map { Array($0.utf8) }
    private static let loginMarker: [UInt8] = Array("Username for ".utf8)
    private static let passwordMarker: [UInt8] = Array("Password for ".utf8)
    private static let passwordSuffix: [UInt8] = Array("password:".utf8)
    private static let passphraseMarker: [UInt8] = Array("Enter passphrase".utf8)

    // MARK: - Askpass helper

    /// One-time askpass helper (see the type comment), per-user in the
    /// system temp dir. Nil if the filesystem refused — credential
    /// routing then degrades to git's non-interactive default.
    ///
    /// FileWriter with `.current` + enforced 0700, deliberately NOT the
    /// preserve semantics an edited file gets: the path is FIXED in
    /// world-writable /tmp, so the written file must belong to the
    /// WRITING process no matter what previously sat there — a foreign
    /// pre-planted file whose ownership a preserve-chown would keep
    /// would hand root code execution through GIT_ASKPASS (the script
    /// is exec'd by the git child; its owner can rewrite it at will) —
    /// and a pre-planted SYMLINK there must not redirect the write at
    /// its target: `.current` never follows the name's final component,
    /// the rename replaces the entry itself.
    private static let askpassHelperPath: String? = {
        let script = "#!/bin/sh\nprintf '%s\\n' \"$1\" >&2\n[ -n \"$SWIM_CRED_FIFO\" ] || exit 1\nIFS= read -r ans < \"$SWIM_CRED_FIFO\" || exit 1\nprintf '%s\\n' \"$ans\"\n"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("swim-askpass-\(getuid()).sh")
        do {
            try FileWriter.write(script, to: url.path, owner: .current(mode: 0o700))
            return url.path
        } catch {
            return nil
        }
    }()
}

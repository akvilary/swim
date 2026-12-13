import Foundation
import SwimCore

@MainActor
class CommandWindow: Window {
    override var availableModes: [WindowMode] { [.menu, .command] }
    private var title: String = ""
    private var outputLines: [Substring] = []
    private var scrollOffset: Int = 0
    var isRunning: Bool { session != nil }
    /// The running command — an animated wait.
    private let runWait = SpinnerWait()
    var workingDirectory: String = ""
    /// The door to git for the window's own probe (`ls-files -u` after
    /// a failed merge). The interactive session below has its own
    /// executable and directory.
    var git: GitManager?
    /// The program the window runs: git. A test stands a shell script in
    /// its place.
    var executable = gitExecutable
    /// The running command's session; the window is running exactly while
    /// there is one.
    private(set) var session: InteractiveShell?
    /// The credential kind being typed in the command line, if any —
    /// git is blocked on an askpass prompt right now.
    private var inputKind: CredentialKind?
    /// The finished run was Esc-cancelled — the done plate says so.
    private var lastRunCancelled = false
    /// A command queued to run in this window right after the current
    /// one SUCCEEDS (the branch picker's menu-mode Ctrl+Enter: switch,
    /// then pull). Dropped on failure or Esc-cancel — the
    /// predecessor's output stays on screen explaining why.
    private var followUp: (label: String, args: [String])?
    /// The shape (user args + ref) of the LAST merge run here — a
    /// conflicted finish offers ours/theirs retries that preserve it.
    private var lastMergeShape: MergeShape?

    func runCommand(_ label: String, args: [String], then chaining: (label: String, args: [String])? = nil) {
        // A previous run may still be blocked on a credential nobody
        // will ever answer — cancel it before starting the new one.
        session?.cancel()
        title = label
        outputLines = []
        scrollOffset = 0
        lastRunCancelled = false
        inputKind = nil
        followUp = chaining
        // A new command supersedes an unanswered conflict choice —
        // the conflicted state stays on disk untouched, git's own
        // `git merge --abort` is the way out if that is what happened.
        mergeConflict = nil
        // Remember the merge's shape (user args + the ref after `--`)
        // so a conflicted finish can offer ours/theirs retries that
        // PRESERVE what the user asked for (--no-ff etc.).
        lastMergeShape = args.first == "merge" ? parseMergeShape(args) : nil
        visible = true
        dirty = true

        // No directory of its own: the editor's (an empty path would be a
        // launch failure).
        let workDir = workingDirectory.isEmpty ? nil : workingDirectory
        let newSession = InteractiveShell()
        session = newSession
        runWait.begin(shownBy: self)
        // What the session finds, it reports here — a prompt as soon as
        // it appears in the command's output, the end when it is over.
        // A session the window has moved on from is not listened to.
        newSession.onPrompt = { [weak self, weak newSession] prompt in
            guard let self, self.session === newSession else { return }
            self.promptArrived(prompt)
        }
        newSession.onEnd = { [weak self, weak newSession] result in
            guard let self, self.session === newSession else { return }
            self.finish(with: result, cancelled: newSession?.cancelled ?? false)
        }
        newSession.start(executable: executable, args: args, workDir: workDir)
    }

    /// The merge invocation's shape: the user's pass-through arguments
    /// and the ref, split at the `--` separator the picker rebuilds
    /// (`git merge <args> -- <name>`). Nil when the shape doesn't hold
    /// (no `--`, no name) — the conflict offer is skipped then.
    private struct MergeShape {
        let userArgs: [String]
        let name: String
    }

    private func parseMergeShape(_ args: [String]) -> MergeShape? {
        // dash >= 1, not > 1: a no-arguments merge is
        // ["merge", "--", name] — the separator sits right after the
        // subcommand and the user-args slice is simply empty.
        guard let dash = args.firstIndex(of: "--"), dash >= 1,
              dash + 1 < args.count else { return nil }
        return MergeShape(userArgs: Array(args[1..<dash]), name: args[dash + 1])
    }

    /// A merge finished with conflicts on disk: the window holds a
    /// one-key choice until the user resolves it (k/o/t) or Esc aborts
    /// the merge. The state is the offer itself — nothing runs until
    /// a key picks.
    private var mergeConflict: MergeShape?

    /// Detects the conflicted state after a failed merge: `ls-files -u`
    /// lists unmerged index entries (empty after --abort, empty on a
    /// clean merge — self-gating against every other finished merge).
    /// Awaited — git takes time and the window is not waiting for it.
    private func detectMergeConflicts() async -> Bool {
        guard let git else { return false }
        let result = await git.run(["ls-files", "-u"])
        return result.exitCode == 0 && !result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The process is blocked on a credential prompt — it becomes this
    /// window's command line: login first, then password. The prompt takes
    /// the line when it arrives, unless the user is typing a command in
    /// this window right now: then it waits until they leave (see
    /// exitCommandMode).
    private func promptArrived(_ prompt: CredentialPrompt) {
        guard mode != .command else { return }
        inputKind = prompt.kind
        enterCommandMode()
        dirty = true
        delegate?.requestRender()
    }

    /// True while Enter executes the user's own command (no prompt on the
    /// line). The base exits the line BEFORE it executes: were a prompt
    /// waiting behind the command to take the line in between, the command
    /// text would go out as that prompt's answer.
    private var executingOwnCommand = false

    override func exitCommandMode() {
        super.exitCommandMode()
        if executingOwnCommand { return }
        // A prompt that arrived mid-command takes the line now. Not right
        // after Enter answered one: its kind is still set (the answer
        // follows this call), and the prompt is cleared with it.
        if inputKind == nil, let prompt = session?.prompt {
            promptArrived(prompt)
        }
    }

    private func finish(with result: Shell.Result, cancelled: Bool) {
        session = nil
        runWait.end()
        if mode == .command { exitCommandMode() }
        inputKind = nil
        lastRunCancelled = cancelled
        outputLines = result.combined.isEmpty && !result.stderr.isEmpty
            ? [Substring(result.stderr)]
            : result.combined.split(separator: "\n", omittingEmptySubsequences: false)
        dirty = true
        // Report first, chain second: the app (stats, git panel, tab
        // sweep) must reflect the finished command before its
        // follow-up starts rewriting the world again. The follow-up
        // only runs while the window is still open — closing it (Esc,
        // `:q`) abandons the chain instead of resurrecting the window
        // unfocused mid-operation. The predecessor itself may still
        // complete (its process was already running) — pre-existing
        // semantics of closing a running command window.
        delegate?.gitCommandFinished(title)
        if visible, !cancelled, result.exitCode == 0, let next = followUp {
            followUp = nil
            runCommand(next.label, args: next.args)
            return
        }
        followUp = nil
        // A failed merge with unmerged index entries is not just an
        // error to read — offer the resolution choice (the picker's
        // `m` deliberately does not ask the policy blind). Runs only
        // for a real conflict: -X retries cannot conflict and an
        // --abort leaves ls-files -u empty.
        if visible, !cancelled, result.exitCode != 0, let shape = lastMergeShape {
            offerConflictChoice(shape, shown: visible)
        }
        delegate?.requestRender()
    }

    /// The conflict probe runs after the merge process, on its own: the
    /// choice appears when git has answered and the window still shows
    /// the merge.
    private func offerConflictChoice(_ shape: MergeShape, shown: Bool) {
        Task { @MainActor [weak self] in
            // The probe took time: a window closed meanwhile offers nothing.
            guard let self, await self.detectMergeConflicts(), self.visible == shown else { return }
            mergeConflict = shape
            dirty = true
            delegate?.requestRender()
        }
    }

    /// Called when the window is closed while the process still waits
    /// for a credential — the operation is cancelled (killed) instead
    /// of hanging with no one to answer it.
    func cancelPendingCredential() {
        if let session, session.isAwaitingInput { session.cancel() }
    }

    override func executeCommand(_ cmd: String) -> Bool {
        // Enter in the credential command line — one line into the
        // waiting process's stdin; git proceeds (or asks for the
        // password next).
        if inputKind != nil, let session, session.isAwaitingInput {
            inputKind = nil
            session.answer(cmd)
            dirty = true
            return true
        }
        return super.executeCommand(cmd)
    }

    override func handleKey(_ key: Key) -> Bool {
        // The conflict choice is modal over this window: one key
        // decides, anything else re-prompts (the write-confirm's
        // discipline). k keeps the conflicted state for manual
        // resolution in the editor (commit from the git panel when
        // done); o/t abort and re-merge with -X ours/theirs,
        // PRESERVING the user's own merge arguments (--no-ff etc.);
        // Esc aborts the merge outright.
        if let shape = mergeConflict {
            switch key {
            case .char("k"), .char("K"):
                mergeConflict = nil
                delegate?.reportError("Conflicts left for manual resolution — resolve in the editor, a in the git panel, then c")
                dirty = true
            case .char("o"), .char("O"):
                mergeConflict = nil
                retryMergeResolving("ours", shape: shape)
            case .char("t"), .char("T"):
                mergeConflict = nil
                retryMergeResolving("theirs", shape: shape)
            case .escape:
                mergeConflict = nil
                delegate?.runGitCommand(label: "git merge --abort", args: ["merge", "--abort"])
            default:
                break
            }
            return true
        }
        switch key {
        case .char("j"), .down:
            if !isRunning {
                let visibleLines = max(0, height - 1)
                if scrollOffset + visibleLines < outputLines.count {
                    scrollOffset += 1; dirty = true
                }
            }
        case .char("k"), .up:
            if !isRunning {
                if scrollOffset > 0 { scrollOffset -= 1; dirty = true }
            }
        case .escape:
            return false
        default: return false
        }
        return true
    }

    /// The o/t arm: abort the conflicted merge, then re-merge with the
    /// `-X ours/theirs` hunk-level policy — the user's own arguments
    /// ride along, so a `--no-ff` merge stays --no-ff through the
    /// retry. The chain's follow-up contract runs the retry only
    /// after a successful abort.
    private func retryMergeResolving(_ strategy: String, shape: MergeShape) {
        let userArgs = shape.userArgs.joined(separator: " ")
        let argPrefix = userArgs.isEmpty ? "" : userArgs + " "
        delegate?.runGitCommand(
            label: "git merge --abort", args: ["merge", "--abort"],
            then: (
                label: "git merge \(argPrefix)-X \(strategy) \(shape.name)",
                args: ["merge"] + shape.userArgs + ["-X", strategy, "--", shape.name]
            ))
    }

    override func handleCommandModeKey(_ key: Key) -> Bool {
        // Enter acts on what is on the line as it is pressed. The user's
        // own command executes even with a prompt waiting behind it, and
        // the prompt takes the line right after (exitCommandMode steps
        // over it meanwhile), unless the command closed this window.
        if case .enter = key, inputKind == nil, session?.prompt != nil {
            executingOwnCommand = true
            let handled = super.handleCommandModeKey(key)
            executingOwnCommand = false
            if inputKind == nil, mode != .command, visible, let prompt = session?.prompt {
                promptArrived(prompt)
            }
            return handled
        }
        // Esc while typing a credential cancels the whole operation:
        // the process is terminated, not just left without an answer.
        // Only a prompt that is ON the line: one waiting behind the
        // user's own command is no reason to kill the run, which that
        // Esc leaves, and the prompt takes the line.
        if case .escape = key, inputKind != nil, let session, session.isAwaitingInput {
            session.cancel()
            inputKind = nil
            dirty = true
        }
        return super.handleCommandModeKey(key)
    }

    /// While a credential is typed, the status-bar COMMAND label reads
    /// LOGIN / PASSWORD (PASS on narrow terminals).
    override func commandModeLabel() -> String? {
        guard let kind = inputKind else { return nil }
        return width >= 45 ? kind.statusLabel : kind.statusLabelNarrow
    }

    /// The password is never shown — asterisks of the same length keep
    /// the caret honest; the login stays visible as usual.
    override func masksCommandLine() -> Bool {
        inputKind == .password
    }

    override func update() {
        clear()

        if isRunning, let kind = inputKind {
            let label = width >= 20 ? kind.label : kind.narrowLabel
            drawHeader(" \(runWait.glyph) \(title) — waiting for \(label) ", fg: Theme.orange)
            let msg = "Type \(label) in the command line (Enter — submit, Esc — cancel)"
            drawCenteredMessage(msg, fg: Theme.orange, bold: false)
            return
        }

        if mergeConflict != nil {
            // The choice is the plate; the merge's own CONFLICT output
            // below explains WHAT conflicted — same rendering as the
            // done branch.
            drawHeader(" Merge conflicts — k: keep & resolve, o: ours, t: theirs, Esc: abort ", fg: Theme.red)
            let visibleLines = max(0, height - 1)
            for i in 0..<visibleLines {
                let lineIdx = scrollOffset + i
                guard lineIdx < outputLines.count else { break }
                let line = outputLines[lineIdx]
                let fg: Color = line.hasPrefix("fatal") || line.hasPrefix("error") ? Theme.red : Theme.fgDark
                drawLine(String(line.prefix(width)), row: i + 1, fg: fg)
            }
        } else if isRunning {
            drawHeader(" \(runWait.glyph) \(title) ", fg: Theme.blue)
            drawCenteredMessage("\(runWait.glyph) Running \(title)...", fg: Theme.blue)
        } else {
            let header = lastRunCancelled
                ? " \(title) — cancelled (Esc to close) "
                : " \(title) — done (Esc to close) "
            drawHeader(header, fg: lastRunCancelled ? Theme.orange : Theme.green)
            let visibleLines = max(0, height - 1)
            for i in 0..<visibleLines {
                let lineIdx = scrollOffset + i
                guard lineIdx < outputLines.count else { break }
                let line = outputLines[lineIdx]
                let fg: Color = line.hasPrefix("fatal") || line.hasPrefix("error") ? Theme.red : Theme.fgDark
                drawLine(String(line.prefix(width)), row: i + 1, fg: fg)
            }
        }
    }

}

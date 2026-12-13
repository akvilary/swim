import Foundation
import SwimCore

@MainActor
protocol WindowDelegate: AnyObject {
    func openFile(_ path: String)
    func openFileAtLine(_ path: String, line: Int)
    /// A command of the write-and-quit family typed on the command line
    /// (`:q`, `:wq`, `:wqa`, … — spelled the way vim spells them,
    /// `WriteQuit`). Every window can type it; the application executes
    /// it: closes the focused window, writes the editor's tab and closes
    /// it, quits.
    func handleEditorCommand(_ cmd: WriteQuit)
    /// `:terminal` / `:term` / `:sh` — open the built-in terminal.
    func openTerminal()
    /// `:log` — open the git log.
    func openGitLog()
    /// What no window knows (`:e`, `:s`, `:N`, `/`): the editor's own —
    /// a file's commands act on the editor's tab from whichever window
    /// they were typed, as in vim. False when the editor does not know
    /// the command either: the window answers "Not an editor command".
    func executeEditorCommand(_ cmd: String) -> Bool
    /// Runs a git command in the command window. The optional
    /// follow-up starts automatically once the command SUCCEEDS (see
    /// CommandWindow.runCommand(then:)) — the branch picker's
    /// menu-mode Ctrl+Enter: switch, then pull.
    func runGitCommand(label: String, args: [String], then followUp: (label: String, args: [String])?)
    func gitCommandFinished(_ label: String)
    func terminalCommandFinished()
    /// `amend` — the session will rewrite HEAD (`A` in the git panel):
    /// the commit window prefills with the last message and `:w` runs
    /// `git commit --amend`. `amendTarget` — the short hash of the
    /// commit being rewritten (empty for a plain commit): shown in the
    /// plate so the user sees WHICH commit `:w` will replace.
    func requestCommitMessage(prefill: String, amend: Bool, amendTarget: String)
    func requestCommit()
    func reportError(_ message: String)
    func requestRender()
    func updatePreview(path: String?, highlightLine: Int)
    func bufferClosed(_ buffer: EditorBuffer)
    func fileSaved()
    /// A create/delete/rename/copy in the explorer changed the worktree
    /// — the repository state should be read again. (The git panel's own
    /// actions refresh through the manager directly.)
    func gitWorktreeChanged()
    /// A git-panel operation rewrote a working-tree file (a discard of
    /// the whole file or a hunk): any clean editor tab for it should be
    /// reloaded from disk.
    func fileChangedOnDisk(_ path: String)
    /// The `w` answer of the changed-on-disk confirm prompt, and the file
    /// is written: a command that stopped at that question goes on.
    func writeConfirmAnsweredWithWrite()
    /// The [R]eload answer of the changed-on-disk confirm prompt —
    /// discard the active tab's edits and reload it from disk.
    func reloadActiveBufferDiscardingEdits()
    func activeFileChanged()
    func requestClose(_ window: Window)
    /// `gd` — go to the definition of the symbol under the asking
    /// window's cursor, in the asking window's OWN document: the path
    /// travels with the question, so an answer can never describe
    /// another buffer (scratch editors have no document and do not ask).
    /// The answer is applied by the app only while no input happened
    /// since the question (Application's input epoch).
    func requestGoToDefinition(path: String, line: Int, charUtf16: Int)
    /// `gb` — the target an editor window popped off ITS jump stack.
    /// Cross-file effects are app-owned: space switch, tab open,
    /// positioning (the same funnel as gd's landing). The stack itself
    /// is per-window; today only the main editor records entries
    /// (scratch editors hold unnamed buffers).
    func requestGoBack(path: String, line: Int, colUtf16: Int)
}

extension WindowDelegate {
    /// Two-argument convenience for the no-follow-up callers (git
    /// panel's pull/push, the commit flow) — protocols can't declare
    /// default parameter values, so the default lives here.
    func runGitCommand(label: String, args: [String]) {
        runGitCommand(label: label, args: args, then: nil)
    }
}

import Foundation
import SwimCore

/// Thin layer over the editor for the commit message: a real editor
/// window in the command slot below the git panel, opened in insert
/// mode. Writing means committing (`:w`, `:wq`, `:x`); quitting discards
/// (`:q`, `:q!`, double Esc — insert Esc drops to normal, the second
/// Esc closes the window). The header plate ("Commit @ branch") is set
/// by the application when the window opens.
///
/// A scratch editor holds a MESSAGE, never a file. Both ways a file can
/// enter an editor window are closed here — `:e file` / `:e! file`
/// (`editFile`) and an open from outside (`openFile`) — so `:e file`
/// followed by `:w` can never commit a file's text as the message. The
/// refusal sits on the two operations, not on command spellings: a new
/// `:e` form cannot slip past it. It is also what keeps `gd`'s own
/// refusal complete — a definition answer always lands in the MAIN
/// editor, so a scratch editor must never hold a document to ask about.
@MainActor
class CommitWindow: EditorWindow {
    static let noFileMessage = "No file in the commit editor"

    override func executeCommand(_ cmd: String) -> Bool {
        // The message IS the file here: `:w`, `:wq` and `:x` commit.
        // Every other spelling of the family (`:q`, `:qa`, …) is every
        // window's, the way the base takes it.
        if let command = WriteQuit.parse(cmd) {
            switch command {
            case .write, .writeQuit, .exit:
                delegate?.requestCommit()
                return true
            default:
                break
            }
        }
        return super.executeCommand(cmd)
    }

    @discardableResult
    override func editFile(_ path: String) -> EditorBuffer? {
        lastError = Self.noFileMessage
        return nil
    }

    @discardableResult
    override func openFile(_ path: String) -> Bool {
        lastError = Self.noFileMessage
        return false
    }
}

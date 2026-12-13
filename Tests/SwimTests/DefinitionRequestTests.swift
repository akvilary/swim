import Testing
import Foundation
import SwimCore
@testable import Swim

/// `gd` asks about the symbol under the ASKING window's cursor in the
/// asking window's OWN document. The path travels with the question
/// (WindowDelegate.requestGoToDefinition(path:…)): before it did not,
/// and the app filled in the main editor's file — so `gd` typed in the
/// commit editor sent a request about another document, and the answer
/// jumped the main editor and pulled the user out of the commit.
@MainActor
struct DefinitionRequestTests {

    /// A window without a document has nothing to look a symbol up in:
    /// refused on the spot, in its own error slot (vim's "No file name"),
    /// and the app is never asked.
    @Test func gdInAnUntitledBufferAsksNothing() {
        let stub = StubDelegate()
        let w = makeTestEditor(lineCount: 5)
        w.delegate = stub
        press("gd", on: w)
        #expect(stub.definitionRequests.isEmpty)
        #expect(w.lastError == "No file name")
    }

    /// The commit editor is exactly such a window — the case the missing
    /// path was reachable through.
    @Test func gdInTheCommitEditorAsksNothing() {
        let stub = StubDelegate()
        let commit = CommitWindow()
        commit.width = 80
        commit.height = 31
        commit.delegate = stub
        commit.newFile()
        commit.buffer?.insert("subject\n\nbody", at: 0)
        commit.cursorLine = 2
        press("gd", on: commit)
        #expect(stub.definitionRequests.isEmpty)
        #expect(commit.lastError == "No file name")
    }

    /// A scratch editor holds a MESSAGE, never a file: every way a file can
    /// enter an editor window is refused — `:e file`, `:e! file`, an open
    /// from outside. Before, `:e a.go` gave the commit editor a named
    /// buffer, `gd` then asked, and the answer pulled the user out of the
    /// commit; `:e file` followed by `:w` committed the file's text.
    @Test func theCommitEditorNeverTakesAFile() throws {
        try withTempDirectory("commit", files: ["t.txt": "file text"]) { dir in
            let path = dir + "/t.txt"
            let commit = CommitWindow()
            commit.width = 80
            commit.height = 31
            commit.newFile()
            commit.buffer?.insert("subject", at: 0)
            let refused = "No file in the commit editor"

            _ = commit.executeCommand("e \(path)")           // unmodified buffer
            #expect(commit.filePath == nil)
            #expect(commit.lastError == refused)
            _ = commit.executeCommand("e! \(path)")          // the force spelling
            #expect(commit.filePath == nil)
            #expect(commit.lastError == refused)
            #expect(commit.openFile(path) == false)          // an open from outside
            #expect(commit.filePath == nil)
            #expect(commit.lastError == refused)
            #expect(commit.buffer?.getAllText() == "subject", "the message is untouched")

            // So gd, asked after all three attempts, still has nothing to ask about.
            let stub = StubDelegate()
            commit.delegate = stub
            press("gd", on: commit)
            #expect(stub.definitionRequests.isEmpty)
            #expect(commit.lastError == "No file name")
        }
    }

    /// A named buffer asks about ITS document at ITS cursor — the line
    /// index and the UTF-16 column of the asking window.
    @Test func gdNamesItsOwnDocumentAndCursor() throws {
        try withTempDirectory("gd", files: ["t.txt": "alpha\nbeta\ngamma delta\n"]) { dir in
            let stub = StubDelegate()
            let path = dir + "/t.txt"

            let w = makeTestEditor(lineCount: 0)
            w.delegate = stub
            _ = try w.tabs.open(path: path)
            w.cursorLine = 2
            w.cursorCol = 6            // "gamma delta" → column 6 is the `d` of delta
            press("gd", on: w)
            #expect(stub.definitionRequests.count == 1)
            let request = try #require(stub.definitionRequests.first)
            #expect(request.path == path)
            #expect(request.line == 2)
            #expect(request.charUtf16 == 6)
            #expect(w.lastError == nil)
        }
    }
}

import Testing
import Foundation
import SwimCore
@testable import Swim

/// The write-and-quit family through the real editor window: `:wqa`
/// writes every changed tab, a tab that needs the user's word stops the
/// command on that tab, the `!` writes over a changed file without
/// asking — and the family is handed to the application spelled once,
/// from the editor and from any other window alike. The application's
/// half of it (closing the tab, quitting) is the pty matrix's.
@MainActor
struct WriteQuitCommandTests {

    private func contents(_ path: String) throws -> String {
        try String(contentsOfFile: path, encoding: .utf8)
    }

    /// An editor over three clean files — a.txt, b.txt, c.txt — each in
    /// its own tab, the first active.
    private func editorOverThreeFiles(in dir: String, delegate: StubDelegate) throws -> (editor: EditorWindow, paths: [String]) {
        let paths = [dir + "/a.txt", dir + "/b.txt", dir + "/c.txt"]
        try write("one\n", to: paths[0])
        try write("two\n", to: paths[1])
        try write("three\n", to: paths[2])
        let w = makeTestEditor(lineCount: 0)
        w.delegate = delegate
        for path in paths { _ = w.openFile(path) }
        w.showTab(at: 0)
        return (w, paths)
    }

    // MARK: - `:wqa`

    @Test func wqaWritesEveryChangedTabAndNothingElse() throws {
        try withTempDirectory("wqa") { dir in
            let stub = StubDelegate()
            let (w, paths) = try editorOverThreeFiles(in: dir, delegate: stub)
            _ = w.handleKey(.char("x"))                  // a.txt changed
            w.showTab(at: 1)
            _ = w.handleKey(.char("x"))                  // b.txt changed; c.txt stays clean
            let clean = FileStamp.of(paths[2])

            #expect(w.saveAllModified(force: false))

            let a = try contents(paths[0]), b = try contents(paths[1]), c = try contents(paths[2])
            #expect(a == "ne\n")
            #expect(b == "wo\n")
            #expect(c == "three\n")
            #expect(FileStamp.of(paths[2]) == clean, "a clean tab is not touched")
            #expect(!w.tabs.anyModified)
            #expect(stub.saves == 1, "the application hears of the writes once")
        }
    }

    /// vim's E141, `!` or not: a tab with text and no file name cannot
    /// be written, and it stops the command — as the active tab, the
    /// reason on the status line.
    @Test func wqaStopsOnATabWithoutAName() throws {
        try withTempDirectory("wqa") { dir in
            let stub = StubDelegate()
            let w = makeTestEditor(lineCount: 3)
            w.delegate = stub
            _ = w.handleKey(.char("x"))                  // the unnamed tab has changes
            try write("one\n", to: dir + "/a.txt")
            _ = w.openFile(dir + "/a.txt")               // a second tab, the active one
            _ = w.handleKey(.char("x"))                  // a.txt changed

            #expect(w.saveAllModified(force: false) == false)
            #expect(w.tabs.activeIndex == 0, "the tab that stopped the command is the active one")
            #expect(w.lastError == "No file name")
            let a = try contents(dir + "/a.txt")
            #expect(a == "one\n", "the tab after the one that stopped it is not written")
            #expect(w.tabs.anyModified)

            #expect(w.saveAllModified(force: true) == false, "`!` writes over a changed file, not a missing name")
        }
    }

    @Test func wqaStopsOnATabWhoseFileChangedOnDisk() throws {
        try withTempDirectory("wqa") { dir in
            let stub = StubDelegate()
            let (w, paths) = try editorOverThreeFiles(in: dir, delegate: stub)
            _ = w.handleKey(.char("x"))                  // a.txt changed
            w.showTab(at: 1)
            _ = w.handleKey(.char("x"))                  // b.txt changed — the active tab
            try write("OUTSIDE\n", to: paths[0])         // a.txt rewritten behind swim's back

            #expect(w.saveAllModified(force: false) == false)
            #expect(w.tabs.activeIndex == 0, "the tab that needs the word is the active one")
            #expect(w.mode == .command, "the question owns the command line")
            #expect(w.lastError?.hasPrefix("Changed on disk") == true)
            let a = try contents(paths[0]), b = try contents(paths[1])
            #expect(a == "OUTSIDE\n", "nothing was written over the changed file")
            #expect(b == "two\n", "the command stopped there: the next tab is not written yet")
            #expect(w.tabs.anyModified)

            // The word given, the command repeated finishes the job.
            _ = w.handleCommandModeKey(.char("w"))
            #expect(w.saveAllModified(force: false))
            let a2 = try contents(paths[0]), b2 = try contents(paths[1])
            #expect(a2 == "ne\n" && b2 == "wo\n")
            #expect(!w.tabs.anyModified)
        }
    }

    @Test func wqaWithABangWritesEveryChangedTabOverTheDisk() throws {
        try withTempDirectory("wqa") { dir in
            let stub = StubDelegate()
            let (w, paths) = try editorOverThreeFiles(in: dir, delegate: stub)
            _ = w.handleKey(.char("x"))                  // a.txt changed, the active tab
            try write("OUTSIDE\n", to: paths[0])
            w.showTab(at: 1)
            _ = w.handleKey(.char("x"))                  // b.txt changed
            try write("OUTSIDE\n", to: paths[1])

            #expect(w.saveAllModified(force: true))

            let a = try contents(paths[0]), b = try contents(paths[1])
            #expect(a == "ne\n" && b == "wo\n")
            #expect(w.mode != .command, "no question was asked")
            #expect(!w.tabs.anyModified)
        }
    }

    // MARK: - The third reason to stop: a write that fails

    /// A tab whose write fails stops the command the same way: it
    /// becomes the active one, the error names it, the tabs before it
    /// stay written and the ones after it are not touched. Here the
    /// file's directory went unwritable behind swim's back.
    @Test func wqaStopsOnATabWhoseWriteFails() throws {
        try withTempDirectory("wqa") { dir in
            let locked = dir + "/locked"
            let stub = StubDelegate()
            try write("one\n", to: dir + "/a.txt")
            try write("three\n", to: locked + "/c.txt")
            let w = makeTestEditor(lineCount: 0)
            w.delegate = stub
            _ = w.openFile(dir + "/a.txt")
            _ = w.openFile(locked + "/c.txt")
            _ = w.handleKey(.char("x"))                  // c.txt changed
            w.showTab(at: 0)
            _ = w.handleKey(.char("x"))                  // a.txt changed — the active tab
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked) }
            // Root writes anywhere: the refusal under test needs a
            // plain user.
            guard !FileManager.default.isWritableFile(atPath: locked) else { return }

            #expect(w.saveAllModified(force: false) == false)
            #expect(w.tabs.activeIndex == 1, "the tab whose write failed is the active one")
            #expect(w.lastError?.hasPrefix("Error saving") == true)
            let a = try contents(dir + "/a.txt")
            #expect(a == "ne\n", "the tab before it was written")
            #expect(w.tabs.buffers[1].modified, "the failed tab still has its changes")
        }
    }

    // MARK: - The `!` of a single write

    @Test func theBangWritesOverAChangedFileWithoutAsking() throws {
        try withTempDirectory("write") { dir in
            let stub = StubDelegate()
            let (w, paths) = try editorOverThreeFiles(in: dir, delegate: stub)
            _ = w.handleKey(.char("x"))                  // a.txt changed, the active tab
            try write("OUTSIDE\n", to: paths[0])

            #expect(w.write() == false)                  // `:w` asks first
            #expect(w.mode == .command)
            _ = w.handleCommandModeKey(.escape)          // …and the answer may be no
            #expect(w.lastError == "Write aborted")
            let a = try contents(paths[0])
            #expect(a == "OUTSIDE\n")

            #expect(w.write(force: true))                // `:w!`
            #expect(w.mode != .command)
            let a2 = try contents(paths[0])
            #expect(a2 == "ne\n")
            #expect(!w.modified)
        }
    }

    /// The question's `w` answer writes without the guard and tells the
    /// application — a command that stopped at the question goes on
    /// there (`:wq` closes the tab, `:wqa` the rest). Any other answer
    /// writes nothing and tells nothing.
    @Test func theWordsAnswerWritesAndTellsTheApplication() throws {
        try withTempDirectory("confirm") { dir in
            let stub = StubDelegate()
            let (w, paths) = try editorOverThreeFiles(in: dir, delegate: stub)
            try write("OUTSIDE\n", to: paths[0])         // the active tab's file changed on disk

            #expect(w.write() == false)                  // `:w` asks first
            #expect(w.pendingWriteConfirm)
            #expect(stub.writeConfirmAnswers == 0, "nothing written yet")

            _ = w.handleCommandModeKey(.escape)          // aborted: nothing written, nobody told
            #expect(stub.writeConfirmAnswers == 0)
            let outside = try contents(paths[0])
            #expect(outside == "OUTSIDE\n")

            #expect(w.write() == false)                  // asked again
            _ = w.handleCommandModeKey(.char("w"))
            #expect(stub.writeConfirmAnswers == 1, "written, and the application heard")
            let a = try contents(paths[0])
            #expect(a == "one\n")
            #expect(!w.pendingWriteConfirm)
        }
    }

    // MARK: - Who executes what

    /// The editor does not execute the family: it hands it to the
    /// application, spelled once — whatever the user typed.
    @Test func theFamilyIsHandedToTheApplicationSpelledOnce() {
        let stub = StubDelegate()
        let w = makeTestEditor(lineCount: 0)
        w.delegate = stub
        let typed: [(String, WriteQuit)] = [
            ("w", .write(force: false)), ("wq!", .writeQuit(force: true)),
            ("xit", .exit(force: false)), ("bd!", .quit(force: true)),
            ("qal", .quitAll(force: false)), ("wqa", .writeQuitAll(force: false)),
            ("xa!", .writeQuitAll(force: true)),
        ]
        for (text, command) in typed {
            #expect(w.executeCommand(text))
            #expect(stub.editorCommands.last == command, "\"\(text)\"")
        }
        #expect(stub.editorCommands.count == typed.count)

        #expect(w.executeCommand("terminal") && stub.terminalOpens == 1)
        #expect(w.executeCommand("sh") && stub.terminalOpens == 2)
        #expect(w.executeCommand("log") && stub.logOpens == 1)
    }

    /// The commit editor's message is its file: `:w`, `:wq`, `:x`
    /// commit; every other command of the family is every window's.
    @Test func theCommitEditorCommitsOnWriteAndPassesTheRest() {
        let stub = StubDelegate()
        let commit = CommitWindow()
        commit.delegate = stub
        for (n, text) in ["w", "wq", "x", "xit!", "exi"].enumerated() {
            #expect(commit.executeCommand(text))
            #expect(stub.commitRequests == n + 1, "\"\(text)\"")
        }
        #expect(stub.editorCommands.isEmpty, "a write is a commit here")
        #expect(commit.executeCommand("wqa"))
        #expect(stub.editorCommands == [.writeQuitAll(force: false)])
    }

    /// A command nobody knows is said aloud, as vim does (E492) — never
    /// dropped in silence; an empty line says nothing.
    @Test func aCommandNobodyKnowsIsSaidAloud() {
        let stub = StubDelegate()
        let w = makeTestEditor(lineCount: 0)
        w.delegate = stub

        w.enterCommandMode(prefill: "quall")
        #expect(w.handleCommandModeKey(.enter))
        #expect(stub.reported.last == "Not an editor command: quall")
        #expect(w.mode != .command, "the line closed on Enter")

        w.enterCommandMode()
        #expect(w.handleCommandModeKey(.enter))
        #expect(stub.reported.count == 1, "an empty line is no error")
    }

    /// A file's command typed in another window is the editor's, as in
    /// vim — `:e` at the explorer opens the file in the editor's tab,
    /// `:wqa` there is the same command, and what neither knows is said.
    @Test func aFilesCommandTypedInAnotherWindowIsTheEditors() throws {
        try withTempDirectory("route") { dir in
            let stub = StubDelegate()
            let editor = makeTestEditor(lineCount: 0)
            editor.delegate = stub
            stub.editor = editor
            let explorer = FileExplorerWindow()
            explorer.delegate = stub
            try write("one\n", to: dir + "/a.txt")

            #expect(explorer.executeCommand("e \(dir)/a.txt"))
            #expect(PathResolver.real(editor.filePath ?? "") == PathResolver.real(dir + "/a.txt"))
            #expect(explorer.executeCommand("wqa"))
            #expect(stub.editorCommands == [.writeQuitAll(force: false)])

            explorer.enterCommandMode(prefill: "quall")
            #expect(explorer.handleCommandModeKey(.enter))
            #expect(stub.reported.last == "Not an editor command: quall")
        }
    }
}

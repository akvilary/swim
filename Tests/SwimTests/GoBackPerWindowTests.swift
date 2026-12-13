import Foundation
import Testing
@testable import Swim

/// The per-window gb stack: entries snapshot the window's own pre-jump
/// position (named buffers only), gb unwinds LIFO to "No previous
/// position", and separate editor windows never see each other's
/// stacks — the commit window's jumps stay its own.
@MainActor
struct GoBackPerWindowTests {

    /// The named buffer the snapshot requires (scratch buffers record
    /// nothing): `t.txt` with `lineCount` lines, written in `dir`.
    private func makeFileEditor(lineCount: Int, in dir: String, delegate: StubDelegate) throws -> (EditorWindow, String) {
        let path = dir + "/t.txt"
        try (0..<lineCount).map { "line \($0)" }.joined(separator: "\n")
            .write(toFile: path, atomically: true, encoding: .utf8)
        let w = EditorWindow()
        w.width = 80
        w.height = 31
        w.delegate = delegate
        _ = w.editFile(path)
        return (w, path)
    }

    @Test func emptyStackReportsNoPreviousPosition() throws {
        let stub = StubDelegate()
        try withTempDirectory("gb") { dir in
            let (w, path) = try makeFileEditor(lineCount: 100, in: dir, delegate: stub)

            press("gb", on: w)
            #expect(w.lastError == "No previous position")
            #expect(stub.goBackTargets.isEmpty)
        }
    }

    /// :N records, gb unwinds once — the stack does not refill itself
    /// on the way back (the ping-pong hole).
    @Test func colonJumpThenGbUnwindsOnce() throws {
        let stub = StubDelegate()
        try withTempDirectory("gb") { dir in
            let (w, path) = try makeFileEditor(lineCount: 100, in: dir, delegate: stub)

            w.cursorLine = 10
            w.cursorCol = 0
            #expect(w.executeCommand("25") == true)          // snapshot (path, 10, 0), jump
            #expect(w.cursorLine == 24)

            press("gb", on: w)
            #expect(stub.goBackTargets.count == 1)
            #expect(stub.goBackTargets[0].path == path)
            #expect(stub.goBackTargets[0].line == 10)
            #expect(stub.goBackTargets[0].colUtf16 == 0)

            press("gb", on: w)                               // the stack is empty again
            #expect(w.lastError == "No previous position")
            #expect(stub.goBackTargets.count == 1)
        }
    }

    /// LIFO across mixed jump kinds: :N then counted gg unwinds in
    /// reverse order.
    @Test func lifoAcrossJumpKinds() throws {
        let stub = StubDelegate()
        try withTempDirectory("gb") { dir in
            let (w, path) = try makeFileEditor(lineCount: 100, in: dir, delegate: stub)

            w.cursorLine = 5
            #expect(w.executeCommand("25") == true)          // snapshot (5) → line 24
            press("70gg", on: w)                             // snapshot (24) → line 69

            press("gb", on: w)
            #expect(stub.goBackTargets.last?.line == 24)
            press("gb", on: w)
            #expect(stub.goBackTargets.last?.line == 5)
            press("gb", on: w)
            #expect(w.lastError == "No previous position")
        }
    }

    /// The requirement itself: the editor's stack and the commit
    /// window's stack never intersect. The commit editor's buffer is
    /// unnamed — its jumps record nothing, its gb reports empty, and
    /// the main editor's entries stay intact.
    @Test func commitWindowHistoryIsIsolated() throws {
        let stub = StubDelegate()
        try withTempDirectory("gb") { dir in
            let (editor, path) = try makeFileEditor(lineCount: 100, in: dir, delegate: stub)

            let commit = CommitWindow()
            commit.width = 80
            commit.height = 31
            commit.newFile()
            commit.buffer!.insert("alpha\nbeta\ngamma", at: 0)

            // A line jump inside the commit message moves ITS cursor and
            // records nothing (unnamed buffer).
            #expect(commit.executeCommand("2") == true)
            #expect(commit.cursorLine == 1)
            press("gb", on: commit)
            #expect(commit.lastError == "No previous position")
            #expect(stub.goBackTargets.isEmpty)

            // The main editor's own history is untouched by all of that.
            editor.cursorLine = 7
            #expect(editor.executeCommand("25") == true)
            press("gb", on: editor)
            #expect(stub.goBackTargets.count == 1)
            #expect(stub.goBackTargets[0].line == 7)
        }
    }

    /// A RECORDING jump (gd, a search-result Enter — the window's
    /// `recordingJump`) pushes its return point only once the jump
    /// happened. Pinned AT THE STACK CAP, where the earlier "record,
    /// then take back" shape did not hold: with a full stack a refused
    /// jump neither adds an entry nor evicts the oldest.
    @Test func aRefusedRecordingJumpLeavesAFullStackExactlyAsItWas() throws {
        let stub = StubDelegate()
        try withTempDirectory("gb") { dir in
            let (w, path) = try makeFileEditor(lineCount: 100, in: dir, delegate: stub)

            for line in 0..<50 { w.cursorLine = line; w.recordJumpPosition() }
            // Refused three times in a row: idempotent.
            for _ in 0..<3 { #expect(w.recordingJump({ false }) == false) }

            for _ in 0..<50 { press("gb", on: w) }
            #expect(stub.goBackTargets.map(\.line) == Array((0..<50).reversed()),
                    "all fifty, the oldest last — nothing taken, nothing added")
            #expect(stub.goBackTargets.allSatisfy { $0.path == path })
            press("gb", on: w)
            #expect(w.lastError == "No previous position")
        }
    }

    /// The other half: a jump that happened pushes the position BEFORE
    /// it (not wherever the cursor landed), and at the cap that push
    /// evicts the OLDEST entry — exactly one, as every push does.
    @Test func aRecordingJumpPushesTheOriginAndEvictsTheOldestAtTheCap() throws {
        let stub = StubDelegate()
        try withTempDirectory("gb") { dir in
            let (w, path) = try makeFileEditor(lineCount: 100, in: dir, delegate: stub)

            for line in 0..<50 { w.cursorLine = line; w.recordJumpPosition() }
            w.cursorLine = 77
            #expect(w.recordingJump({ w.cursorLine = 90; return true }))
            #expect(w.cursorLine == 90)

            for _ in 0..<50 { press("gb", on: w) }
            #expect(stub.goBackTargets.map(\.line) == [77] + Array((1..<50).reversed()),
                    "the origin first; line 0 — the oldest — evicted by the 51st push")
        }
    }

    /// An untitled buffer has no position to record: a recording jump
    /// FROM `[No Name]` happens and pushes nothing.
    @Test func aRecordingJumpFromAnUntitledBufferPushesNothing() {
        let stub = StubDelegate()
        let fresh = makeTestEditor(lineCount: 0)
        fresh.delegate = stub
        #expect(fresh.recordingJump({ true }))
        press("gb", on: fresh)
        #expect(fresh.lastError == "No previous position")
        #expect(stub.goBackTargets.isEmpty)
    }
}

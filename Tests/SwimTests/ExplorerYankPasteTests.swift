import Foundation
import Testing
@testable import Swim

/// The explorer's y/p through the real window over a temp tree:
/// yank captures the selection, paste copies it into the selected
/// directory (next to a selected file) with Finder-style name dedup —
/// a repeated paste is the duplicate workflow; a directory refuses to
/// be pasted into itself; the register survives navigation. Paste is the
/// window's action (its rescan waits on git): each test waits for it.
@MainActor
struct ExplorerYankPasteTests {
    init() {
        // May write into git's stdin: a listing asks `check-ignore` (GlibcOrDarwin.ignoreSIGPIPE).
        GlibcOrDarwin.ignoreSIGPIPE()
    }


    /// Presses the key and waits for the action it starts to land.
    private func paste(_ w: FileExplorerWindow) async {
        _ = w.handleKey(.char("p"))
        await waitUntil(w) { !$0.isActing }
    }

    /// A temp tree: sub/b.txt (directories partition first — the rows
    /// are [sub, a.txt], the initial selection is `sub`).
    private func makeExplorer(delegate: StubDelegate, in directory: String) async throws -> FileExplorerWindow {
        let dir = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(
            atPath: dir.appendingPathComponent("sub").path, withIntermediateDirectories: true)
        try "one".write(toFile: dir.appendingPathComponent("a.txt").path,
                        atomically: true, encoding: .utf8)
        try "two".write(toFile: dir.appendingPathComponent("sub/b.txt").path,
                        atomically: true, encoding: .utf8)
        let w = FileExplorerWindow()
        w.git = GitManager(workingDirectory: dir.path)   // the listing's `check-ignore`
        w.width = 60
        w.height = 20
        w.delegate = delegate
        await w.loadDirectory(dir.path)
        return w
    }

    @Test func yankThenPasteNextToFileDedups() async throws {
        let stub = StubDelegate()
        try await withTempDirectory("yank") { dir in
            let w = try await makeExplorer(delegate: stub, in: dir)

            press("j", on: w)                       // sub → a.txt
            press("y", on: w)                       // yank a.txt
            #expect(stub.reported.last?.hasPrefix("Yanked ./") == true)

            await paste(w)                          // next to a.txt
            let copy1 = dir + "/a copy.txt"
            #expect(FileManager.default.fileExists(atPath: copy1))
            #expect(stub.worktreeChanges == 1)

            await paste(w)                          // the duplicate workflow
            #expect(FileManager.default.fileExists(atPath: dir + "/a copy 2.txt"))
            #expect(stub.worktreeChanges == 2)
        }
    }

    @Test func pasteIntoSelectedDirectory() async throws {
        let stub = StubDelegate()
        try await withTempDirectory("yank") { dir in
            let w = try await makeExplorer(delegate: stub, in: dir)

            press("j", on: w)
            press("y", on: w)                       // yank a.txt
            press("k", on: w)                       // back to sub — the register survives navigation
            await paste(w)                          // INTO sub
            #expect(FileManager.default.fileExists(atPath: dir + "/sub/a.txt"))
        }
    }

    @Test func directoryIntoItselfIsRefused() async throws {
        let stub = StubDelegate()
        try await withTempDirectory("yank") { dir in
            let w = try await makeExplorer(delegate: stub, in: dir)

            press("y", on: w)                       // the selection is sub itself
            await paste(w)                          // pasting sub into sub
            #expect(stub.reported.last == "paste: destination inside the yanked directory")
            #expect(!FileManager.default.fileExists(atPath: dir + "/sub/sub"))
        }
    }

    @Test func yankNothingOrPasteNothing() async throws {
        let stub = StubDelegate()
        try await withTempDirectory("yank") { dir in
            let w = try await makeExplorer(delegate: stub, in: dir)

            await paste(w)                          // no yank yet
            #expect(stub.reported.last == "paste: nothing yanked — press y")

            press("j", on: w)
            press("y", on: w)
            try FileManager.default.removeItem(atPath: dir + "/a.txt")  // the source vanished
            await paste(w)
            #expect(stub.reported.last == "paste: not found")
        }
    }
}

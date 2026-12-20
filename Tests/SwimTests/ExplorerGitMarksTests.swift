import Foundation
import Testing
import SwimCore
@testable import Swim

/// The git coloring of the explorer's cells: a directory's name wears
/// the strongest class of what changed below it — the mark the
/// decorations fold up the directories — so a collapsed, never-listed
/// directory points at its change from the root. Through the real
/// window over a temp tree; the marks are built the way the decorations
/// build them (`GitChangeClass.foldedIntoDirectories` over a changed
/// file) and handed in by hand — no git on the window: without it a
/// listing starts no process — and the colors are read from the cells.
/// The search results tree is the counterparty: it colors files alone.
@MainActor
@Suite struct ExplorerGitMarksTests {

    /// sub/deep.txt and an empty zed/ beside a.txt — the rows are
    /// [sub, zed, a.txt], `sub` selected. The geometry goes through
    /// `resize`: it is what allocates the cell buffer the colors are
    /// read from.
    private func makeExplorer(in directory: String) async throws -> FileExplorerWindow {
        let dir = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(
            atPath: dir.appendingPathComponent("sub").path, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            atPath: dir.appendingPathComponent("zed").path, withIntermediateDirectories: true)
        try "one".write(toFile: dir.appendingPathComponent("a.txt").path,
                        atomically: true, encoding: .utf8)
        try "two".write(toFile: dir.appendingPathComponent("sub/deep.txt").path,
                        atomically: true, encoding: .utf8)
        let w = FileExplorerWindow()
        w.resize(x: 0, y: 0, width: 60, height: 20)
        await w.loadDirectory(dir.path)
        return w
    }

    /// The marks the decorations deliver for one changed file: its own
    /// class, and every directory below the root on its way down — the
    /// fold `GitDecorations.read` itself runs.
    private func marks(in dir: String, file: String, _ cls: GitChangeClass) -> [String: GitChangeClass] {
        GitChangeClass.foldedIntoDirectories([dir + "/" + file: cls], below: dir)
    }

    /// The column where `name` starts on a screen row — found by its
    /// characters, never at an assumed column: the icon's width is the
    /// icon set's.
    private func nameColumn<W: Window>(_ w: W, row: Int, _ name: String) -> Int? {
        let cells = (0..<w.width).map { w.getCell(row, $0) }
        let wanted = Array(name)
        guard cells.count >= wanted.count else { return nil }
        for start in 0...(cells.count - wanted.count) {
            if zip(cells[start...], wanted).allSatisfy({ $0.char == $1 }) {
                return start
            }
        }
        return nil
    }

    @Test func aCollapsedDirectoryWearsTheChangeBelowIt() async throws {
        try await withTempDirectory("marks") { dir in
            let w = try await makeExplorer(in: dir)

            // Unmarked: a directory is blue and bold.
            w.update()
            let clean = try #require(nameColumn(w, row: 1, "sub"))
            #expect(w.getCell(1, clean).fg == Theme.blue && w.getCell(1, clean).bold)

            // A change two levels down, in a directory never listed:
            // the collapsed `sub` shows it, the empty `zed` stays blue.
            w.setGitMarks(marks(in: dir, file: "sub/deep.txt", .unstaged))
            w.update()
            let sub = try #require(nameColumn(w, row: 1, "sub"))
            #expect(w.getCell(1, sub).fg == Theme.unstagedColor && w.getCell(1, sub).bold)
            let zed = try #require(nameColumn(w, row: 2, "zed"))
            #expect(w.getCell(2, zed).fg == Theme.blue)
        }
    }

    @Test func everyClassColorsItsDirectoryTheIconStaysBlue() async throws {
        try await withTempDirectory("marks") { dir in
            let w = try await makeExplorer(in: dir)
            let palette: [(GitChangeClass, Color)] = [
                (.added, Theme.green),
                (.staged, Theme.stagedColor),
                (.unstaged, Theme.unstagedColor),
            ]
            for (cls, color) in palette {
                w.setGitMarks(marks(in: dir, file: "sub/deep.txt", cls))
                w.update()

                let column = try #require(nameColumn(w, row: 1, "sub"))
                #expect(w.getCell(1, column).fg == color, "\(cls) on the directory's name")
                // The icon keeps the directory's color: the cell before
                // the name is the icon's trailing space, in `iconFg`.
                #expect(w.getCell(1, column - 1).fg == Theme.blue, "\(cls): the icon")
            }
        }
    }

    @Test func theMarkWinsOverTheSelectionColor() async throws {
        try await withTempDirectory("marks") { dir in
            let w = try await makeExplorer(in: dir)
            w.setGitMarks(marks(in: dir, file: "sub/deep.txt", .unstaged))
            w.update()

            // `sub` is the selected row: the background says so, the
            // name says what changed below it.
            let column = try #require(nameColumn(w, row: 1, "sub"))
            #expect(w.getCell(1, column).bg == Theme.bgHighlight)
            #expect(w.getCell(1, column).fg == Theme.unstagedColor)
        }
    }

    @Test func anExpandedDirectoryKeepsItsMarkAndItsFileWearsItsOwn() async throws {
        try await withTempDirectory("marks") { dir in
            let w = try await makeExplorer(in: dir)
            w.setGitMarks(marks(in: dir, file: "sub/deep.txt", .unstaged))

            _ = w.handleKey(.char("l"))     // `sub` loads and expands, the selection descends
            await waitUntil(w) { !$0.isActing }
            w.update()

            let sub = try #require(nameColumn(w, row: 1, "sub"))
            let deep = try #require(nameColumn(w, row: 2, "deep.txt"))
            #expect(w.getCell(1, sub).fg == Theme.unstagedColor, "the parent keeps its mark")
            #expect(w.getCell(2, deep).fg == Theme.unstagedColor, "the file wears its own class")
        }
    }

    @Test func theSearchTreeColorsFilesAlone() throws {
        try withTempDirectory("marks") { dir in
            let results = [SearchResult(filePath: dir + "/sub/deep.txt", lineNumber: 1,
                                         lineContent: "two", matchStart: 0, matchLength: 3)]
            let w = SearchResultsWindow()
            w.resize(x: 0, y: 0, width: 60, height: 20)
            let root = try #require(SearchTree.build(results: results, root: dir))
            w.treeList.root = root
            let sub = try #require(root.children.first { $0.name == "sub" })
            w.treeList.expand(sub)
            // The marks carry `sub`'s folded class — the decorations
            // hand it over like any other; this tree gives none of it
            // to a directory.
            w.setGitMarks(marks(in: dir, file: "sub/deep.txt", .added))
            w.update()

            let directory = try #require(nameColumn(w, row: 0, "sub"))
            #expect(w.getCell(0, directory).fg == Theme.blue, "a directory is never git-colored here")
            let file = try #require(nameColumn(w, row: 1, "deep.txt"))
            #expect(w.getCell(1, file).fg == Theme.green)
        }
    }
}

import Foundation
import Testing
import SwimCore
@testable import Swim

/// The search space's full-width header bar — the passive mirror of
/// SearchResultsWindow's input/plate state — through the real
/// windows, headless (the BranchNameInputTests idiom; geometry via
/// `resize()` — update() draws into the cell buffer, which direct
/// width/height assignment leaves empty). Pins: the mirrored input
/// row (both prompt shapes), the phase hint row, the three menu
/// plate states, the caret matrix (the bar is the space's ONLY
/// caret while input runs), the mirror's liveness (no cache), the
/// full-width scrolling wiring, the base `drawPlateRow` painter (the
/// drawHeader delegation's byte-equivalence), the source-side body
/// gates the bar makes load-bearing, and the static layout itself
/// (LayoutManager's search branch).
struct SearchBarWindowTests {

    private func makePair(width: Int = 60) -> (bar: SearchBarWindow, source: SearchResultsWindow) {
        let source = SearchResultsWindow()
        source.resize(x: 0, y: 2, width: 30, height: 10)
        let bar = SearchBarWindow()
        bar.source = source
        bar.resize(x: 0, y: 0, width: width, height: 2)
        return (bar, source)
    }

    private func makeDir(files: [String: String] = [:]) throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("swim-bar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(atPath: dir.path, withIntermediateDirectories: true)
        for (name, content) in files {
            try content.write(toFile: dir.path + "/" + name, atomically: true, encoding: .utf8)
        }
        return dir.path
    }

    @discardableResult
    private func waitUntil(
        _ w: SearchResultsWindow, timeout: TimeInterval = 5,
        _ condition: (SearchResultsWindow) -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            w.poll()
            if condition(w) { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return false
    }

    // MARK: - The mirrored input row

    @Test func barMirrorsTheAdvancedPromptAndInput() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (bar, source) = makePair()
        source.prepareInput(workingDirectory: dir, advanced: true)
        press("foo", on: source)

        bar.update()
        // " Advanced search: " — 18 cells; the text starts at col 18.
        #expect(bar.getCell(0, 1).char == "A")
        #expect(bar.getCell(0, 10).char == "s")      // "search"
        #expect(bar.getCell(0, 18).char == "f")
        #expect(bar.getCell(0, 20).char == "o")
        #expect(bar.getCell(0, 18).bg == Theme.bgHighlight)
    }

    @Test func plainInputKeepsTheSearchPrompt() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (bar, source) = makePair()
        source.prepareInput(workingDirectory: dir, advanced: false)
        press("foo", on: source)

        bar.update()
        // The plain query keeps " Search: " — 9 cells.
        #expect(bar.getCell(0, 1).char == "S")
        #expect(bar.getCell(0, 9).char == "f")
        #expect(bar.getCell(0, 11).char == "o")
    }

    @Test func hintRowFollowsThePhase() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (bar, source) = makePair()
        source.prepareInput(workingDirectory: dir, advanced: true)
        press("foo", on: source)

        // Phase 1 — the query — carries no hint (the search box
        // explains itself): row 1 stays undrawn (the clear()'s base
        // background, not the plate's).
        bar.update()
        #expect(bar.getCell(1, 0).bg == Theme.bgDark)

        _ = source.handleKey(.enter)                 // → extensions
        bar.update()
        #expect(bar.getCell(1, 1).char == "(")
        #expect(bar.getCell(1, 0).bg == Theme.bgHighlight)

        _ = source.handleKey(.enter)                 // → case
        bar.update()
        #expect(bar.getCell(1, 2).char == "n")       // "(n or empty: insensitive)"
    }

    // MARK: - The mirrored plate

    @Test func menuPlateMirrorsQueryAndCount() throws {
        let dir = try makeDir(files: ["a.swift": "let foo = 1\n"])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (bar, source) = makePair()
        source.prepareInput(workingDirectory: dir, advanced: false)
        press("foo", on: source)
        _ = source.handleKey(.enter)
        waitUntil(source) { !$0.isSearching }

        bar.update()
        // Row 0: ` Search "foo" [insensitive] ` — the case flag is
        // ALWAYS named; the extension filter only when one was asked.
        #expect(bar.getCell(0, 1).char == "S")
        #expect(bar.getCell(0, 9).char == "f")
        #expect(bar.getCell(0, 14).char == "[")
        #expect(bar.getCell(0, 15).char == "i")
        // Row 1: ` 1 matches (i/a: search/advanced) `.
        #expect(bar.getCell(1, 1).char == "1")
        #expect(bar.getCell(1, 2).char == " ")
        #expect(bar.getCell(1, 12).char == "i")

        // The sensitive variant names its flag: the wizard's `y`.
        press("a", on: source)
        press("foo", on: source)
        _ = source.handleKey(.enter)                 // → extensions
        _ = source.handleKey(.enter)                 // empty = all
        press("y", on: source)
        _ = source.handleKey(.enter)                 // submit, sensitive
        waitUntil(source) { !$0.isSearching }
        bar.update()
        #expect(bar.getCell(0, 14).char == "[")
        #expect(bar.getCell(0, 15).char == "s")
    }

    @Test func scanningPlateShowsTheSpinner() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (bar, source) = makePair()
        source.prepareInput(workingDirectory: dir, advanced: false)
        press("foo", on: source)
        _ = source.handleKey(.enter)
        #expect(source.isSearching)

        bar.update()
        // Row 1: ` <glyph> scanning ` — the braille frame is a
        // non-space cell at col 1.
        #expect(bar.getCell(1, 1).char != " ")
        #expect(bar.getCell(1, 3).char == "s")
    }

    @Test func neverSearchedMenuShowsKeysOnly() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (bar, source) = makePair()
        source.prepareInput(workingDirectory: dir, advanced: false)
        _ = source.handleKey(.escape)                // → the empty menu view

        bar.update()
        // Row 0: ` Search `; row 1: ` (i/a: search/advanced) ` —
        // no count (a count would lie that a search had run).
        #expect(bar.getCell(0, 1).char == "S")
        #expect(bar.getCell(1, 1).char == "(")
        #expect(bar.getCell(1, 2).char == "i")
        #expect(bar.getCell(1, 4).char == "a")
    }

    @Test func mirrorIsLive() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (bar, source) = makePair()
        source.prepareInput(workingDirectory: dir, advanced: false)
        press("foo", on: source)
        bar.update()
        let before = bar.getCell(0, 9)

        press("d", on: source)                       // "food"
        bar.update()
        #expect(bar.getCell(0, 12).char == "d")
        #expect(before.char == "f")                  // the earlier frame's cell — sanity
    }

    @Test func fullWidthScrollingWiring() throws {
        // A query longer than the source's OLD 30-column capacity
        // scrolls at the BAR's width — the InputLine window is
        // computed against the bar's rect (60 cells: capacity
        // 60 - 18 - 2 = 40).
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (bar, source) = makePair()
        source.prepareInput(workingDirectory: dir, advanced: true)
        press(String(repeating: "x", count: 50) + "Y", on: source)   // 51 chars

        bar.update()
        // The resting window shows the TAIL: 40 cells, ending at the
        // "Y"; the first visible x sits at the prompt's end.
        #expect(bar.getCell(0, 18).char == "x")
        #expect(bar.getCell(0, 57).char == "Y")
        // The caret rides the tail's end.
        bar.visible = true
        source.visible = true
        source.focused = true
        #expect(bar.cursorRenderInfo()?.col == 58)
    }

    // MARK: - The caret matrix

    @Test func caretMatrix() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (bar, source) = makePair()
        source.prepareInput(workingDirectory: dir, advanced: true)
        press("foo", on: source)
        bar.visible = true
        source.visible = true
        source.focused = true

        // The bar owns the caret, at its full width: 18 + 3.
        let caret = bar.cursorRenderInfo()
        #expect(caret?.row == 0)
        #expect(caret?.col == 21)

        // The source's own override is GONE — exactly one caret in
        // the pair while input runs.
        #expect(source.cursorRenderInfo() == nil)

        // Menu mode — no typing surface.
        _ = source.handleKey(.enter)                 // phase 2 — still insert
        #expect(bar.cursorRenderInfo()?.row == 0)
        source.focused = false
        #expect(bar.cursorRenderInfo() == nil)       // the mirror guards the source's focus
        source.focused = true
        bar.visible = false
        #expect(bar.cursorRenderInfo() == nil)       // ... and its own
        bar.visible = true
    }

    // MARK: - The base painter

    @Test func drawPlateRowPainter() {
        let w = Window(x: 0, y: 0, width: 30, height: 5)
        w.drawPlateRow(" Hello ", row: 1, fg: Theme.fg)
        #expect(w.getCell(1, 1).char == "H")
        #expect(w.getCell(1, 5).char == "o")
        #expect(w.getCell(1, 1).bold)
        // The tail fills with the plate background from one past the
        // text — a stray dark cell after the last character is the
        // bug this painter exists to prevent.
        #expect(w.getCell(1, 7).char == " ")
        #expect(w.getCell(1, 7).bg == Theme.bgHighlight)
        #expect(w.getCell(1, 29).bg == Theme.bgHighlight)

        // Truncation at the window edge.
        w.drawPlateRow(String(repeating: "ab", count: 20), row: 2, fg: Theme.fg)
        #expect(w.getCell(2, 29).char == "b")

        // drawHeader delegates at row 0 — byte-equivalent.
        w.drawHeader(" Hi ", fg: Theme.fg)
        #expect(w.getCell(0, 1).char == "H")
        #expect(w.getCell(0, 2).char == "i")
        #expect(w.getCell(0, 3).char == " ")
        #expect(w.getCell(0, 29).bg == Theme.bgHighlight)
    }

    // MARK: - The source-side body gates (the bar makes them load-bearing)

    @Test func sourceBodyGatesHold() throws {
        let dir = try makeDir(files: ["a.swift": "let foo = 1\n", "b.md": "foo\n"])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (bar, source) = makePair()
        source.prepareInput(workingDirectory: dir, advanced: false)
        press("foo", on: source)
        _ = source.handleKey(.enter)
        waitUntil(source) { !$0.isSearching }
        #expect(source.hasSessionState)

        // Menu: the tree occupies row 0 — the plate rows are GONE
        // from this window (they live in the bar). A tree row's col 0
        // is the indent margin, col 1 the icon.
        source.update()
        #expect(source.getCell(0, 1).char != " ")
        #expect(source.getCell(1, 1).char != " ")

        // Insert: the tree hides (nothing to browse while typing).
        press("i", on: source)
        source.update()
        #expect(source.getCell(0, 0).char == " ")
        #expect(source.getCell(0, 0).bg == Theme.bgDark)
        // ...while the bar keeps showing the input.
        bar.update()
        #expect(bar.getCell(0, 1).char == "S")

        // The restore-time refresh hides the STALE tree until the
        // fresh one lands (the plate keeps its count through the
        // gap).
        try "bar baz\n".write(toFile: dir + "/a.swift", atomically: true, encoding: .utf8)
        source.reopen(workingDirectory: dir, prefillQuery: nil)
        #expect(source.mode == .menu)
        #expect(source.isRefreshing)
        source.update()
        #expect(source.getCell(0, 0).char == " ")
        // The refresh landing reveals the fresh tree (b.md still
        // matches).
        waitUntil(source) { !$0.isRefreshing }
        source.update()
        #expect(source.getCell(0, 1).char != " ")

        // The insert ∧ isRefreshing combo: `a` re-enters the wizard
        // while a refresh is armed — BOTH gates hold (blank body,
        // the bar owns the input).
        try "qux\n".write(toFile: dir + "/b.md", atomically: true, encoding: .utf8)
        source.reopen(workingDirectory: dir, prefillQuery: nil)
        #expect(source.isRefreshing)
        press("a", on: source)
        #expect(source.mode == .insert)
        source.update()
        #expect(source.getCell(0, 0).char == " ")
        bar.update()
        #expect(bar.getCell(0, 1).char == "A")       // " Advanced search: "
        waitUntil(source) { !$0.isRefreshing }
        source.update()
        #expect(source.getCell(0, 0).char == " ")     // still insert — still hidden
    }

    // MARK: - The static layout

    @Test func searchLayoutPinsTheStaticHeader() {
        let layout = LayoutManager.calculate(
            terminalWidth: 100, terminalHeight: 30, space: "search",
            showExplorer: false, showEditor: false, showGit: false,
            showCommand: false, showTerminal: false)
        // The full-width bar owns rows 0-1 in BOTH modes; the split
        // below never moves.
        #expect(layout.searchBar == WindowLayout(x: 0, y: 0, width: 100, height: 2))
        #expect(layout.searchResults == WindowLayout(x: 0, y: 2, width: 33, height: 27))
        #expect(layout.preview == WindowLayout(x: 33, y: 2, width: 67, height: 27))
        #expect(layout.status == WindowLayout(x: 0, y: 29, width: 100, height: 1))

        // Both half-screen variants keep the bar at the top — only
        // the split's boundary moves.
        let half = LayoutManager.calculate(
            terminalWidth: 100, terminalHeight: 30, space: "search",
            showExplorer: false, showEditor: false, showGit: false,
            showCommand: false, showTerminal: false, halfScreen: .searchResults)
        #expect(half.searchBar == WindowLayout(x: 0, y: 0, width: 100, height: 2))
        #expect(half.searchResults.width == 50)

        // The minimum height: the bar (2) + the tree zone (2) + the
        // status row (1).
        let tiny = LayoutManager.calculate(
            terminalWidth: 60, terminalHeight: 5, space: "search",
            showExplorer: false, showEditor: false, showGit: false,
            showCommand: false, showTerminal: false)
        #expect(tiny.searchBar == WindowLayout(x: 0, y: 0, width: 60, height: 2))
        #expect(tiny.searchResults == WindowLayout(x: 0, y: 2, width: 30, height: 2))
        #expect(tiny.preview == WindowLayout(x: 30, y: 2, width: 30, height: 2))

        // Outside the search space the bar is zero — squeezed out,
        // not updated, not rendered.
        let editorLayout = LayoutManager.calculate(
            terminalWidth: 100, terminalHeight: 30, space: "editor",
            showExplorer: true, showEditor: true, showGit: false,
            showCommand: false, showTerminal: false, showTabBar: true)
        #expect(editorLayout.searchBar == WindowLayout(x: 0, y: 0, width: 0, height: 0))
    }
}

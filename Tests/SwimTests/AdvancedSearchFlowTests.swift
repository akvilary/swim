import Foundation
import Testing
import SwimCore
@testable import Swim

/// The advanced search wizard and the amended Esc law through the
/// REAL SearchResultsWindow (headless — the BranchNameInputTests
/// idiom: geometry set by hand, no delegate — every delegate call in
/// the window is optional-chained; update() is never called, only
/// the key dispatch and the poll loop). The scan itself runs on a
/// real BackgroundTask thread over a temp directory — the same
/// consumption path the app's run loop drives.
struct AdvancedSearchFlowTests {

    /// A temp dir the scans enumerate (an empty one for the state
    /// tests — a scan of nothing lands instantly and touches no
    /// window state beyond the session flags).
    private func makeDir(files: [String: String] = [:]) throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("swim-search-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(atPath: dir.path, withIntermediateDirectories: true)
        for (name, content) in files {
            try content.write(toFile: dir.path + "/" + name, atomically: true, encoding: .utf8)
        }
        return dir.path
    }

    private func makeWindow(dir: String, advanced: Bool) -> SearchResultsWindow {
        let w = SearchResultsWindow()
        w.width = 60
        w.height = 20
        w.prepareInput(workingDirectory: dir, advanced: advanced)
        return w
    }

    /// Polls the window's background tasks until the condition holds
    /// (the app's run loop polls the same way). False on timeout —
    /// the caller's own assertion then fails, not a hang.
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

    // MARK: - The wizard's phases

    @Test func wizardAdvancesAndSubmits() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let w = makeWindow(dir: dir, advanced: true)

        press("foo", on: w)
        _ = w.handleKey(.enter)
        #expect(w.mode == .insert)
        #expect(w.inputPhase == .fileExtension)
        #expect(w.inputBuffer == "")

        press("swift,md", on: w)
        _ = w.handleKey(.enter)
        #expect(w.inputPhase == .caseSensitive)
        #expect(w.inputBuffer == "")

        press("y", on: w)
        _ = w.handleKey(.enter)
        // Only the LAST answer's Enter submits — mode flips, the spec
        // is exactly what was asked.
        #expect(w.mode == .menu)
        #expect(w.inputPhase == nil)
        #expect(w.lastSpec == SearchSpec(query: "foo", fileExtensions: ["swift", "md"], caseSensitive: true))
    }

    @Test func wizardDefaultsOnEmptyAnswers() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let w = makeWindow(dir: dir, advanced: true)

        press("foo", on: w)
        _ = w.handleKey(.enter)                  // query → extensions
        _ = w.handleKey(.enter)                  // empty = all extensions
        _ = w.handleKey(.enter)                  // empty = insensitive → submit
        #expect(w.lastSpec == SearchSpec(query: "foo"))
    }

    @Test func emptyQueryKeepsTheFirstPhase() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let w = makeWindow(dir: dir, advanced: true)

        _ = w.handleKey(.enter)                  // nothing typed
        #expect(w.inputPhase == .query)
        #expect(w.mode == .insert)
        #expect(w.lastSpec.query == "")
    }

    @Test func caseAnswerParsing() throws {
        // The first character of the trimmed buffer, LATIN y/Y only:
        // multi-char yes-answers read as yes; the Cyrillic
        // homoglyph and everything else read as no, the default.
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let cases: [(String, Bool)] = [
            ("y", true), ("Y", true), ("yes", true), (" yy ", true),
            ("", false), ("n", false), ("no", false),
            ("у", false), ("да", false),
        ]
        for (answer, expected) in cases {
            let w = makeWindow(dir: dir, advanced: true)
            press("foo", on: w)
            _ = w.handleKey(.enter)
            _ = w.handleKey(.enter)
            press(answer, on: w)
            _ = w.handleKey(.enter)
            #expect(w.lastSpec.caseSensitive == expected, "answer \(answer)")
        }
    }

    @Test func backspaceOnEmptyIsANoOpNotAStepBack() throws {
        // The wizard is strictly forward: applyLineEdit reports a
        // no-op backspace as .textChanged (an edit key is an edit
        // key), but the buffer stays empty and the phase does not
        // move — the assertion is the buffer's INVARIANCE, not the
        // outcome enum.
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let w = makeWindow(dir: dir, advanced: true)

        press("foo", on: w)
        _ = w.handleKey(.enter)
        #expect(w.inputPhase == .fileExtension)
        _ = w.handleKey(.backspace)
        #expect(w.inputBuffer == "")
        #expect(w.inputCursorPos == 0)
        #expect(w.inputPhase == .fileExtension)
    }

    // MARK: - Esc: the amended law (ADR 0003)

    @Test func escFromTheFirstOpenLandsInTheMenuView() throws {
        // The uniform law: Esc from the input NEVER closes — the
        // session's first open (nothing behind the input) lands in
        // the EMPTY menu view instead. The window stays open; a
        // second Esc (menu mode) would close it.
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let w = makeWindow(dir: dir, advanced: true)
        let consumed = w.handleKey(.escape)
        #expect(consumed)
        #expect(w.mode == .menu)
        #expect(w.inputPhase == nil)
    }

    @Test func firstOpenEscThenAEntersTheWizard() throws {
        // The Ghostty path: the terminal claims Ctrl+Shift+F for
        // itself, so the wizard is reached by key — the plain first
        // open (Ctrl+F lands in the query input), Esc to the menu,
        // `a` into the wizard. The first open's input is no dead
        // end.
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let w = makeWindow(dir: dir, advanced: false)
        #expect(w.handleKey(.escape))
        #expect(w.mode == .menu)
        press("a", on: w)
        #expect(w.mode == .insert)
        #expect(w.inputPhase == .query)
        #expect(w.inputBuffer == "")
    }

    @Test func escCancelsTheWizardToTheMenuView() throws {
        let dir = try makeDir(files: ["a.swift": "let foo = 1\n"])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let w = makeWindow(dir: dir, advanced: false)
        press("foo", on: w)
        _ = w.handleKey(.enter)
        waitUntil(w) { !$0.isSearching }
        #expect(w.hasSessionState)

        // Mid-wizard Esc cancels: the menu view returns through the
        // same restore path reopen uses — the old tree stays.
        press("a", on: w)
        #expect(w.mode == .insert)
        #expect(w.inputPhase == .query)
        let consumed = w.handleKey(.escape)
        #expect(consumed)
        #expect(w.mode == .menu)
        #expect(w.inputPhase == nil)
        #expect(!w.results.isEmpty)
    }

    @Test func escCancelsThePlainInputToTheMenuView() throws {
        // The rule covers BOTH input shapes: plain `i` + Esc returns
        // to the tree instead of closing the window (the deliberate
        // amendment — the picker's and the log's insert philosophy).
        let dir = try makeDir(files: ["a.swift": "let foo = 1\n"])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let w = makeWindow(dir: dir, advanced: false)
        press("foo", on: w)
        _ = w.handleKey(.enter)
        waitUntil(w) { !$0.isSearching }

        press("i", on: w)
        #expect(w.mode == .insert)
        #expect(w.inputPhase == nil)
        #expect(w.handleKey(.escape))
        #expect(w.mode == .menu)
    }

    // MARK: - The menu keys

    @Test func menuAEntersTheWizard() throws {
        let dir = try makeDir(files: ["a.swift": "let foo = 1\n"])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let w = makeWindow(dir: dir, advanced: false)
        press("foo", on: w)
        _ = w.handleKey(.enter)
        waitUntil(w) { !$0.isSearching }
        #expect(w.mode == .menu)

        press("a", on: w)
        #expect(w.mode == .insert)
        #expect(w.inputPhase == .query)
        #expect(w.inputBuffer == "")
    }

    // MARK: - The plain flow is unchanged

    @Test func plainInputRunsTheSearchImmediately() throws {
        // The plain query keeps its historical behavior: Enter runs
        // the search at once, the spec the plain default.
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let w = makeWindow(dir: dir, advanced: false)
        press("foo", on: w)
        _ = w.handleKey(.enter)
        #expect(w.mode == .menu)
        #expect(w.lastSpec == SearchSpec(query: "foo"))
    }

    @Test func prefillRunsThePlainDefaultSpec() throws {
        // reopen's editor-query prefill — the second plain call site
        // — builds the same default spec.
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let w = SearchResultsWindow()
        w.width = 60
        w.height = 20
        w.reopen(workingDirectory: dir, prefillQuery: "foo")
        #expect(w.lastSpec == SearchSpec(query: "foo"))
        waitUntil(w) { !$0.isSearching }
    }

    // MARK: - End to end: the spec actually reaches the match

    @Test func filterAndCaseReachTheScan() throws {
        let dir = try makeDir(files: [
            "a.swift": "let foo = 1\n",
            "b.md": "# FOO\n",
            "c.txt": "foo bar\n",
        ])
        defer { try? FileManager.default.removeItem(atPath: dir) }

        // Case-sensitive over swift,md: only a.swift's exact "foo".
        let sensitive = makeWindow(dir: dir, advanced: true)
        press("foo", on: sensitive)
        _ = sensitive.handleKey(.enter)
        press("swift,md", on: sensitive)
        _ = sensitive.handleKey(.enter)
        press("y", on: sensitive)
        _ = sensitive.handleKey(.enter)
        waitUntil(sensitive) { !$0.isSearching }
        #expect(Set(sensitive.results.map { $0.filePath }) == [dir + "/a.swift"])

        // The same filter, insensitive: b.md's "FOO" joins.
        let insensitive = makeWindow(dir: dir, advanced: true)
        press("foo", on: insensitive)
        _ = insensitive.handleKey(.enter)
        press("swift,md", on: insensitive)
        _ = insensitive.handleKey(.enter)
        _ = insensitive.handleKey(.enter)          // empty = insensitive
        waitUntil(insensitive) { _ in !insensitive.isSearching }
        #expect(Set(insensitive.results.map { $0.filePath }) == [dir + "/a.swift", dir + "/b.md"])
    }

    @Test func noFilterSearchesEveryExtension() throws {
        let dir = try makeDir(files: [
            "a.swift": "let foo = 1\n",
            "b.md": "# FOO\n",
            "c.txt": "foo bar\n",
        ])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let w = makeWindow(dir: dir, advanced: true)
        press("foo", on: w)
        _ = w.handleKey(.enter)
        _ = w.handleKey(.enter)                     // no filter
        _ = w.handleKey(.enter)                     // insensitive
        waitUntil(w) { !$0.isSearching }
        #expect(Set(w.results.map { $0.filePath }) == [dir + "/a.swift", dir + "/b.md", dir + "/c.txt"])
    }

    // MARK: - The refresh re-searches with the same spec

    @Test func refreshDropsAVanishedSensitiveMatch() throws {
        let dir = try makeDir(files: ["a.swift": "let foo = 1\n", "b.md": "foo\n"])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let w = makeWindow(dir: dir, advanced: true)
        press("foo", on: w)
        _ = w.handleKey(.enter)
        press("swift,md", on: w)
        _ = w.handleKey(.enter)
        press("y", on: w)
        _ = w.handleKey(.enter)
        waitUntil(w) { !$0.isSearching }
        #expect(Set(w.results.map { $0.filePath }) == [dir + "/a.swift", dir + "/b.md"])

        // The sensitive match vanishes from a.swift — the per-file
        // refresh re-searches with the SESSION's spec (case flag
        // included), and the file falls out of the tree.
        try "bar baz\n".write(toFile: dir + "/a.swift", atomically: true, encoding: .utf8)
        w.visible = true                            // the refresh guard: the space must be open
        w.refreshFileIfInSession(dir + "/a.swift")
        waitUntil(w) { _ in !w.results.contains { $0.filePath == dir + "/a.swift" } }
        #expect(Set(w.results.map { $0.filePath }) == [dir + "/b.md"])
    }
}

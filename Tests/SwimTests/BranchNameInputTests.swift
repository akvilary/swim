import Foundation
import Testing
import SwimCore
@testable import Swim

/// The create-phase input gate through the real branch picker:
/// characters git forbids in a ref name (the char-level half of
/// git-check-ref-format — BranchList.isForbiddenRefNameChar) are
/// silently dropped from typing, pasting and the filter seed, while
/// Enter's `check-ref-format` stays the authority for everything
/// sequence-shaped (`a..b`); the merge phase keeps its free input —
/// spaces separate `<ref> [args...]` and `~` lives inside revs like
/// `HEAD~2`. Plus the parity test: the mirror is verified against
/// live git byte-by-byte, not trusted. Enter's check is the window's
/// action (git takes time): each test waits for it to land.
@MainActor
struct BranchNameInputTests {

    /// Presses Enter in the name phase and waits for the check to land.
    private func submit(_ w: GitBranchesWindow) async {
        _ = w.handleKey(.enter)
        await waitUntil(w) { !$0.isActing }
    }

    /// A plain temp dir — `check-ref-format` needs no repository, and
    /// the name phase never re-queries the listing (the failed
    /// for-each-ref of prepare's refresh runs on its own background
    /// thread and cannot touch key handling).
    private func makePicker(delegate: StubDelegate, in directory: String) async throws -> GitBranchesWindow {
        let dir = URL(fileURLWithPath: directory)
        let w = GitBranchesWindow()
        w.width = 60
        w.height = 20
        w.delegate = delegate
        w.git = GitManager(workingDirectory: dir.path)
        w.prepare()
        return w
    }

    @Test func typedForbiddenCharsDropped() async throws {
        let stub = StubDelegate()
        try await withTempDirectory("branch") { dir in
            let w = try await makePicker(delegate: stub, in: dir)

            press("a", on: w)                       // menu-mode a → name phase
            press("fe at~ure", on: w)               // space and ~ silently dropped
            await submit(w)                         // createSelected

            // A timed-out wait leaves nothing to read: #require fails the
            // test there instead of trapping on the empty array.
            try #require(stub.gitCommands.count == 1)
            #expect(stub.gitCommands[0].label == "git switch -c feature")
            #expect(stub.gitCommands[0].args == ["switch", "-c", "feature"])
        }
    }

    @Test func pastedForbiddenCharsDropped() async throws {
        let stub = StubDelegate()
        try await withTempDirectory("branch") { dir in
            let w = try await makePicker(delegate: stub, in: dir)

            press("a", on: w)
            // Paste is bulk text — the gate owns it too. `#` is NOT
            // git-forbidden and survives; space and `~` drop.
            _ = w.handleKey(.paste("fe at~#x"))
            await submit(w)

            try #require(stub.gitCommands.count == 1)
            #expect(stub.gitCommands[0].label == "git switch -c feat#x")
        }
    }

    @Test func sequenceRulesStillGitsJob() async throws {
        let stub = StubDelegate()
        try await withTempDirectory("branch") { dir in
            let w = try await makePicker(delegate: stub, in: dir)

            press("a", on: w)
            press("a..b", on: w)                    // dots pass the char gate
            await submit(w)

            // git's own refusal, not the gate's: no command left, the
            // typing stays on screen.
            #expect(stub.gitCommands.isEmpty)
            #expect(!stub.reported.isEmpty)
            #expect(w.inputMode == true)
        }
    }

    @Test func emptyNameStillRefused() async throws {
        let stub = StubDelegate()
        try await withTempDirectory("branch") { dir in
            let w = try await makePicker(delegate: stub, in: dir)

            press("a", on: w)
            await submit(w)

            #expect(stub.gitCommands.isEmpty)
            #expect(stub.reported == ["Branch name is empty"])
        }
    }

    @Test func mergePhaseTypesFreely() async throws {
        let stub = StubDelegate()
        try await withTempDirectory("branch") { dir in
            let w = try await makePicker(delegate: stub, in: dir)

            press("m", on: w)
            // A space separates words, `~` is a legal rev char — the
            // merge input is gated by nothing.
            press("side~2 --no-ff", on: w)
            _ = w.handleKey(.enter)

            try #require(stub.gitCommands.count == 1)
            #expect(stub.gitCommands[0].label == "git merge side~2 --no-ff")
            #expect(stub.gitCommands[0].args == ["merge", "--no-ff", "--", "side~2"])
        }
    }

    @Test func seedFromFilterSanitized() async throws {
        let stub = StubDelegate()
        try await withTempDirectory("branch") { dir in
            let w = try await makePicker(delegate: stub, in: dir)

            press("i", on: w)                       // filter phase
            press("bug fix", on: w)
            _ = w.handleKey(.enter)                 // exit to menu — the filter stays
            press("a", on: w)                       // seed from the filter
            await submit(w)

            // The seed passed the gate: "bug fix" → "bugfix" (the words
            // glue as the space drops).
            try #require(stub.gitCommands.count == 1)
            #expect(stub.gitCommands[0].label == "git switch -c bugfix")
        }
    }

    /// The mirror is verified against git itself, not a hand-copied
    /// table: every byte 1...127 (NUL cannot ride argv) wrapped as
    /// "a⟨byte⟩b" — a single character between two letters can never
    /// form the sequence rules (`..`, `@{`, a `.lock` tail), so the
    /// probe isolates exactly the char-level ban. If a future git
    /// widens the set, this fails loudly and the mirror must follow.
    @Test func charGateMirrorsGit() async throws {
        // A plain directory: `check-ref-format` needs no repository.
        try await withTempDirectory("parity") { dir in
            let git = GitManager(workingDirectory: dir)

            for byte: UInt8 in 1...127 {
                let c = Character(UnicodeScalar(byte))
                let name = "a" + String(c) + "b"
                let probed = await git.run(["check-ref-format", "--branch", name])
                #expect((probed.exitCode == 0) != BranchList.isForbiddenRefNameChar(c),
                        "mirror disagrees with git at byte \(byte)")
            }
        }
    }
}

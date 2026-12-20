import Testing
import Foundation
import SwimCore
@testable import Swim

/// The git panel headless, over real repositories: what its list shows
/// after a landing, and what its keys do to the repository. The
/// application is absent — `GitRelay` forwards the manager's status
/// landings the way `Application.gitStatusDidChange` does.
@MainActor
@Suite struct GitPanelWindowTests {

    /// What the window shows, row by row, trimmed — after a repaint.
    private func rows(_ w: Window) -> [String] {
        w.update()
        return (0..<w.height).map { row in
            String((0..<w.width).map { w.getCell(row, $0).char }).trimmingCharacters(in: .whitespaces)
        }
    }

    /// The panel as Ctrl+G leaves it, over `git`: open, its first status
    /// landed. The relay is returned to be kept alive for the test — the
    /// manager's delegate is weak.
    private func openPanel(_ git: GitManager, stub: StubDelegate) async -> (GitPanelWindow, GitRelay) {
        let relay = GitRelay()
        git.delegate = relay
        let w = GitPanelWindow()
        relay.panel = w
        w.git = git
        w.delegate = stub
        w.visible = true
        w.resize(x: 0, y: 0, width: 80, height: 20)
        w.prepareOpen()
        git.refresh(inspecting: nil)
        await relay.awaitStatuses(1)
        return (w, relay)
    }

    /// Presses the key and waits for the action it starts to land.
    private func act(_ key: Key, on w: GitPanelWindow) async {
        _ = w.handleKey(key)
        await waitUntil(w) { !$0.isActing }
    }

    private func status(_ git: GitManager) async -> String {
        await git.run(["status", "--porcelain"]).stdout
    }

    @Test func theListAndTheBranchArriveInOneFrame() async throws {
        try await withTempDirectory("repo") { dir in
            let git = try await makeRepository(in: dir)
            try write("one\ntwo\nthree\nX\n", to: dir + "/a.txt")
            try write("u\n", to: dir + "/u.txt")
            let relay = GitRelay()
            git.delegate = relay
            let w = GitPanelWindow()
            relay.panel = w
            w.git = git
            w.visible = true
            w.resize(x: 0, y: 0, width: 80, height: 20)

            // Opened, the status not landed yet: the plate names no branch,
            // the body is blank — no stale rows, and "No changes" is only
            // for the settled truth.
            w.prepareOpen()
            let loading = rows(w).joined(separator: "\n")
            #expect(loading.contains("Git (a: add"), "the plate without its \"@ branch\"")
            #expect(!loading.contains("@"), "a branch appeared before the status landed")
            #expect(!loading.contains("No changes"))

            git.refresh(inspecting: nil)
            await relay.awaitStatuses(1)
            let shown = rows(w).joined(separator: "\n")
            #expect(shown.contains("Git @ main"), "the branch is the manager's")
            #expect(shown.contains("Unstaged") && shown.contains("M a.txt"))
            #expect(shown.contains("Untracked") && shown.contains("? u.txt"))
            #expect(!shown.contains("No changes"))
        }
    }

    @Test func aStagesTheSelectedFile() async throws {
        try await withTempDirectory("repo") { dir in
            let git = try await makeRepository(in: dir)
            try write("one\ntwo\nthree\nX\n", to: dir + "/a.txt")
            let stub = StubDelegate()
            let (w, relay) = await openPanel(git, stub: stub)

            await act(.char("a"), on: w)
            #expect(await status(git) == "M  a.txt\n")
            let shown = rows(w).joined(separator: "\n")
            #expect(shown.contains("Staged") && shown.contains("A a.txt"), "staged rows speak A")
            #expect(!shown.contains("Unstaged"))
            #expect(stub.reported.isEmpty)
            withExtendedLifetime(relay) {}
        }
    }

    /// The regression of `d` on a staged row: it unstages, and the file
    /// stays on disk with its change.
    @Test func dOnAStagedRowUnstagesAndKeepsTheFile() async throws {
        try await withTempDirectory("repo") { dir in
            let git = try await makeRepository(in: dir)
            try write("one\ntwo\nthree\nX\n", to: dir + "/a.txt")
            _ = await git.run(["add", "a.txt"])
            let stub = StubDelegate()
            let (w, relay) = await openPanel(git, stub: stub)

            await act(.char("d"), on: w)
            #expect(await status(git) == " M a.txt\n")
            #expect(try String(contentsOfFile: dir + "/a.txt", encoding: .utf8) == "one\ntwo\nthree\nX\n")
            let shown = rows(w).joined(separator: "\n")
            #expect(shown.contains("Unstaged") && shown.contains("M a.txt"))
            #expect(!shown.contains("Staged"))
            withExtendedLifetime(relay) {}
        }
    }

    @Test func dOnAnUnstagedRowDiscardsTheEditAndTellsTheApp() async throws {
        try await withTempDirectory("repo") { dir in
            let git = try await makeRepository(in: dir)
            try write("one\ntwo\nthree\nX\n", to: dir + "/a.txt")
            let stub = StubDelegate()
            let (w, relay) = await openPanel(git, stub: stub)

            await act(.char("d"), on: w)
            #expect(await status(git) == "")
            #expect(try String(contentsOfFile: dir + "/a.txt", encoding: .utf8) == "one\ntwo\nthree\n")
            #expect(rows(w).joined(separator: "\n").contains("No changes"))
            // The file was rewritten on disk: a clean tab must reload it.
            // Compared through the real path — a temp dir may sit behind a
            // symlink, and git names the physical root.
            #expect(stub.reloadedFromDisk.map { PathResolver.real($0) } == [PathResolver.real(dir + "/a.txt")])
            withExtendedLifetime(relay) {}
        }
    }

    /// A failing command is reported once, in the panel's own words
    /// (git's `fatal:` prefix stripped) — and the action still ends on
    /// the fresh status.
    @Test func aFailingCommandIsReportedOnce() async throws {
        try await withTempDirectory("repo") { dir in
            let git = try await makeRepository(in: dir)
            try write("one\ntwo\nthree\nX\n", to: dir + "/a.txt")
            // Outside the repository: a script inside it would be a row of its own.
            let outside = try makeTempDirectory("failing")
            defer { try? FileManager.default.removeItem(atPath: outside) }
            let script = try makeScript("#!/bin/sh\n"
                                        + "# Every command arrives with git's global option first.\n"
                                        + "if [ \"$1\" = --no-optional-locks ]; then shift 1; fi\n"
                                        + "if [ \"$1\" = add ]; then echo 'fatal: boom' >&2; exit 1; fi\n"
                                        + "exec \(gitExecutable) \"$@\"\n", named: "failing-git.sh", in: outside)
            let failing = GitManager(workingDirectory: dir, executable: script)
            let stub = StubDelegate()
            let (w, relay) = await openPanel(failing, stub: stub)

            await act(.char("a"), on: w)
            #expect(stub.reported == ["git add: boom"])
            #expect(await status(git) == " M a.txt\n", "nothing was staged")
            withExtendedLifetime(relay) {}
        }
    }

    /// On a branch without commits there is no branch to name — on any
    /// surface. (The panel alone used to print git's stray `HEAD`.)
    @Test func aBranchWithoutCommitsNamesNoBranchAndCannotBeAmended() async throws {
        try await withTempDirectory("repo") { dir in
            let git = try await makeRepository(in: dir, committing: nil)
            try write("u\n", to: dir + "/u.txt")
            let stub = StubDelegate()
            let (w, relay) = await openPanel(git, stub: stub)

            let shown = rows(w).joined(separator: "\n")
            #expect(shown.contains("Git (a: add"), "the plate without its \"@ branch\"")
            #expect(!shown.contains("@ HEAD"))
            #expect(shown.contains("? u.txt"))

            await act(.char("A"), on: w)
            #expect(stub.reported == ["amend: no commits yet"])
            withExtendedLifetime(relay) {}
        }
    }

    /// An open diff follows the world: a change made outside the panel
    /// (a finished command) shows in it as soon as the next status
    /// lands.
    /// The diff of a file with a non-ASCII name is READ, so its header
    /// lines name the file as it is spelled: `gitReadablePaths` keeps
    /// git from printing the name as octal escapes.
    @Test func theDiffHeaderOfACyrillicNameIsReadable() async throws {
        try await withTempDirectory("repo") { dir in
            let file = "кв/заметка & «файл».txt"
            let git = try await makeRepository(in: dir, committing: [file: "один\nдва\nтри\n"])
            try write("один\nдва\n", to: dir + "/" + file)
            let stub = StubDelegate()
            let (w, relay) = await openPanel(git, stub: stub)

            await act(.enter, on: w)
            await eventually { !w.isDiffLoading }
            let shown = rows(w).joined(separator: "\n")
            #expect(shown.contains("--- a/" + file), "the header names the file as it is spelled")
            #expect(!shown.contains("\\320"), "no octal escapes")
            #expect(shown.contains("-три"))
            withExtendedLifetime(relay) {}
        }
    }

    @Test func anOpenDiffFollowsAFinishedCommand() async throws {
        try await withTempDirectory("repo") { dir in
            let git = try await makeRepository(in: dir)
            try write("one\ntwo\nthree\nX\n", to: dir + "/a.txt")
            let stub = StubDelegate()
            let (w, relay) = await openPanel(git, stub: stub)

            await act(.enter, on: w)
            await eventually { !w.isDiffLoading }
            #expect(rows(w).joined(separator: "\n").contains("+X"))

            try write("one\ntwo\nthree\nX\nY\n", to: dir + "/a.txt")   // the finished command's rewrite
            git.refresh(inspecting: nil)
            await relay.awaitStatuses(2)
            await eventually { !w.isDiffLoading }
            let shown = rows(w).joined(separator: "\n")
            #expect(shown.contains("+X") && shown.contains("+Y"), "the diff was not re-requested against the fresh status")
            withExtendedLifetime(relay) {}
        }
    }

    /// A hidden panel is not spent a diff on: a reopen closes the diff
    /// view anyway, so the re-request would land on a screen nobody sees.
    @Test func aHiddenPanelsDiffIsNotReRequested() async throws {
        try await withTempDirectory("repo") { dir in
            let git = try await makeRepository(in: dir)
            try write("one\ntwo\nthree\nX\n", to: dir + "/a.txt")
            let stub = StubDelegate()
            let (w, relay) = await openPanel(git, stub: stub)

            await act(.enter, on: w)
            await eventually { !w.isDiffLoading }
            w.visible = false
            try write("one\ntwo\nthree\nX\nY\n", to: dir + "/a.txt")
            git.refresh(inspecting: nil)
            await relay.awaitStatuses(2)
            try await Task.sleep(for: .milliseconds(150))
            #expect(!w.isDiffLoading, "a diff was requested for a hidden panel")
            #expect(!rows(w).joined(separator: "\n").contains("+Y"))
            withExtendedLifetime(relay) {}
        }
    }
}

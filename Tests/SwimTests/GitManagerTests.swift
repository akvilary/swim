import Testing
import Foundation
import SwimCore
@testable import Swim

/// `GitManager` against real git in temporary repositories: what one
/// refresh reads, the four answers of the HEAD probe, the two stages
/// and what each of them announces.
@MainActor
@Suite struct GitManagerTests {

    @Test func theBranchProbeHasFourAnswers() async throws {
        try await withTempDirectory("repo") { dir in
            let git = try await makeRepository(in: dir)
            let relay = GitRelay()
            git.delegate = relay
            git.refresh(inspecting: nil)
            await relay.awaitStatuses(1)
            // A named branch.
            #expect(git.branch == "main")
            #expect(git.status.commit?.count == 40, "the hash HEAD names")
            #expect(git.status.repoRoot.isEmpty == false)
            #expect(git.status.staged.isEmpty && git.status.unstaged.isEmpty && git.status.untracked.isEmpty)
            let onMain = git.status.commit

            // A detached HEAD: git itself answers "HEAD", with success —
            // the same commit, another name.
            let detached = await git.run(["checkout", "-q", "--detach", "HEAD"])
            #expect(detached.exitCode == 0, "the checkout failed: \(detached.stderr)")
            git.refresh(inspecting: nil)
            await relay.awaitStatuses(2)
            #expect(git.branch == "HEAD")
            #expect(git.status.commit == onMain)
        }
    }

    /// On a branch without commits `rev-parse` exits 128 and still
    /// prints `HEAD` on its way out. The exit code is what counts: the
    /// panel used to show that `HEAD` while the status bar and the log
    /// showed nothing.
    @Test func aBranchWithoutCommitsIsNoBranch() async throws {
        try await withTempDirectory("fresh") { dir in
            try write("new\n", to: dir + "/u.txt")
            let git = try await makeRepository(in: dir, committing: nil)
            let relay = GitRelay()
            git.delegate = relay
            git.refresh(inspecting: dir + "/u.txt")
            await relay.awaitStatuses(1)
            await relay.awaitDecorations(1)
            #expect(git.branch == nil)
            #expect(git.status.commit == nil)
            #expect(git.status.repoRoot.isEmpty == false)
            #expect(git.status.untracked.map(\.filePath) == ["u.txt"], "the list itself is read — git status works here")
            #expect(git.decorations == GitDecorations(), "nothing is decorated without a HEAD — as it was")
            #expect(await git.commitMessage() == nil, "no commit, no message")
        }
    }

    @Test func noRepositoryReadsAsNothing() async throws {
        try await withTempDirectory("plain") { dir in
            try write("x\n", to: dir + "/x.txt")
            let git = GitManager(workingDirectory: dir)
            let relay = GitRelay()
            git.delegate = relay
            git.refresh(inspecting: dir + "/x.txt")
            await relay.awaitStatuses(1)
            await relay.awaitDecorations(1)
            #expect(git.branch == nil)
            #expect(git.status == GitStatus())
            #expect(git.decorations == GitDecorations())
        }
    }

    @Test func aMissingGitReadsAsNothing() async throws {
        try await withTempDirectory("plain") { dir in
            let git = GitManager(workingDirectory: dir, executable: "/nonexistent/swim-test-git")
            let relay = GitRelay()
            git.delegate = relay
            git.refresh(inspecting: nil)
            await relay.awaitStatuses(1)
            await relay.awaitDecorations(1)
            #expect(git.status == GitStatus())
            #expect(git.decorations == GitDecorations())
            let probed = await git.run(["status"])
            #expect(probed.exitCode == -1, "a launch failure, the Shell contract")
        }
    }

    /// The panel's list and the explorer's marks are two views of the
    /// repository, read by two status calls that differ in one flag: the
    /// list collapses an untracked directory into a row, the marks name
    /// every file of it.
    @Test func theThreeListsAndTheMarks() async throws {
        try await withTempDirectory("repo") { dir in
            let git = try await makeRepository(in: dir, committing: ["a.txt": "one\n", "b.txt": "one\n", "c.txt": "one\n"])
            try write("two\n", to: dir + "/a.txt")                         // the worktree alone
            try write("two\n", to: dir + "/b.txt")                         // the index alone
            _ = await git.run(["add", "b.txt"])
            _ = await git.run(["mv", "c.txt", "d.txt"])                    // a staged rename
            try write("u\n", to: dir + "/u.txt")
            try write("x\n", to: dir + "/dir/x.txt")

            let relay = GitRelay()
            git.delegate = relay
            git.refresh(inspecting: nil)
            await relay.awaitStatuses(1)
            await relay.awaitDecorations(1)

            let status = git.status
            #expect(status.staged.map(\.filePath) == ["b.txt", "d.txt"])
            #expect(status.staged.map(\.sectionLetter) == ["A", "A"])
            #expect(status.staged.last?.origPath == "c.txt", "the rename keeps its old side for the unstage")
            #expect(status.unstaged.map(\.filePath) == ["a.txt"])
            #expect(status.unstaged.map(\.sectionLetter) == ["M"])
            #expect(status.untracked.map(\.filePath) == ["dir/", "u.txt"], "the panel's view: a directory is one row")
            #expect(status.untracked.map(\.sectionLetter) == ["?", "?"])
            #expect(git.decorations.marks == [
                dir + "/a.txt": .unstaged,
                dir + "/b.txt": .staged,
                dir + "/d.txt": .staged,
                dir + "/u.txt": .added,
                dir + "/dir/x.txt": .added,
            ], "the explorer's view: every file, on its own")
        }
    }

    @Test func theDecorationsDescribeTheInspectedFile() async throws {
        try await withTempDirectory("repo") { dir in                  // a.txt: one, two, three
            let git = try await makeRepository(in: dir)
            try write("one\ntwo\nthree\nfour\nfive\n", to: dir + "/a.txt")
            try write("1\n2\n3\n4\n", to: dir + "/b.txt")           // untracked
            let relay = GitRelay()
            git.delegate = relay

            git.refresh(inspecting: dir + "/a.txt")
            await relay.awaitStatuses(1)
            await relay.awaitDecorations(1)
            #expect(git.added == 2)
            #expect(git.deleted == 0)
            #expect(git.fileAdded == 2)
            #expect(git.fileDeleted == 0)
            #expect(git.decorations.filePath == dir + "/a.txt")
            #expect(git.decorations.fileIsNew == false)
            #expect(git.decorations.fileUnstaged == [3, 4], "the two lines added at the end, 0-based")
            #expect(git.decorations.fileStaged.isEmpty)

            // The other file, by an inspection alone: no status landing is
            // announced — the panel is not told, its list is as true as
            // it was.
            git.inspect(dir + "/b.txt")
            await relay.awaitDecorations(2)
            #expect(relay.statuses == 1)
            #expect(git.decorations.filePath == dir + "/b.txt")
            #expect(git.decorations.fileIsNew == true)
            #expect(git.fileAdded == 4, "an untracked file shows its whole content as additions — four lines, as git will count them")
            #expect(git.decorations.fileUnstaged.isEmpty)

            // The count is git's own at the edges too: a file without a
            // final newline is one line, and so is a single empty line.
            try write("x", to: dir + "/c.txt")
            try write("\n", to: dir + "/d.txt")
            git.inspect(dir + "/c.txt")
            await relay.awaitDecorations(3)
            #expect(git.fileAdded == 1)
            git.inspect(dir + "/d.txt")
            await relay.awaitDecorations(4)
            #expect(git.fileAdded == 1)
        }
    }

    /// Before any status landed there is no root to decorate below: an
    /// inspection reads nothing and announces nothing. (The boot's own
    /// request is the one that reads.)
    @Test func nothingIsInspectedBeforeAStatusLanded() async throws {
        try await withTempDirectory("repo") { dir in
            let git = try await makeRepository(in: dir)
            let relay = GitRelay()
            git.delegate = relay
            git.inspect(dir + "/a.txt")
            try await Task.sleep(for: .milliseconds(150))
            #expect(relay.statuses == 0)
            #expect(relay.decorations == 0)
        }
    }

    /// The arrival probe. One `rev-parse` tells a moved HEAD from the
    /// one we show: a switch (even to another branch on the SAME
    /// commit) and a commit made outside each cost a full reading; an
    /// unmoved HEAD costs the question alone.
    @Test func aMovedHeadTriggersAFullReading() async throws {
        try await withTempDirectory("repo") { dir in
            let git = try await makeRepository(in: dir)
            let relay = GitRelay()
            git.delegate = relay
            git.refresh(inspecting: nil)
            await relay.awaitStatuses(1)
            await relay.awaitDecorations(1)
            let first = git.status.commit

            _ = await git.run(["checkout", "-q", "-b", "other"])          // same commit, another name
            git.refreshIfHeadMoved()
            await relay.awaitStatuses(2)
            await relay.awaitDecorations(2)
            #expect(git.branch == "other")
            #expect(git.status.commit == first, "the commit did not move — the name did")

            git.refreshIfHeadMoved()
            try await Task.sleep(for: .milliseconds(150))
            #expect(relay.statuses == 2 && relay.decorations == 2, "an unmoved HEAD reads nothing")

            let identity = ["-c", "user.name=Swim Tests", "-c", "user.email=swim@example.invalid"]
            let committed = await git.run(identity + ["commit", "-q", "--allow-empty", "-m", "two"])
            #expect(committed.exitCode == 0, "the commit failed: \(committed.stderr)")
            git.refreshIfHeadMoved()
            await relay.awaitStatuses(3)
            #expect(git.status.commit != first, "a commit made outside is read")
            #expect(git.branch == "other")
        }
    }

    /// One arrival, one reading. The question is asked first and the
    /// sweep's reloaded tab asks for the repository right after — a
    /// reading of a world at least as new as the question's. The answer
    /// lands, finds HEAD moved AND a request newer than itself, and
    /// starts nothing: the reading on its way lands the moved HEAD, and
    /// a second one would only supersede it — the first would run to
    /// completion for nothing. A scripted git counts the readings (each
    /// asks for the root exactly once).
    @Test func anArrivalReadsTheRepositoryOnce() async throws {
        try await withTempDirectory("repo") { dir in
            _ = try await makeRepository(in: dir)
            let readings = dir + "/.readings"
            let counting = try makeScript("#!/bin/sh\n"
                + "if [ \"$1\" = --no-optional-locks ]; then shift 1; fi\n"
                + "# A reading of the repository asks for its root exactly once.\n"
                + "if [ \"$1\" = rev-parse ] && [ \"$2\" = --show-toplevel ]; then echo x >> \"\(readings)\"; fi\n"
                + "exec \(gitExecutable) \"$@\"\n", named: "counting-git.sh", in: dir)
            let git = GitManager(workingDirectory: dir, executable: counting)
            let relay = GitRelay()
            git.delegate = relay
            git.refresh(inspecting: nil)
            await relay.awaitStatuses(1)
            await relay.awaitDecorations(1)

            _ = await git.run(["checkout", "-q", "-b", "other"])      // HEAD's name moved outside
            git.refreshIfHeadMoved()                                  // the question...
            git.refresh(inspecting: nil)                              // ...then the sweep's own request
            await relay.awaitStatuses(2)
            await relay.awaitDecorations(2)
            try await Task.sleep(for: .milliseconds(150))             // the answer's own landing
            #expect(git.branch == "other", "the reading on its way landed the moved HEAD")
            let counted = try String(contentsOfFile: readings, encoding: .utf8).filter { $0 == "x" }.count
            #expect(counted == 2, "one arrival, one reading")
        }
    }

    /// A scripted git over `dir` that holds the FIRST HEAD question of a
    /// run while the flag file `hold` exists — it reports itself in
    /// `started` first — so the order of the landings is the test's to
    /// command and the counts are exact: a gate, not a timer.
    private func holdingGit(hold: String, started: String, in dir: String) throws -> String {
        try makeScript("#!/bin/sh\n"
                       + "# Every command arrives with git's global option first.\n"
                       + "if [ \"$1\" = --no-optional-locks ]; then shift 1; fi\n"
                       + "# While the flag file exists, the FIRST HEAD question reports\n"
                       + "# itself and waits until the flag is gone.\n"
                       + "if [ \"$1\" = rev-parse ] && [ -f \"\(hold)\" ] && [ ! -f \"\(started)\" ]; then\n"
                       + "    : > \"\(started)\"\n"
                       + "    while [ -f \"\(hold)\" ]; do sleep 0.01; done\n"
                       + "fi\n"
                       + "exec \(gitExecutable) \"$@\"\n", named: "slow-git.sh", in: dir)
    }

    /// The other order of one trigger, one reading: the answer landed
    /// first and read; the sweep's own request, made after it, finds a
    /// request newer than its beginning and stands down — and reads
    /// when nothing was asked since.
    @Test func aRequestOlderThanAnotherReadingStandsDown() async throws {
        try await withTempDirectory("repo") { dir in
            let git = try await makeRepository(in: dir)
            let relay = GitRelay()
            git.delegate = relay
            git.refresh(inspecting: nil)
            await relay.awaitStatuses(1)
            let beforeTheArrival = git.generation

            _ = await git.run(["checkout", "-q", "-b", "other"])
            git.refreshIfHeadMoved()
            await relay.awaitStatuses(2)                                  // the answer's own reading landed
            #expect(git.branch == "other")

            git.refresh(inspecting: nil, unlessAskedSince: beforeTheArrival)
            try await Task.sleep(for: .milliseconds(150))                 // had a reading been requested, it is in by now
            #expect(relay.statuses == 2 && git.generation == 2, "the request stood down: a newer reading landed")

            git.refresh(inspecting: nil, unlessAskedSince: git.generation)   // nothing asked since
            await relay.awaitStatuses(3)
            #expect(relay.statuses == 3, "with nothing newer on its way, the request reads")
        }
    }

    /// Before the first status landed, the boot's own reading is on its
    /// way: it is the first arrival's answer, and the question is not
    /// asked. Some terminals report focus the moment reporting is on, so
    /// a first arrival can come before the first landing; asked against
    /// an empty state, a repository's HEAD reads as "moved", and the
    /// request would supersede the boot's reading with a second one. A
    /// scripted git holds the boot's reading inside its first question,
    /// so the order is the test's.
    @Test func beforeTheFirstLandingAnArrivalAsksNothing() async throws {
        try await withTempDirectory("repo") { dir in
            _ = try await makeRepository(in: dir)
            let hold = dir + "/.hold", started = dir + "/.started"
            let slow = try holdingGit(hold: hold, started: started, in: dir)
            let slowGit = GitManager(workingDirectory: dir, executable: slow)
            let relay = GitRelay()
            slowGit.delegate = relay
            try write("", to: hold)
            slowGit.refresh(inspecting: nil)                              // the boot's reading, held
            await eventually { FileManager.default.fileExists(atPath: started) }

            slowGit.refreshIfHeadMoved()                                  // the first arrival, before the first landing
            try await Task.sleep(for: .milliseconds(150))                 // had the question been asked, its answer is in by now

            #expect(slowGit.generation == 1, "no question, no second request")
            try FileManager.default.removeItem(atPath: hold)              // release
            await relay.awaitStatuses(1)
            #expect(relay.statuses == 1 && slowGit.generation == 1, "the boot's reading landed, not superseded")
        }
    }

    /// The decorations that ride a status landing are computed for the
    /// file active when they START, not the one the refresh was asked
    /// with: a tab switch while the status stage is still reading wins.
    /// A scripted git holds that stage — its FIRST HEAD probe reports
    /// itself and waits until the test deletes a flag file — so the
    /// order of the landings is the test's to command and the counts
    /// are exact: a gate, not a timer.
    @Test func aTabSwitchDuringARefreshWinsTheDecorations() async throws {
        try await withTempDirectory("repo") { dir in
            _ = try await makeRepository(in: dir, committing: ["a.txt": "a\n", "b.txt": "b\n"])
            let hold = dir + "/.hold", started = dir + "/.started"
            let slow = try holdingGit(hold: hold, started: started, in: dir)
            let slowGit = GitManager(workingDirectory: dir, executable: slow)
            let relay = GitRelay()
            slowGit.delegate = relay

            // A status lands first — an inspection reads nothing before one.
            slowGit.refresh(inspecting: dir + "/a.txt")
            await relay.awaitStatuses(1)
            await relay.awaitDecorations(1)
            #expect(slowGit.decorations.filePath == dir + "/a.txt")

            // The next status is held inside its first probe: the flag is
            // set before the request, so the hold engages.
            try write("", to: hold)
            slowGit.refresh(inspecting: dir + "/a.txt")
            await eventually { FileManager.default.fileExists(atPath: started) }
            slowGit.inspect(dir + "/b.txt")                                       // the tab switch, meanwhile
            await relay.awaitDecorations(2)                                       // the inspection's landing
            #expect(relay.statuses == 1, "the status stage was not held")
            try FileManager.default.removeItem(atPath: hold)                      // release
            await relay.awaitStatuses(2)
            await relay.awaitDecorations(3)                                       // the one riding the status landing
            #expect(slowGit.decorations.filePath == dir + "/b.txt",
                    "the decorations riding the status landing were computed for the file the refresh was ASKED with")
        }
    }

    /// A background `git status` takes the index lock to refresh the
    /// index — and fails a commit or a checkout running at that moment
    /// with `index.lock: File exists` (measured: 2 of 40 checkouts
    /// racing a status; none with git's `--no-optional-locks`). Every
    /// command of the door carries it, first.
    @Test func everyCommandCarriesTheNoOptionalLocksOption() async throws {
        try await withTempDirectory("plain") { dir in
            let record = dir + "/.argv"
            let script = try makeScript("#!/bin/sh\n"
                                        + "printf '%s\\n' \"$@\" > \"\(record)\"\n"
                                        + "exec \(gitExecutable) \"$@\"\n", named: "recording-git.sh", in: dir)
            let git = GitManager(workingDirectory: dir, executable: script)

            let probed = await git.run(["version"])
            #expect(probed.exitCode == 0, "the recorded command failed: \(probed.stderr)")
            let argv = try String(contentsOfFile: record, encoding: .utf8).split(separator: "\n").map(String.init)
            #expect(argv == ["--no-optional-locks", "version"])
        }
    }

    /// The bar holds no copy of the figures: it shows what the manager
    /// last landed — the branch as of the status, the numbers as of the
    /// decorations.
    @Test func theStatusBarReadsTheManager() async throws {
        try await withTempDirectory("repo") { dir in
            let git = try await makeRepository(in: dir)
            try write("one\ntwo\nthree\nfour\n", to: dir + "/a.txt")
            let bar = StatusBarWindow()
            bar.resize(x: 0, y: 0, width: 80, height: 1)
            bar.git = git
            @MainActor func row() -> String { String((0..<bar.width).map { bar.getCell(0, $0).char }) }

            bar.update()
            #expect(!row().contains("main"), "nothing landed yet")

            let relay = GitRelay()
            git.delegate = relay
            git.refresh(inspecting: dir + "/a.txt")
            await relay.awaitStatuses(1)
            bar.update()
            #expect(row().contains("main"), "the branch, as of the status landing")

            await relay.awaitDecorations(1)
            bar.update()
            #expect(row().contains("main +1"), "the worktree's additions, as of the decorations landing")
            #expect(row().contains("+1 utf-8"), "the open file's, in the right block")
        }
    }

    /// The message three surfaces read — the panel's `C`, the log's
    /// `Y`, Ctrl+Shift+Y — through one door: trimmed at its ends only
    /// (inner line breaks are the message), for any revision, and nil
    /// wherever git refuses.
    @Test func commitMessageIsReadForAnyRevision() async throws {
        try await withTempDirectory("repo") { dir in
            let git = try await makeRepository(in: dir)
            let identity = ["-c", "user.name=Swim Tests", "-c", "user.email=swim@example.invalid"]
            let second = await git.run(identity + ["commit", "-q", "--allow-empty", "-m", "subject\n\nbody line\n"])
            #expect(second.exitCode == 0, "the second commit failed: \(second.stderr)")
            #expect(await git.commitMessage() == "subject\n\nbody line")
            let first = await git.run(["rev-parse", "HEAD~1"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(await git.commitMessage(of: first) == "init")
            #expect(await git.commitMessage(of: String(repeating: "0", count: 40)) == nil, "no such commit")
        }
    }
}

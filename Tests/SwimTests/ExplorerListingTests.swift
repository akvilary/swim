import Foundation
import Testing
@testable import Swim

/// The explorer's listings wait on git (ignore verdicts), so they land on
/// their own: the root's before the tree shows, a directory's on its first
/// expand, an ancestor's on a reveal. Through the real window over a temp
/// tree; the selection is read back with `y`, whose message names the row.
@MainActor
@Suite struct ExplorerListingTests {
    init() {
        // May write into git's stdin: a listing asks `check-ignore` (GlibcOrDarwin.ignoreSIGPIPE).
        GlibcOrDarwin.ignoreSIGPIPE()
    }


    /// sub/deep.txt inside the root — rows are [sub, a.txt], `sub`
    /// selected. `executable` stands in for git when a test counts or
    /// holds its calls.
    private func makeExplorer(delegate: StubDelegate, in directory: String,
                              executable: String = gitExecutable) async throws -> FileExplorerWindow {
        let dir = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(
            atPath: dir.appendingPathComponent("sub").path, withIntermediateDirectories: true)
        try "one".write(toFile: dir.appendingPathComponent("a.txt").path,
                        atomically: true, encoding: .utf8)
        try "two".write(toFile: dir.appendingPathComponent("sub/deep.txt").path,
                        atomically: true, encoding: .utf8)
        let w = FileExplorerWindow()
        w.git = GitManager(workingDirectory: dir.path, executable: executable)   // the listing's `check-ignore`
        w.width = 60
        w.height = 20
        w.delegate = delegate
        await w.loadDirectory(dir.path)
        return w
    }

    private func yanked(_ w: FileExplorerWindow, _ stub: StubDelegate) -> String? {
        press("y", on: w)
        return stub.reported.last
    }

    @Test func rootListingIsThereAfterLoad() async throws {
        let stub = StubDelegate()
        try await withTempDirectory("listing") { dir in
            let w = try await makeExplorer(delegate: stub, in: dir)
            #expect(yanked(w, stub) == "Yanked ./sub")
        }
    }

    @Test func firstExpandIsAnActionThatLoadsTheDirectory() async throws {
        let stub = StubDelegate()
        try await withTempDirectory("listing") { dir in
            let w = try await makeExplorer(delegate: stub, in: dir)

            _ = w.handleKey(.char("l"))            // `sub` was never loaded: git answers first
            #expect(w.isActing)
            await waitUntil(w) { !$0.isActing }
            // Expanded, and the selection descended into the fresh listing.
            #expect(yanked(w, stub) == "Yanked ./sub/deep.txt")

            // A loaded directory expands the same way — the action just has
            // nothing to wait for.
            _ = w.handleKey(.char("h"))            // collapse back to `sub`
            _ = w.handleKey(.char("l"))
            await waitUntil(w) { !$0.isActing }
            #expect(yanked(w, stub) == "Yanked ./sub/deep.txt")
        }
    }

    @Test func revealLoadsTheAncestorsOnTheWay() async throws {
        let stub = StubDelegate()
        try await withTempDirectory("listing") { dir in
            let w = try await makeExplorer(delegate: stub, in: dir)

            await w.reveal(path: dir + "/sub/deep.txt")
            #expect(yanked(w, stub) == "Yanked ./sub/deep.txt")
        }
    }

    // MARK: - The external-change sweep

    /// A file created outside swim appears after the sweep: the
    /// directory that moved is listed again, and a child that still
    /// exists keeps its node.
    @Test func aFileCreatedOutsideAppearsAfterTheSweep() async throws {
        try await withTempDirectory("listing") { dir in
            let stub = StubDelegate()
            let w = try await makeExplorer(delegate: stub, in: dir)
            let aDotTxt = try #require(w.treeList.root?.children.first { $0.name == "a.txt" })
            try write("outside\n", to: dir + "/new.txt")

            await w.refreshChangedDirectories()

            let names = w.treeList.root?.children.map(\.name) ?? []
            #expect(names.contains("new.txt"))
            #expect(w.treeList.root?.children.first { $0.name == "a.txt" } === aDotTxt,
                    "a child that still exists keeps its node")
        }
    }

    /// A change deep in the tree: the expanded directory is listed
    /// again, its new file shows under it, and it stays expanded.
    @Test func anExpandedDirectoryIsRefreshedToo() async throws {
        try await withTempDirectory("listing") { dir in
            let stub = StubDelegate()
            let w = try await makeExplorer(delegate: stub, in: dir)
            _ = w.handleKey(.char("l"))                       // `sub` loads and expands
            await waitUntil(w) { !$0.isActing }
            try write("outside\n", to: dir + "/sub/new.txt")

            await w.refreshChangedDirectories()

            let sub = try #require(w.treeList.root?.children.first { $0.name == "sub" })
            #expect(sub.children.map(\.name).contains("new.txt"))
            #expect(sub.listing?.isLoaded == true && w.treeList.isExpanded(sub), "the expansion survived")
        }
    }

    /// Nothing moved on disk: nothing is listed again and nothing repaints.
    @Test func anUnchangedTreeIsLeftAlone() async throws {
        try await withTempDirectory("listing") { dir in
            let stub = StubDelegate()
            let w = try await makeExplorer(delegate: stub, in: dir)
            let before = w.treeList.root?.children ?? []
            let renders = stub.renders

            await w.refreshChangedDirectories()

            let after = w.treeList.root?.children ?? []
            #expect(before.count == after.count && zip(before, after).allSatisfy { $0 === $1 })
            #expect(stub.renders == renders, "nothing to repaint")
        }
    }

    /// Rows that appear ABOVE the selected entry move nothing: after the
    /// relist the same entry is selected (the selection is an index
    /// underneath — a bare rebuild would leave it one row higher).
    @Test func theSelectionKeepsItsEntryAcrossARelist() async throws {
        try await withTempDirectory("listing") { dir in
            let stub = StubDelegate()
            let w = try await makeExplorer(delegate: stub, in: dir)
            _ = w.handleKey(.char("j"))                       // rows are [sub, a.txt]: a.txt
            try write("outside\n", to: dir + "/0.txt")        // sorts before a.txt

            await w.refreshChangedDirectories()

            #expect(yanked(w, stub) == "Yanked ./a.txt")
        }
    }

    /// The selected entry itself is gone after a relist: the cursor
    /// stays where it was — on the row that took the entry's place,
    /// neither jumping to the end of the tree nor to its start.
    @Test func aVanishedEntryLeavesTheCursorOnTheRowThatTookItsPlace() async throws {
        try await withTempDirectory("listing") { dir in
            let stub = StubDelegate()
            let w = try await makeExplorer(delegate: stub, in: dir)
            _ = w.handleKey(.char("j"))                       // [sub, a.txt]: a.txt
            try write("outside\n", to: dir + "/0.txt")
            try write("outside\n", to: dir + "/b.txt")
            try write("outside\n", to: dir + "/c.txt")
            await w.refreshChangedDirectories()               // [sub, 0.txt, a.txt, b.txt, c.txt]: a.txt
            try FileManager.default.removeItem(atPath: dir + "/a.txt")

            await w.refreshChangedDirectories()

            #expect(yanked(w, stub) == "Yanked ./b.txt")      // [sub, 0.txt, b.txt, c.txt]
        }
    }

    /// An expanded directory deleted and recreated outside comes back
    /// expanded — its expansion key outlived it — and is loaded: an
    /// expanded directory is never left a stub showing nothing.
    @Test func aDirectoryBackFromOutsideIsLoadedWhereItStandsExpanded() async throws {
        try await withTempDirectory("listing") { dir in
            let stub = StubDelegate()
            let w = try await makeExplorer(delegate: stub, in: dir)
            _ = w.handleKey(.char("l"))                       // `sub` loads and expands
            await waitUntil(w) { !$0.isActing }
            try FileManager.default.removeItem(atPath: dir + "/sub")
            await w.refreshChangedDirectories()
            try write("back\n", to: dir + "/sub/new.txt")

            await w.refreshChangedDirectories()

            let sub = try #require(w.treeList.root?.children.first { $0.name == "sub" })
            #expect(w.treeList.isExpanded(sub) && sub.listing?.isLoaded == true)
            #expect(sub.children.map(\.name) == ["new.txt"])
        }
    }

    /// The listing waits on git and the keys do not wait for it: a
    /// cursor moved WHILE a relist was waiting stays where the user put
    /// it — it is not put back on the row selected when the sweep
    /// began. A scripted git holds its answer until the test releases
    /// it (a gate, not a timer).
    @Test func theCursorMovedDuringARelistStaysWhereItMoved() async throws {
        try await withTempDirectory("listing") { dir in
            try await withTempDirectory("gate") { gateDir in
                let gate = gateDir + "/go", marker = gateDir + "/waiting"
                let script = try makeScript(
                    "#!/bin/sh\n"
                    + "touch \"\(marker)\"\n"
                    + "n=0\n"
                    + "while [ ! -f \"\(gate)\" ] && [ $n -lt 1000 ]; do sleep 0.01; n=$((n+1)); done\n"
                    + "exec \(gitExecutable) \"$@\"\n",
                    named: "git", in: gateDir)
                try write("", to: gate)                      // the boot's listing passes
                let stub = StubDelegate()
                let w = try await makeExplorer(delegate: stub, in: dir, executable: script)
                try FileManager.default.removeItem(atPath: gate)
                try FileManager.default.removeItem(atPath: marker)
                try write("outside\n", to: dir + "/0.txt")

                let sweep = Task { await w.refreshChangedDirectories() }
                await eventually { FileManager.default.fileExists(atPath: marker) }
                _ = w.handleKey(.char("j"))                  // the user moves to a.txt meanwhile
                try write("", to: gate)
                _ = await sweep.value

                // [sub, 0.txt, a.txt]: a.txt is where the user put the
                // cursor — not `sub`, the row the sweep began on, and not
                // the index it had (that is 0.txt's row now).
                #expect(yanked(w, stub) == "Yanked ./a.txt")
            }
        }
    }

    // MARK: - One selection rule for every rebuild of the rows

    /// `H` hides the entry under the cursor: the cursor stays where it
    /// was, on the row that took the entry's place — the rule of every
    /// rebuild of the rows. It used to jump to the end of the tree.
    @Test func theFilterHidingTheSelectedEntryLeavesTheCursorInPlace() async throws {
        try await withTempDirectory("listing") { dir in
            let stub = StubDelegate()
            try write("dot\n", to: dir + "/.dot.txt")
            try write("zed\n", to: dir + "/z.txt")
            let w = try await makeExplorer(delegate: stub, in: dir)
            // The filter on: [sub, a.txt, z.txt]. Shown all: [sub, .dot.txt, a.txt, z.txt].
            _ = w.handleKey(.char("H"))
            #expect(yanked(w, stub) == "Yanked ./sub")       // survived the re-filter
            _ = w.handleKey(.char("j"))
            #expect(yanked(w, stub) == "Yanked ./.dot.txt")

            _ = w.handleKey(.char("H"))                      // hides .dot.txt

            #expect(yanked(w, stub) == "Yanked ./a.txt")     // not z.txt, the last row
        }
    }

    /// `:fe reset` after the selected entry was deleted outside: the
    /// same rule — the row that took its place, not the end of the tree.
    @Test func aRescanLeavesTheCursorOnTheRowThatTookItsPlace() async throws {
        try await withTempDirectory("listing") { dir in
            let stub = StubDelegate()
            let w = try await makeExplorer(delegate: stub, in: dir)
            _ = w.handleKey(.char("j"))                       // [sub, a.txt]: a.txt
            try write("outside\n", to: dir + "/0.txt")
            try write("outside\n", to: dir + "/b.txt")
            try write("outside\n", to: dir + "/c.txt")
            _ = w.executeCommand("fe reset")
            await waitUntil(w) { !$0.isActing }
            #expect(yanked(w, stub) == "Yanked ./a.txt")      // [sub, 0.txt, a.txt, b.txt, c.txt]
            try FileManager.default.removeItem(atPath: dir + "/a.txt")
            _ = w.executeCommand("fe reset")
            await waitUntil(w) { !$0.isActing }

            #expect(yanked(w, stub) == "Yanked ./b.txt")      // [sub, 0.txt, b.txt, c.txt]
        }
    }

    // MARK: - The editor's own write

    /// A file the editor just saved is new to its directory's listing:
    /// the directory is listed again and the tree points at the file —
    /// while the explorer is open.
    @Test func aNewFilesFirstSaveListsItAndPointsAtIt() async throws {
        try await withTempDirectory("listing") { dir in
            let stub = StubDelegate()
            let w = try await makeExplorer(delegate: stub, in: dir)
            w.visible = true
            try write("saved\n", to: dir + "/new.txt")

            await w.fileSaved(at: dir + "/new.txt")

            #expect(w.treeList.root?.children.map(\.name).contains("new.txt") == true)
            #expect(yanked(w, stub) == "Yanked ./new.txt")
        }
    }

    /// The same save with the explorer closed: the listing is fresh for
    /// when it comes back, and no reveal touches a window nobody sees.
    @Test func aClosedExplorerIsListedButNotRevealed() async throws {
        try await withTempDirectory("listing") { dir in
            let stub = StubDelegate()
            let w = try await makeExplorer(delegate: stub, in: dir)       // never shown
            let renders = stub.renders
            try write("saved\n", to: dir + "/new.txt")

            await w.fileSaved(at: dir + "/new.txt")

            #expect(w.treeList.root?.children.map(\.name).contains("new.txt") == true)
            #expect(yanked(w, stub) == "Yanked ./sub", "the selection did not move")
            #expect(stub.renders == renders, "no reveal, no repaint")
        }
    }

    /// An ordinary save asks for nothing — the file is in the listing
    /// already — and neither does a file under a directory not loaded
    /// yet: a collapsed stub lists when it expands.
    @Test func anOrdinarySaveListsNothing() async throws {
        try await withTempDirectory("listing") { dir in
            let stub = StubDelegate()
            let w = try await makeExplorer(delegate: stub, in: dir)
            let before = w.treeList.root?.children ?? []
            let renders = stub.renders
            try write("changed\n", to: dir + "/sub/inner.txt")
            try write("changed\n", to: dir + "/a.txt")

            await w.fileSaved(at: dir + "/a.txt")
            await w.fileSaved(at: dir + "/sub/inner.txt")

            let after = w.treeList.root?.children ?? []
            #expect(zip(before, after).allSatisfy { $0 === $1 })
            let sub = try #require(w.treeList.root?.children.first { $0.name == "sub" })
            #expect(sub.listing?.isLoaded != true, "a collapsed stub is left to its expand")
            #expect(stub.renders == renders, "nothing to repaint")
        }
    }

    // MARK: - What a relisting reports

    /// The sweep reports a CHANGED listing — an entry appeared or
    /// vanished — not merely a directory whose stamp moved: a file
    /// created and removed again costs a listing and is no change (the
    /// application reads the repository only for a change).
    @Test func theSweepReportsOnlyAChangedListing() async throws {
        try await withTempDirectory("listing") { dir in
            let stub = StubDelegate()
            let w = try await makeExplorer(delegate: stub, in: dir)

            let untouched = await w.refreshChangedDirectories()
            #expect(untouched == false)
            try write("come and gone\n", to: dir + "/tmp.txt")
            try FileManager.default.removeItem(atPath: dir + "/tmp.txt")
            let sameEntries = await w.refreshChangedDirectories()
            #expect(sameEntries == false, "the entries are as they were")
            try write("outside\n", to: dir + "/new.txt")
            let appeared = await w.refreshChangedDirectories()
            #expect(appeared)
            try FileManager.default.removeItem(atPath: dir + "/new.txt")
            let vanished = await w.refreshChangedDirectories()
            #expect(vanished)
        }
    }

    // MARK: - The explorer's own edits

    /// `r` on the selected entry, then the command line answered with
    /// `command` — the real flow: the capture rides the prefill, and the
    /// application hands a command-line key to `handleCommandModeKey`,
    /// where Enter executes the command and leaves the command line.
    private func renameSelected(to command: String, on w: FileExplorerWindow) async {
        _ = w.handleKey(.char("r"))
        #expect(w.mode == .command)
        w.commandBuffer = command
        _ = w.handleCommandModeKey(.enter)
        await waitUntil(w) { !$0.isActing }
    }

    /// `create` of a file: the listing shows it and the tree points at it.
    @Test func creatingAFileListsItAndPointsAtIt() async throws {
        try await withTempDirectory("listing") { dir in
            let stub = StubDelegate()
            let w = try await makeExplorer(delegate: stub, in: dir)

            _ = w.executeCommand("create ./new.txt")
            await waitUntil(w) { !$0.isActing }

            #expect(FileManager.default.fileExists(atPath: dir + "/new.txt"))
            #expect(w.treeList.root?.children.map(\.name) == ["sub", "a.txt", "new.txt"])
            #expect(yanked(w, stub) == "Yanked ./new.txt")
            #expect(stub.worktreeChanges == 1, "a new file is untracked git state")
        }
    }

    /// `create` of a file whose directories do not exist yet: they are
    /// made on the way, and the tree shows them loaded down to the file.
    @Test func creatingIntoDirectoriesMadeOnTheWay() async throws {
        try await withTempDirectory("listing") { dir in
            let stub = StubDelegate()
            let w = try await makeExplorer(delegate: stub, in: dir)

            _ = w.executeCommand("create ./sub/inner/deep.txt")
            await waitUntil(w) { !$0.isActing }

            #expect(FileManager.default.fileExists(atPath: dir + "/sub/inner/deep.txt"))
            #expect(yanked(w, stub) == "Yanked ./sub/inner/deep.txt")
        }
    }

    /// `rename` of the selected entry in place: the old name is gone
    /// from the listing, the new one is there and pointed at.
    @Test func renamingInPlacePointsAtTheNewName() async throws {
        try await withTempDirectory("listing") { dir in
            let stub = StubDelegate()
            let w = try await makeExplorer(delegate: stub, in: dir)
            _ = w.handleKey(.char("j"))                       // a.txt

            await renameSelected(to: "rename ./z.txt", on: w)

            #expect(!FileManager.default.fileExists(atPath: dir + "/a.txt"))
            #expect(FileManager.default.fileExists(atPath: dir + "/z.txt"))
            #expect(w.treeList.root?.children.map(\.name) == ["sub", "z.txt"])
            #expect(yanked(w, stub) == "Yanked ./z.txt")
            #expect(stub.worktreeChanges == 1)
        }
    }

    /// `rename` that moves a file into another directory: it leaves the
    /// old listing and is pointed at in the new one, loaded on the way.
    @Test func movingAFileIntoAnotherDirectory() async throws {
        try await withTempDirectory("listing") { dir in
            let stub = StubDelegate()
            let w = try await makeExplorer(delegate: stub, in: dir)
            _ = w.handleKey(.char("j"))                       // a.txt

            await renameSelected(to: "rename ./sub/moved.txt", on: w)

            #expect(!FileManager.default.fileExists(atPath: dir + "/a.txt"))
            #expect(FileManager.default.fileExists(atPath: dir + "/sub/moved.txt"))
            #expect(w.treeList.root?.children.map(\.name) == ["sub"])
            #expect(yanked(w, stub) == "Yanked ./sub/moved.txt")
        }
    }

    /// `delete` of an expanded directory: its whole branch leaves the
    /// rows and the cursor lands on the row that took its place.
    @Test func deletingAnExpandedDirectoryRemovesItsBranch() async throws {
        try await withTempDirectory("listing") { dir in
            let stub = StubDelegate()
            let w = try await makeExplorer(delegate: stub, in: dir)
            _ = w.handleKey(.char("l"))                       // `sub` loads and expands
            await waitUntil(w) { !$0.isActing }
            #expect(yanked(w, stub) == "Yanked ./sub/deep.txt")

            _ = w.executeCommand("delete ./sub/")
            await waitUntil(w) { !$0.isActing }

            #expect(!FileManager.default.fileExists(atPath: dir + "/sub"))
            #expect(w.treeList.root?.children.map(\.name) == ["a.txt"])
            #expect(yanked(w, stub) == "Yanked ./a.txt")
        }
    }

    /// `delete` typed for an entry that is NOT the selected one: the
    /// selection keeps its entry — the removed row must not slide the
    /// cursor onto its neighbour (the one rule of every rebuild of the
    /// rows, `restoreSelection`).
    @Test func deletingAnotherEntryKeepsTheSelection() async throws {
        try await withTempDirectory("listing") { dir in
            let stub = StubDelegate()
            let w = try await makeExplorer(delegate: stub, in: dir)
            try write("outside\n", to: dir + "/0.txt")
            try write("outside\n", to: dir + "/b.txt")
            await w.refreshChangedDirectories()               // [sub, 0.txt, a.txt, b.txt]
            _ = w.handleKey(.char("j"))
            _ = w.handleKey(.char("j"))                      // a.txt
            #expect(yanked(w, stub) == "Yanked ./a.txt")

            _ = w.executeCommand("delete ./0.txt")
            await waitUntil(w) { !$0.isActing }

            #expect(!FileManager.default.fileExists(atPath: dir + "/0.txt"))
            #expect(yanked(w, stub) == "Yanked ./a.txt")      // [sub, a.txt, b.txt]: a.txt, not b.txt
        }
    }

    /// An edit of the explorer's own costs ONE listing however deep the
    /// rest of the tree stands expanded — a full rescan used to list
    /// every expanded directory after every edit — and a move across
    /// directories lists the two it touched. A scripted git counts the
    /// listings (`check-ignore`, one per listing).
    @Test func anOwnEditListsOnlyTheDirectoryItTouched() async throws {
        try await withTempDirectory("listing") { dir in
            try await withTempDirectory("count") { countDir in
                let listings = countDir + "/.listings"
                let counting = try makeScript("#!/bin/sh\n"
                    + "if [ \"$1\" = --no-optional-locks ]; then shift 1; fi\n"
                    + "# One listing of a directory is one check-ignore.\n"
                    + "if [ \"$1\" = check-ignore ]; then echo x >> \"\(listings)\"; fi\n"
                    + "exec \(gitExecutable) \"$@\"\n", named: "counting-git.sh", in: countDir)
                let stub = StubDelegate()
                let w = try await makeExplorer(delegate: stub, in: dir, executable: counting)
                func listingsSoFar() throws -> Int {
                    (try? String(contentsOfFile: listings, encoding: .utf8))?.filter { $0 == "x" }.count ?? 0
                }
                let boot = try listingsSoFar()
                #expect(boot == 1)                           // the root
                _ = w.handleKey(.char("l"))                  // `sub` loads and expands: one more
                await waitUntil(w) { !$0.isActing }
                let expanded = try listingsSoFar()
                #expect(expanded == 2)

                _ = w.executeCommand("create ./new.txt")      // the root alone — not `sub` again
                await waitUntil(w) { !$0.isActing }
                let created = try listingsSoFar()
                #expect(created == 3, "one listing for the directory the entry appeared in")
                #expect(w.treeList.root?.children.map(\.name) == ["sub", "a.txt", "new.txt"])

                _ = w.handleKey(.char("k"))                  // new.txt → a.txt
                await renameSelected(to: "rename ./sub/moved.txt", on: w)
                let moved = try listingsSoFar()
                #expect(moved == 5, "the two directories the move touched — the root and `sub`")
                #expect(yanked(w, stub) == "Yanked ./sub/moved.txt")
            }
        }
    }
}

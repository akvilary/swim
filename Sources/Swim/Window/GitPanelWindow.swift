import Foundation
import SwimCore

private struct DiffHunk {
    let headerLine: Int  // index of the @@ line in diffLines
    let contentEnd: Int  // exclusive: index of next @@ or diffLines.count
}

/// Ordered sections of the status list; the raw value is the display
/// order. (The former "Recent commits" section moved to the git log
/// window — Ctrl+U; history browsing is its own domain, and the panel
/// stays the index/worktree surface.)
private enum StatusSection: Int {
    case staged, unstaged, untracked

    var title: String {
        switch self {
        case .staged: return "Staged"
        case .unstaged: return "Unstaged"
        case .untracked: return "Untracked"
        }
    }
}

/// One selectable row of the status list.
private enum StatusItem {
    case file(GitFileStatus)

    /// Stable entry identity, matched by the shared rebuild policy
    /// (`SectionedListSelection`) within a single section: the
    /// selection (and the visual anchor) follow their entry while it
    /// stays put; a file staged/unstaged into another section leaves
    /// the cursor behind on purpose — see rebuildStatusList.
    var identity: String {
        switch self {
        case .file(let f): return "file:" + f.filePath
        }
    }

    var visibleText: String {
        switch self {
        case .file(let f): return " \(f.sectionLetter) \(f.filePath)"
        }
    }
}

/// A (section, row) position in the status list, ordered
/// lexicographically — visual selections can span sections.
private struct StatusPos: Comparable {
    let section: Int
    let row: Int

    static func < (lhs: StatusPos, rhs: StatusPos) -> Bool {
        lhs.section < rhs.section || (lhs.section == rhs.section && lhs.row < rhs.row)
    }
}

/// The status list view model: non-empty sections in display order.
/// Rendering derives the header rows from it, and the selection is
/// addressed as (section, row) — a header can never be selected by
/// construction.
private struct StatusList {
    struct Section {
        let kind: StatusSection
        let items: [StatusItem]
    }

    let sections: [Section]

    /// Total screen rows the list occupies: one header per section plus
    /// every item.
    var rowCount: Int {
        sections.reduce(0) { $0 + 1 + $1.items.count }
    }
}

@MainActor
class GitPanelWindow: Window {
    override var availableModes: [WindowMode] { [.menu, .visualLine, .command] }
    /// The owner of the repository state and the door to git: the
    /// panel asks it for nothing but its own actions — the list, the
    /// branch and the root arrive through `gitStatusDidChange()`.
    var git: GitManager?
    private var stagedFiles: [GitFileStatus] = []
    private var unstagedFiles: [GitFileStatus] = []
    private var untrackedFiles: [GitFileStatus] = []
    private var statusList: StatusList = StatusList(sections: [])
    /// Selection as (section index, row within the section) into
    /// `statusList` — never a section header.
    private var selectedSection: Int = 0
    private var selectedRow: Int = 0
    private var scrollOffset: Int = 0
    private var diffLines: [Substring] = []
    private var diffHunks: [DiffHunk] = []
    /// Gutter numbers parallel to `diffLines` (nil — no number: hunk
    /// headers, file headers, metadata): `+` lines carry the new-file
    /// number, `-` the old-file one, context lines the shared one. The
    /// raw `diffLines` stay untouched — yank and patch building must not
    /// see the gutter. Built by the pure `DiffGutter` parser (SwimCore,
    /// unit-tested in Tests/SwimCoreTests).
    private var diffGutter: [DiffGutter.Entry] = []
    private var diffGutterWidth: Int = 4
    private var diffScrollOffset: Int = 0
    private var diffCursorRow: Int = 0
    private var showDiff: Bool = false
    private var diffPath: String = ""
    private var diffStaged: Bool = false
    private var diffUntracked: Bool = false
    /// The file diff's load in flight — an animated wait.
    private let diffWait = SpinnerWait()
    var isDiffLoading: Bool { diffWait.isActive }
    private let diffTask = BackgroundTask<[Substring]>()
    /// The manager's `generation` when the diff shown was asked for. A
    /// status landing re-requests the diff only when the stamp is OLDER
    /// than the request that landed: a diff asked for while that request
    /// was already running carries its number and is the fresher one.
    private var diffGitGeneration = 0

    /// True between `prepareOpen` and the landing of the refresh the
    /// open asked for: the open itself asked for the data, so the
    /// empty body shows no "No changes" — background refreshes of an
    /// already-settled panel (a finished command re-checking a clean
    /// list) keep their stable "No changes".
    private var isOpenLoading = false

    private var pendingY: Bool = false
    /// Visual selection anchor; compared with the current position
    /// lexicographically.
    private var statusVisualStart: StatusPos = StatusPos(section: 0, row: 0)
    private var diffVisualStart: Int = 0
    private var selectionPosition: StatusPos { StatusPos(section: selectedSection, row: selectedRow) }

    /// Runs a git command through the manager, surfacing failures as a
    /// red status-bar message (same channel as editor errors, cleared by
    /// the next key press). Awaited — it runs inside a key's action (see
    /// Window.act).
    @discardableResult
    private func runGit(_ args: [String], stdin: String? = nil) async -> Shell.Result {
        guard let git else { return Shell.Result(stdout: "", stderr: "", exitCode: -1) }
        let result = await git.run(args, stdin: stdin)
        if result.exitCode != 0 {
            var detail = GitOutput.firstLine(ofStderr: result.stderr)
            if detail.isEmpty { detail = "exit code \(result.exitCode)" }
            let command = args.first ?? "?"
            delegate?.reportError("git \(command): \(detail)")
        }
        return result
    }

    /// `--porcelain` paths are repo-root-relative; pathspec magic makes the
    /// same string valid no matter which subdirectory git runs from.
    /// `literal` disables globbing for names containing `*?[]`.
    private func topPathspec(_ path: String) -> String {
        ":(top,literal)\(path)"
    }

    /// A repo-root-relative porcelain path as an absolute one: below the
    /// root the manager's status landed. The rows are only ever read
    /// after a landing, so the root is known wherever a row is acted
    /// on; without one (no repository) the working directory stands in.
    private func absolutePath(_ repoRelativePath: String) -> String {
        let root = git?.status.repoRoot ?? ""
        let base = root.isEmpty ? (git?.workingDirectory ?? "") : root
        return base + "/" + repoRelativePath
    }

    private func deleteFileOnDisk(_ repoRelativePath: String) {
        let path = absolutePath(repoRelativePath)
        do {
            try FileManager.default.removeItem(atPath: path)
        } catch {
            delegate?.reportError("discard: \(error.localizedDescription)")
        }
    }

    override func update() {
        clear()
        if showDiff { drawDiff() } else { drawStatus() }
    }

    /// Screen row of the selected item, mirroring the drawStatus walk
    /// (one header row per section, then its items).
    private func rowForSelectedItem() -> Int? {
        guard statusList.sections.indices.contains(selectedSection) else { return nil }
        var row = contentTop
        for (sectionIdx, section) in statusList.sections.enumerated() {
            row += 1  // section header
            if sectionIdx == selectedSection { return row + selectedRow }
            row += section.items.count
        }
        return nil
    }

    private func drawStatus() {
        // No loading indicators — even a transient spinner/label is a
        // visible flicker. During the open-driven fetch the plate has
        // no branch and the body is blank; the missing parts (the
        // list, the "@ branch") appear in one frame when the fetch
        // lands.
        let branchSuffix = isOpenLoading ? "" : (git?.branchSuffix ?? "")
        let branchLabel = "Git\(branchSuffix)"
        if mode == .visualLine {
            headerPlate = HeaderPlate(text: " [ VISUAL ] \(branchLabel) ", fg: Theme.purple)
        } else {
            headerPlate = HeaderPlate(text: " \(branchLabel) (a: add, d: unstage/discard, D: discard incl. staged, c/C/A: commit / + last msg / amend) ", fg: Theme.orange)
        }
        drawPlate()

        let totalRows = statusList.rowCount
        let visibleHeight = contentHeight
        if totalRows <= visibleHeight {
            scrollOffset = 0
        } else {
            scrollOffset = max(0, min(scrollOffset, totalRows - visibleHeight))
        }

        var row = contentTop - scrollOffset
        for (sectionIdx, section) in statusList.sections.enumerated() {
            drawSectionHeader(section.kind.title, screenRow: row)
            row += 1
            for (itemIdx, item) in section.items.enumerated() {
                if row >= contentTop && row < height {
                    drawItemRow(item, row: row, selected: isSelectedItem(sectionIdx, itemIdx), section: section.kind)
                }
                row += 1
            }
        }

        if statusList.sections.isEmpty {
            if !isOpenLoading {
                // Blank while the open-driven fetch is in flight — the
                // content appears when it lands; "No changes" is only
                // the settled truth.
                drawLine(" No changes", row: max(contentTop, row), fg: Theme.comment)
            }
        }
    }

    /// Fresh-open state: the previous visit's rows must not flash on
    /// screen while the first fetch is in flight — the opening frame
    /// would render the STALE sections (say, commits-only after a
    /// commit) and the landing fetch would then insert the file
    /// sections above them, visibly shoving the list down. The open
    /// path clears the body; the plate drops its "@ branch" until the
    /// fetch lands — the missing parts appear in one frame, with no
    /// transient loading indicators (even a spinner is a flicker).
    /// Action refreshes (`a`/`d`/finished commands) do NOT come
    /// through here — the list stays and updates in place, which is
    /// not a jump.
    func prepareOpen() {
        stagedFiles = []
        unstagedFiles = []
        untrackedFiles = []
        selectedSection = 0
        selectedRow = 0
        scrollOffset = 0
        // A panel closed mid-visual (Ctrl+X skips the Esc exit) must
        // not reopen into [ VISUAL ] over an empty list.
        mode = .menu
        pendingY = false
        isOpenLoading = true
        rebuildStatusList()
    }

    private func drawItemRow(_ item: StatusItem, row: Int, selected: Bool, section: StatusSection) {
        // The tint depends on the mode (visualLine selection rides
        // visualBg); the highlight policy (Cell.highlight) does the
        // mono degradation to reverse video in one place.
        let tint: Color = mode == .visualLine ? Theme.visualBg : Theme.bgHighlight
        let hl = Cell.highlight(selected, tint: tint, base: Theme.bgDark)
        let bg: Color = hl.bg
        switch item {
        case .file(let file):
            let statusText = " \(file.sectionLetter) "
            drawLine(statusText, row: row, col: 0, fg: statusColorFor(file, in: section), bg: bg, bold: true, reverse: hl.reverse)
            let name = file.filePath.prefix(max(0, width - statusText.count))
            drawLine(String(name), row: row, col: statusText.count, fg: selected ? Theme.fg : Theme.fgDark, bg: bg, reverse: hl.reverse)
        }
    }

    private func drawDiff() {
        let title = "DIFF \(diffPath)"

        if isDiffLoading {
            headerPlate = HeaderPlate(text: " \(diffWait.glyph) \(title) ", fg: Theme.blue)
            drawPlate()
            drawCenteredMessage("\(diffWait.glyph) Loading...", fg: Theme.blue)
            return
        }

        if diffLines.isEmpty {
            headerPlate = HeaderPlate(text: " \(title) (empty) ", fg: Theme.comment)
            drawPlate()
            drawCenteredMessage("No changes", fg: Theme.comment, bold: false)
            return
        }

        if mode == .visualLine {
            headerPlate = HeaderPlate(text: " [ VISUAL ] \(title) (y: copy, Esc: cancel) ", fg: Theme.purple)
        } else {
            let hunkHint: String
            if diffUntracked {
                hunkHint = "a: add file, d: delete"
            } else if diffStaged {
                hunkHint = "d: unstage hunk"
            } else {
                hunkHint = "a: stage hunk, d: discard hunk"
            }
            headerPlate = HeaderPlate(text: " \(title) (\(hunkHint), yy: copy, V: visual, Esc: close) ", fg: Theme.fg)
        }
        drawPlate()
        // The shared row loop (Window/DiffPaint.swift) — the same
        // paint the git log window's read-only commit diffs use; the
        // panel's own copy lived here until the second consumer
        // arrived.
        drawDiffRows(
            diffLines: diffLines,
            gutter: diffGutter,
            gutterWidth: diffGutterWidth,
            scrollOffset: diffScrollOffset,
            cursorRow: diffCursorRow,
            visualRange: mode == .visualLine ? diffVisualRange() : nil)
    }

    private func drawSectionHeader(_ text: String, screenRow: Int) {
        guard screenRow >= contentTop && screenRow < height else { return }
        drawLine(" \(text)", row: screenRow, fg: Theme.blue, bold: true)
    }

    /// Letter color follows the shared decoration palette — the
    /// `Theme.*Color` constants, the same ones as the editor gutter and
    /// the explorer names: staged additions stagedColor (teal),
    /// worktree changes unstagedColor (orange), untracked the classic
    /// muted `?`, with `D` in deleteColor on both sides — a deletion
    /// reads on its own — and an unmerged entry (a merge conflict,
    /// shown as `C`) in red on both sides: it demands attention, not
    /// staging.
    private func statusColorFor(_ file: GitFileStatus, in section: StatusSection) -> Color {
        switch section {
        case .staged:
            if file.status == "U" { return Theme.red }
            return file.status == "D" ? Theme.deleteColor : Theme.stagedColor
        case .unstaged:
            if file.status == "U" { return Theme.red }
            return file.status == "D" ? Theme.deleteColor : Theme.unstagedColor
        case .untracked: return Theme.comment
        }
    }

    /// The item under the selection; nil when the list is empty (the
    /// selection is always valid otherwise — headers are not addressable).
    private var selectedItem: StatusItem? {
        item(at: selectionPosition)
    }

    /// True when the item at (section, row) is the selection — or inside
    /// the visual range in visual-line mode.
    private func isSelectedItem(_ sectionIdx: Int, _ itemIdx: Int) -> Bool {
        let position = StatusPos(section: sectionIdx, row: itemIdx)
        if mode == .visualLine {
            let lo = min(statusVisualStart, selectionPosition)
            let hi = max(statusVisualStart, selectionPosition)
            return position >= lo && position <= hi
        }
        return sectionIdx == selectedSection && itemIdx == selectedRow
    }

    /// Moves the selection one item down/up, crossing section borders;
    /// section headers are skipped because only items are addressable.
    private func moveSelection(_ down: Bool) {
        guard statusList.sections.indices.contains(selectedSection) else { return }
        if down {
            if selectedRow + 1 < statusList.sections[selectedSection].items.count {
                selectedRow += 1
            } else if selectedSection + 1 < statusList.sections.count {
                selectedSection += 1
                selectedRow = 0
            }
        } else {
            if selectedRow > 0 {
                selectedRow -= 1
            } else if selectedSection > 0 {
                selectedSection -= 1
                selectedRow = statusList.sections[selectedSection].items.count - 1
            }
        }
        ensureVisible()
        dirty = true
    }

    override func handleKey(_ key: Key) -> Bool {
        if showDiff {
            switch key {
            case .char("j"), .down:
                if diffCursorRow < diffLines.count - 1 {
                    diffCursorRow += 1; ensureDiffCursorVisible(); dirty = true
                }
                pendingY = false
            case .char("k"), .up:
                if diffCursorRow > 0 {
                    diffCursorRow -= 1; ensureDiffCursorVisible(); dirty = true
                }
                pendingY = false
            case .char("a"):
                pendingY = false
                act { await self.addFromDiff() }
            case .char("d"):
                pendingY = false
                act { await self.dropFromDiff() }
            case .char("y"):
                if pendingY {
                    yankDiffLines(diffCursorRow...diffCursorRow)
                    pendingY = false
                } else if mode == .visualLine {
                    yankDiffLines(diffVisualRange())
                    mode = .menu; dirty = true
                } else {
                    pendingY = true
                }
            case .char("V"):
                mode = (mode == .visualLine) ? .menu : .visualLine
                diffVisualStart = diffCursorRow
                pendingY = false; dirty = true
            case .escape:
                if mode == .visualLine { mode = .menu; dirty = true }
                else { closeDiffView() }
                pendingY = false
            default:
                pendingY = false
                return false
            }
            return true
        }

        switch key {
        case .char("j"), .down:
            moveSelection(true)
            pendingY = false
        case .char("k"), .up:
            moveSelection(false)
            pendingY = false
        case .enter:
            mode = .menu; pendingY = false
            showDiffForSelected()
        case .char("a"):
            mode = .menu; pendingY = false
            act { await self.addSelected() }
        case .char("d"):
            mode = .menu; pendingY = false
            act { await self.dropSelected() }
        case .char("D"):
            mode = .menu; pendingY = false
            act { await self.forceDropSelected() }
        case .char("c"):
            mode = .menu; pendingY = false
            act { await self.openCommitAfterMerge() }
        case .char("C"):
            mode = .menu; pendingY = false
            act { await self.openCommitWithLastMessage() }
        case .char("A"):
            mode = .menu; pendingY = false
            act { await self.requestAmend() }
        case .char("y"):
            if pendingY {
                if let item = selectedItem { Terminal.shared.osc52Copy(item.visibleText) }
                pendingY = false
            } else if mode == .visualLine {
                yankSelectedItems()
                mode = .menu; dirty = true
            } else {
                pendingY = true
            }
        case .char("V"):
            mode = (mode == .visualLine) ? .menu : .visualLine
            statusVisualStart = selectionPosition
            pendingY = false; dirty = true
        case .escape:
            if mode == .visualLine { mode = .menu; dirty = true; pendingY = false; return true }
            pendingY = false
            return false
        default:
            pendingY = false
            return false
        }
        return true
    }

    private func ensureVisible() {
        let visibleCount = contentHeight
        let totalRows = statusList.rowCount
        if totalRows <= visibleCount {
            scrollOffset = 0
            return
        }
        if let selectedScreenRow = rowForSelectedItem() {
            if selectedScreenRow < scrollOffset + contentTop {
                // One row of context above the item: for a section's
                // first entry that is its HEADER — pulling the item to
                // the top edge used to strand the header one row above
                // the window (the first section's header stayed hidden
                // after scrolling back to the top).
                scrollOffset = max(0, selectedScreenRow - contentTop - 1)
            } else if selectedScreenRow >= scrollOffset + height {
                scrollOffset = selectedScreenRow - height + 1
            }
        }
    }

    private func showDiffForSelected() {
        switch selectedItem {
        case .file(let file):
            let section = statusList.sections[selectedSection].kind
            runDiff(for: file.filePath,
                    staged: section == .staged,
                    untracked: section == .untracked)
        case nil:
            break
        }
    }

    /// `a` — add: stage the worktree state of the selected file. On an
    /// unmerged (`C`) row in EITHER section this is also "mark
    /// resolved": `git add` writes the resolution into the index and
    /// clears the unmerged stages — the one safe action for a
    /// conflict. On an already-staged row the add is idempotent.
    private func addSelected() async {
        switch selectedItem {
        case .file(let file):
            await runGit(["add", "--", topPathspec(file.filePath)])
        case nil:
            break
        }
        await refreshed()
    }

    /// `d` — drop the change from where it currently lives. Staged
    /// section → unstage (`reset HEAD --`; a staged rename resets both
    /// sides) — the worktree keeps the change. Unstaged → discard
    /// (`checkout --`), untracked → delete from disk. A staged change
    /// cannot be destroyed with THIS key: the destructive half only
    /// exists where the change is NOT in the index yet —
    /// discard-after-unstage is the explicit two-step (`D` is the
    /// deliberate one-press exception, see forceDropSelected).
    private func dropSelected() async {
        let section = statusList.sections.indices.contains(selectedSection)
            ? statusList.sections[selectedSection].kind : nil
        switch selectedItem {
        case .file(let file):
            switch section {
            case .staged:
                var paths = [topPathspec(file.filePath)]
                if file.status == "R", let old = file.origPath {
                    paths.insert(topPathspec(old), at: 0)
                }
                await runGit(["reset", "HEAD", "--"] + paths)
            case .unstaged:
                if await runGit(["checkout", "--", topPathspec(file.filePath)]).exitCode == 0 {
                    notifyBufferReload(file.filePath)
                }
            case .untracked:
                deleteFileOnDisk(file.filePath)
            case nil:
                break
            }
        case nil:
            break
        }
        await refreshed()
        dirty = true
    }

    /// `D` — discard outright, bypassing the unstage half-step: the
    /// change dies wherever it lives, index AND worktree at once. The
    /// deliberate one-press exception to `d`'s staged protection —
    /// Shift is the force modifier of the family (`:q!`, `w!`): hard
    /// to hit by accident, honest about the consequence when it lands.
    /// The per-status plumbing (all verified against live git):
    /// a staged plain change (M/D) restores index AND worktree from HEAD
    /// (`checkout HEAD --`: a staged modification reverts, a staged
    /// deletion resurrects the file); a staged ADDITION and the new
    /// side of a staged rename/copy are REMOVED from index and disk
    /// (`rm -f` — HEAD knows no such path, checkout would refuse with
    /// a pathspec error); a staged rename ALSO restores its old side
    /// from HEAD (the rm only runs after the restore succeeded — a
    /// failed checkout must not strand the change's only copy). A
    /// file that is ALSO worktree-modified is wiped on both levels by
    /// the same checkout. Unstaged and untracked rows behave exactly
    /// like `d` — the destructive half was already theirs. A checkout
    /// that rewrites the file notifies clean tabs to reload; `rm -f`
    /// deletes from disk (an open tab keeps the buffer — vim
    /// semantics, `:w` recreates). An unmerged (`C`) row resolves to
    /// HEAD's side from EITHER section — `checkout --` refuses
    /// unmerged paths, and D's contract is discard-anywhere (plain `d`
    /// keeps showing that refusal from the unstaged side — unchanged).
    /// A fast double-press re-fires on the stale row before the
    /// refresh lands — safe by design: checkouts no-op silently,
    /// `rm -f`/file deletion report a visible error (the same class
    /// `d`'s untracked delete always had); the cursor is deliberately
    /// NOT advanced synchronously the way the diff view clears its
    /// hunks — advancing would let a stray second press destroy the
    /// NEXT row, a footgun no confirmation could undo. In the diff
    /// view `D` is a no-op: hunk-level surgery stays `d`'s, per-hunk
    /// force-discard would need reverse-apply against BOTH trees — a
    /// separate feature.
    private func forceDropSelected() async {
        let section = statusList.sections.indices.contains(selectedSection)
            ? statusList.sections[selectedSection].kind : nil
        switch selectedItem {
        case .file(let file):
            switch section {
            case .staged:
                switch file.status {
                case "A", "C":
                    await runGit(["rm", "-f", "--", topPathspec(file.filePath)])
                case "R":
                    if let old = file.origPath,
                       await runGit(["checkout", "HEAD", "--", topPathspec(old)]).exitCode == 0 {
                        notifyBufferReload(old)
                        await runGit(["rm", "-f", "--", topPathspec(file.filePath)])
                    }
                default:
                    if await runGit(["checkout", "HEAD", "--", topPathspec(file.filePath)]).exitCode == 0 {
                        notifyBufferReload(file.filePath)
                    }
                }
            case .unstaged:
                // An unmerged row lives in BOTH sections; `checkout --`
                // refuses unmerged paths (plain `d` shows that refusal —
                // untouched), but D's contract is discard-anywhere: the
                // conflict resolves to HEAD's side from either section,
                // symmetric with the staged branch above.
                if file.status == "U" {
                    if await runGit(["checkout", "HEAD", "--", topPathspec(file.filePath)]).exitCode == 0 {
                        notifyBufferReload(file.filePath)
                    }
                } else if await runGit(["checkout", "--", topPathspec(file.filePath)]).exitCode == 0 {
                    notifyBufferReload(file.filePath)
                }
            case .untracked:
                deleteFileOnDisk(file.filePath)
            case nil:
                break
            }
        case nil:
            break
        }
        await refreshed()
        dirty = true
    }

    /// The commit message `c` opens with: during a merge (MERGE_HEAD
    /// alive) git has already prepared it (`--git-path MERGE_MSG` —
    /// "Merge branch 'x'"); concluding the merge is then edit-and-
    /// save. Git's comment lines (the "# Conflicts:" block) are
    /// annotations, not message — stripped. Outside a merge: empty.
    private func preparedCommitMessage() async -> String {
        guard let git, await git.run(["rev-parse", "-q", "--verify", "MERGE_HEAD"]).exitCode == 0 else {
            return ""
        }
        let path = await git.run(["rev-parse", "--git-path", "MERGE_MSG"])
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, !path.hasPrefix("fatal"),
              let text = FileReader.text(at: path) else {
            return ""
        }
        return text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.hasPrefix("#") }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func runDiff(for path: String, staged: Bool, untracked: Bool) {
        guard let git else { return }
        let args: [String]
        if untracked {
            args = ["diff", "--no-index", "/dev/null", path]
        } else if staged {
            args = ["diff", "--cached", "--", topPathspec(path)]
        } else {
            args = ["diff", "--", topPathspec(path)]
        }

        diffPath = path
        diffStaged = staged
        diffUntracked = untracked
        diffLines = []
        diffHunks = []
        diffGutter = []
        diffGutterWidth = 4
        diffScrollOffset = 0
        diffCursorRow = 0
        diffWait.begin(shownBy: self)
        showDiff = true
        mode = .menu
        pendingY = false
        dirty = true

        // Asked under the status request now running: the next landing
        // re-requests this diff only if the stamp is older than the
        // request that lands (see gitStatusDidChange) — a diff asked for
        // while a request is in flight is fresher than its landing.
        diffGitGeneration = git.generation
        let directory = git.workingDirectory
        let root = git.status.repoRoot
        diffTask.start({
            // `--no-index` takes file operands (not pathspecs) — resolve
            // them from the repo root so repo-root-relative paths work
            // and the diff header stays root-relative. The root is the
            // status landing's: a diff is only ever asked for a row that
            // landing brought.
            // Shown, not parsed: `gitReadablePaths` keeps a non-ASCII
            // name readable in the header lines. The hunk patches built
            // from these lines go to `git apply` through the door
            // without the pair — it takes a raw header all the same.
            let dir = untracked && !root.isEmpty ? root : directory
            let result = await git.run(gitReadablePaths + args, workDir: dir)
            return result.combined.split(separator: "\n", omittingEmptySubsequences: false)
        }, delivering: diffLanded)
    }

    /// Annotates the loaded diff with gutter numbers via the pure
    /// `DiffGutter` parser (SwimCore) — see its doc comment and
    /// DiffGutterTests for the format rules and edge cases.
    private func parseDiffGutter() {
        let parsed = DiffGutter.parse(diffLines)
        diffGutter = parsed.entries
        diffGutterWidth = parsed.width
    }

    private func parseHunks() -> [DiffHunk] {
        var hunks: [DiffHunk] = []
        var currentHeader: Int? = nil
        for (i, line) in diffLines.enumerated() {
            if line.hasPrefix("@@") {
                if let h = currentHeader {
                    hunks.append(DiffHunk(headerLine: h, contentEnd: i))
                }
                currentHeader = i
            }
        }
        if let h = currentHeader {
            hunks.append(DiffHunk(headerLine: h, contentEnd: diffLines.count))
        }
        return hunks
    }

    private func activeHunkIndex() -> Int? {
        for (i, hunk) in diffHunks.enumerated() {
            if diffCursorRow >= hunk.headerLine && diffCursorRow < hunk.contentEnd {
                return i
            }
        }
        return nil
    }

    private func buildPatchForHunk(_ hunk: DiffHunk) -> String {
        guard let firstHunk = diffHunks.first else { return "" }
        var patch = ""
        for i in 0..<firstHunk.headerLine {
            patch += diffLines[i] + "\n"
        }
        for i in hunk.headerLine..<hunk.contentEnd {
            patch += diffLines[i] + "\n"
        }
        return patch
    }

    /// `a` in a diff — add: stage the active hunk (`apply --cached`)
    /// or the whole untracked file. On a STAGED diff the hunk is
    /// already in the index — nothing to add, a quiet no-op.
    private func addFromDiff() async {
        guard !diffPath.isEmpty, !diffStaged else { return }

        if diffUntracked {
            await runGit(["add", "--", topPathspec(diffPath)])
        } else if let hunkIdx = activeHunkIndex() {
            let patch = buildPatchForHunk(diffHunks[hunkIdx])
            guard !patch.isEmpty else { return }
            await runGit(["apply", "--cached"], stdin: patch)
        }

        // The action ends on the fresh status list; the open diff is
        // decided against it right here, and the landing does not decide
        // it a second time for an action that is waiting (see
        // gitStatusDidChange).
        await refreshed()
        reloadOpenDiff()
    }

    /// `d` in a diff — drop the hunk from where it lives: a STAGED
    /// diff unstages it (reverse-apply against the index only — the
    /// worktree keeps the change; discarding it fully is the explicit
    /// second `d` from the unstaged diff), an unstaged diff discards it
    /// from the worktree (reverse-apply + reload of clean editor
    /// tabs), an untracked file is deleted from disk.
    private func dropFromDiff() async {
        guard !diffPath.isEmpty else { return }

        if diffUntracked {
            deleteFileOnDisk(diffPath)
            closeDiffView()
            await refreshed()
            return
        }

        guard let hunkIdx = activeHunkIndex() else { return }
        let patch = buildPatchForHunk(diffHunks[hunkIdx])
        guard !patch.isEmpty else { return }
        if diffStaged {
            await runGit(["apply", "--reverse", "--cached"], stdin: patch)
        } else {
            if await runGit(["apply", "--reverse"], stdin: patch).exitCode == 0 {
                notifyBufferReload(diffPath)
            }
        }

        await refreshed()
        reloadOpenDiff()
    }

    /// `c`: the commit editor on the message git prepared for a merge in
    /// progress (empty outside one).
    private func openCommitAfterMerge() async {
        let shown = visible
        openCommit(amend: false, amendTarget: "", prefill: await preparedCommitMessage(), shown: shown)
    }

    /// `C`: the commit editor on HEAD's message, for a follow-up commit.
    private func openCommitWithLastMessage() async {
        let shown = visible
        openCommit(amend: false, amendTarget: "", prefill: await git?.commitMessage() ?? "", shown: shown)
    }

    /// `A` — amend HEAD: the commit window opens with the last
    /// commit's message (what `git commit --amend` would show in the
    /// CLI editor) and `:w` runs `git commit --amend` instead of a new
    /// commit; the plate names the target — `Amend @ <hash> branch` —
    /// so the rewrite is visible while typing (the hash is the stdout
    /// of the very verify probe below, truncated to the panel's 7-char
    /// convention — no extra subprocess). Refused upfront wherever git
    /// itself would refuse — the status bar says so BEFORE the typing,
    /// because the commit funnel closes the window when `:w` fires: a
    /// late git refusal ("You are in the middle of a … -- cannot
    /// amend") would eat the typed message. Blocked states: no HEAD (a
    /// fresh repository has nothing to amend) and an in-progress
    /// operation that owns the next commit — merge, cherry-pick,
    /// revert (`c` concludes each). A rebase `edit` stop is
    /// deliberately NOT in the list: amending there IS the standard
    /// rebase workflow, and git allows it.
    private func requestAmend() async {
        let shown = visible
        guard let git else { return }
        let head = await git.run(["rev-parse", "-q", "--verify", "HEAD"])
        guard head.exitCode == 0 else {
            delegate?.reportError("amend: no commits yet")
            return
        }
        let blockingOperations = [
            (ref: "MERGE_HEAD", name: "merge"),
            (ref: "CHERRY_PICK_HEAD", name: "cherry-pick"),
            (ref: "REVERT_HEAD", name: "revert"),
        ]
        for op in blockingOperations
        where await git.run(["rev-parse", "-q", "--verify", op.ref]).exitCode == 0 {
            delegate?.reportError("amend: finish the \(op.name) first (c concludes it)")
            return
        }
        openCommit(amend: true,
                         amendTarget: head.stdout.prefix(7).trimmingCharacters(in: .whitespaces),
                         prefill: await git.commitMessage() ?? "", shown: shown)
    }

    /// Opens the commit editor with the message a fetch brought. The fetch
    /// took time: a panel closed meanwhile must not pop it up late — the
    /// panel must be shown as it was when the key was pressed.
    private func openCommit(amend: Bool, amendTarget: String, prefill: String, shown: Bool) {
        guard visible == shown else { return }
        delegate?.requestCommitMessage(prefill: prefill, amend: amend, amendTarget: amendTarget)
    }

    /// Notifies the app that a discard rewrote a working-tree file — a
    /// clean editor tab for it reloads from disk (see
    /// `Application.fileChangedOnDisk`). The repository is not read for
    /// it there: every action that comes here ends on `refreshed()`, and
    /// that one reading carries the reloaded tab (one trigger, one
    /// reading).
    private func notifyBufferReload(_ repoRelativePath: String) {
        delegate?.fileChangedOnDisk(absolutePath(repoRelativePath))
    }

    private func ensureDiffCursorVisible() {
        let visibleLines = contentHeight
        if diffCursorRow < diffScrollOffset {
            diffScrollOffset = diffCursorRow
        } else if diffCursorRow >= diffScrollOffset + visibleLines {
            diffScrollOffset = diffCursorRow - visibleLines + 1
        }
    }

    private func diffVisualRange() -> ClosedRange<Int> {
        let lo = min(diffVisualStart, diffCursorRow)
        let hi = max(diffVisualStart, diffCursorRow)
        return lo...hi
    }

    private func yankDiffLines(_ range: ClosedRange<Int>) {
        guard range.lowerBound >= 0, range.upperBound < diffLines.count else { return }
        var text = ""
        for i in range {
            text += diffLines[i] + "\n"
        }
        Terminal.shared.osc52Copy(text)
    }

    /// Yanks every item between the visual anchor and the selection.
    private func yankSelectedItems() {
        let lo = min(statusVisualStart, selectionPosition)
        let hi = max(statusVisualStart, selectionPosition)
        var text = ""
        for (sectionIdx, section) in statusList.sections.enumerated() {
            for (itemIdx, item) in section.items.enumerated() {
                let position = StatusPos(section: sectionIdx, row: itemIdx)
                if position >= lo && position <= hi {
                    text += item.visibleText + "\n"
                }
            }
        }
        if !text.isEmpty { Terminal.shared.osc52Copy(text) }
    }

    /// Rebuilds the status list from the data arrays — the single
    /// composition point, called once they change (a status landing,
    /// an open). Both the
    /// selection and the visual anchor are re-resolved through one
    /// shared pure policy (`SectionedListSelection`, SwimCore —
    /// tested): a position follows its entry within its section and
    /// holds its row when the entry moves away, so stage/unstage can
    /// be repeated without the cursor chasing files across sections.
    /// A vanished section falls back to index clamping (selection) or
    /// collapsing onto the selection (visual anchor).
    private func rebuildStatusList() {
        let sections: [StatusList.Section] = [
            .init(kind: .staged, items: stagedFiles.map(StatusItem.file)),
            .init(kind: .unstaged, items: unstagedFiles.map(StatusItem.file)),
            .init(kind: .untracked, items: untrackedFiles.map(StatusItem.file)),
        ].filter { !$0.items.isEmpty }

        // Capture before replacing the list — the old sections are the
        // only place where the current positions' kinds still live.
        let selectionIdentity = selectedItem?.identity
        let selectionKind = kind(ofSectionAt: selectedSection)
        let anchor = statusVisualStart
        let anchorIdentity = item(at: anchor)?.identity
        let anchorKind = kind(ofSectionAt: anchor.section)
        statusList = StatusList(sections: sections)

        let resolved = sections.map {
            SectionedListSelection.Section(key: $0.kind, identities: $0.items.map(\.identity))
        }
        if !sections.isEmpty {
            if let held = SectionedListSelection.resolve(
                identity: selectionIdentity, sectionKey: selectionKind,
                row: selectedRow, sections: resolved) {
                selectedSection = held.section
                selectedRow = held.row
            } else {
                selectedSection = min(selectedSection, sections.count - 1)
                selectedRow = min(selectedRow, sections[selectedSection].items.count - 1)
            }
        }
        if mode == .visualLine {
            statusVisualStart = SectionedListSelection.resolve(
                identity: anchorIdentity, sectionKey: anchorKind,
                row: anchor.row, sections: resolved)
                .map { StatusPos(section: $0.section, row: $0.row) } ?? selectionPosition
        }
        // A held row can land off-screen when sections above shifted;
        // the draw-time clamp only bounds scrollOffset, it does not
        // track the selection.
        ensureVisible()
        dirty = true
    }

    private func kind(ofSectionAt index: Int) -> StatusSection? {
        statusList.sections.indices.contains(index) ? statusList.sections[index].kind : nil
    }

    private func item(at pos: StatusPos) -> StatusItem? {
        guard statusList.sections.indices.contains(pos.section) else { return nil }
        let section = statusList.sections[pos.section]
        guard section.items.indices.contains(pos.row) else { return nil }
        return section.items[pos.row]
    }

    /// Returns from the diff view to the status list — the one way the
    /// view closes, whoever closes it: a reopened panel (a diff left open
    /// at close time must not show stale content), a refresh that found
    /// the view no longer applies (`reloadOpenDiff`), a diff that came
    /// back empty, a deleted untracked file. The list is met in menu
    /// mode: a visual range belonged to the diff that is gone.
    func closeDiffView() {
        guard showDiff else { return }
        showDiff = false
        mode = .menu
        diffCursorRow = 0
        diffScrollOffset = 0
        dirty = true
    }

    /// Re-requests an open FILE diff after a status landing — the
    /// index or worktree may have changed under it (branch switch,
    /// pull, terminal command). Called only for a diff older than the
    /// status request that landed: the landing compares the manager's
    /// generation with the one this diff stamped itself with, and a
    /// diff asked for while the request was in flight is by definition
    /// fresher — a hunk action re-ran it right after triggering the
    /// refresh, or the user opened one while the refresh was running. A
    /// diff that comes back empty (the file became clean) closes itself
    /// when it lands.
    private func reloadOpenDiff() {
        guard showDiff, !diffPath.isEmpty else { return }
        // An untracked file gone from the fresh status cannot be
        // diffed: `--no-index` answers with an access error (not an
        // empty diff), which the empty-diff auto-close would never
        // catch — close the view instead of rendering the error.
        if diffUntracked && !untrackedFiles.contains(where: { $0.filePath == diffPath }) {
            closeDiffView()
            return
        }
        runDiff(for: diffPath, staged: diffStaged, untracked: diffUntracked)
    }

    /// A fresh status landed — the manager told the application, the
    /// application tells the panel, shown or hidden (an action of the
    /// panel may be waiting on it): the list is rebuilt from it, and an
    /// open diff is re-requested against it.
    func gitStatusDidChange() {
        guard let git else { return }
        isOpenLoading = false
        stagedFiles = git.status.staged
        unstagedFiles = git.status.unstaged
        untrackedFiles = git.status.untracked
        rebuildStatusList()
        // The status may describe a world that changed under an open
        // diff (branch switch, pull, terminal command) — re-request it
        // instead of showing stale lines. Only a diff older than this
        // status request: one asked for while the request was already
        // running (the stamps are equal) is fresher than its landing by
        // definition. Not for an action that waits for this landing: a
        // hunk action re-requests its diff itself, and the same diff is
        // not loaded twice. Nor for a hidden panel: a reopen closes the
        // diff view anyway, so the re-request would be spent on a screen
        // nobody sees.
        if refreshWaiter == nil, diffGitGeneration != git.generation, visible {
            reloadOpenDiff()
        }
        dirty = true
        delegate?.requestRender()
        // An action that asked for this refresh is waiting to end on it.
        refreshWaiter?.resume()
        refreshWaiter = nil
    }

    /// Who waits for the status landing (an action, see `refreshed()`).
    private var refreshWaiter: CheckedContinuation<Void, Never>?

    /// Asks the manager to re-read the repository and returns once the
    /// fresh status has landed. A key's action ends here: the window
    /// takes keys again only on the fresh list, and the next key acts on
    /// what the action changed.
    private func refreshed() async {
        guard let git else { return }
        git.refresh()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            refreshWaiter = continuation
        }
    }

    /// The file diff's result — only while this diff is the one loading.
    private func diffLanded(_ lines: [Substring]) {
        guard isDiffLoading else { return }
        diffLines = lines
        diffHunks = parseHunks()
        parseDiffGutter()
        diffWait.end()
        // A diff that comes back empty (the file became clean) closes
        // itself when it lands.
        if diffLines.isEmpty { closeDiffView() }
        dirty = true
        delegate?.requestRender()
    }

}

import Foundation
import SwimCore

/// Where git is: the one spelling of the path every git child of the
/// editor runs (a test stands a script in its place).
let gitExecutable = "/usr/bin/git"

/// What the two commands whose output the user READS with its paths
/// carry — the panel's diff and the log's `git show`: git's own switch
/// that stops it from spelling a non-ASCII path as a C string of octal
/// escapes. Every output swim PARSES is read in git's machine format
/// (`-z`) instead, where nothing is quoted; this pair is for the
/// outputs it only shows, and it stays OFF the one-shot door: no
/// parser, and no scripted stand-in in the tests, ever sees it. A name
/// with a double quote in it git quotes regardless — its own rule.
let gitReadablePaths = ["-c", "core.quotePath=false"]

/// How every one-shot git command of the manager goes out: with git's
/// global option that forbids OPTIONAL locks. A background `git status`
/// otherwise refreshes the index under a commit or a checkout running at
/// that very moment and fails it with `index.lock: File exists` —
/// measured: 2 of 40 checkouts racing a status, none with the option.
/// A lock a command needs for its own work (`add`, `commit`) it still
/// takes.
private func gitCommand(_ executable: String, _ args: [String], in directory: String?, stdin: String? = nil) async -> Shell.Result {
    await Shell.run(executable: executable, args: ["--no-optional-locks"] + args, workDir: directory, stdin: stdin)
}

/// One row of the git panel's status list.
struct GitFileStatus: Equatable, Sendable {
    let status: String
    let filePath: String
    let staged: Bool
    /// Original path for staged renames/copies (`R`/`C`); nil otherwise.
    let origPath: String?

    /// The panel row letter: staged rows speak `A` (everything in the
    /// index is added to the next commit) — except a staged DELETION,
    /// which keeps `D`: an "A" on a removed file would be a lie — and
    /// an UNMERGED entry (a merge conflict: `UU`), which speaks `C`
    /// in BOTH sections: it is not an addition nor a plain change but
    /// a conflict waiting for resolution (`U` would read as
    /// "unstaged"); unstaged rows otherwise show their real worktree
    /// letter (`M`/`D`); untracked keeps the classic `?`. One source
    /// of truth for the rendered row and the `yy` yank text.
    var sectionLetter: Character {
        if status == "?" { return "?" }
        if status == "U" { return "C" }
        if staged { return status == "D" ? "D" : "A" }
        return Character(status)
    }
}

/// The repository as one refresh found it: the answer to three
/// sequential questions — HEAD (its commit and its branch), the root,
/// the status list.
struct GitStatus: Sendable, Equatable {
    /// What `rev-parse --abbrev-ref HEAD` answered: the branch's name,
    /// `HEAD` on a detached HEAD. Nil — no repository, a branch without
    /// commits, or nothing read yet. The EXIT CODE decides: on a branch
    /// without commits git exits 128 and still prints `HEAD` on the way
    /// out, and that is no branch to name.
    var branch: String?
    /// The commit HEAD names. Nil wherever `branch` is.
    var commit: String?
    /// Absolute, as git reports it; "" when there is no repository.
    var repoRoot: String = ""
    var staged: [GitFileStatus] = []
    var unstaged: [GitFileStatus] = []
    var untracked: [GitFileStatus] = []

    /// Nothing read yet — no branch, no root, empty lists.
    init() {}

    /// The three lists of a `status --porcelain -z` output, parsed
    /// through the shared SwimCore `Porcelain` parser (NUL fields, raw
    /// paths, rename/copy orig-path consumption).
    init(commit: String?, branch: String?, repoRoot: String, statusOutput: String) {
        self.init()
        self.commit = commit
        self.branch = branch
        self.repoRoot = repoRoot
        for entry in Porcelain.parse(statusOutput) {
            if entry.x != " " && entry.x != "?" {
                staged.append(GitFileStatus(
                    status: String(entry.x), filePath: entry.path, staged: true,
                    origPath: entry.x == "R" || entry.x == "C" ? entry.origPath : nil))
            }
            if entry.y != " " && entry.y != "?" {
                unstaged.append(GitFileStatus(
                    status: String(entry.y), filePath: entry.path, staged: false, origPath: nil))
            }
            if entry.x == "?" && entry.y == "?" {
                untracked.append(GitFileStatus(
                    status: "?", filePath: entry.path, staged: false, origPath: nil))
            }
        }
    }

    /// Where HEAD is — its commit and its branch — by ONE question,
    /// `rev-parse HEAD --abbrev-ref HEAD`: the first argument answers
    /// with the hash, the second (the flag is read after it) with the
    /// branch's name, `HEAD` on a detached HEAD. Nil for both where git
    /// refuses (exit 128: a branch without commits, no repository). The
    /// status stage and the arrival probe both read HEAD here, so they
    /// can never disagree about it.
    @concurrent
    static func head(in directory: String, executable: String) async -> (commit: String?, branch: String?) {
        let answer = await gitCommand(executable, ["rev-parse", "HEAD", "--abbrev-ref", "HEAD"], in: directory)
        guard answer.exitCode == 0 else { return (nil, nil) }
        let lines = answer.stdout.split(separator: "\n", omittingEmptySubsequences: true)
        let commit = lines.first.map(String.init) ?? ""
        let branch = lines.dropFirst().first.map(String.init) ?? ""
        return (commit.isEmpty ? nil : commit, branch.isEmpty ? nil : branch)
    }

    /// Asks the three questions in order. Every surface reads this one
    /// answer for the branch, so the panel, the log and the status bar
    /// can never disagree about it. Outside a repository every answer
    /// is empty — the status of "nothing here", not an error.
    @concurrent
    static func read(in directory: String, executable: String) async -> GitStatus {
        let head = await head(in: directory, executable: executable)
        let top = await gitCommand(executable, ["rev-parse", "--show-toplevel"], in: directory)
        let status = await gitCommand(executable, ["status", "--porcelain", "-z"], in: directory)
        return GitStatus(
            commit: head.commit,
            branch: head.branch,
            // -z: NUL-separated entries with raw (unquoted, unescaped)
            // paths — Cyrillic and other non-ASCII paths stay intact.
            repoRoot: top.exitCode == 0 ? top.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : "",
            statusOutput: status.stdout)
    }
}

/// What the editor and the trees show of git: the worktree's line
/// totals, the marks of the explorer rows, and the line-level status of
/// one file — the one the owner named when it asked. A value type of
/// plain data: it is computed off the main actor and lands there whole.
struct GitDecorations: Sendable, Equatable {
    var added = 0
    var deleted = 0
    var fileAdded = 0
    var fileDeleted = 0
    /// The file the line-level status below was computed for (the
    /// active file at request time); the result is applied to its
    /// tab even if the user switched away mid-fetch.
    var filePath: String?
    var fileIsNew = false
    var fileStaged: Set<Int> = []
    var fileUnstaged: Set<Int> = []
    /// Explorer name marks by absolute path (the explorer's own view
    /// of the tree), classified by the shared SwimCore
    /// `GitChangeClass`: every changed FILE, and every directory below
    /// the tree's root with a change under it — the strongest class of
    /// what it holds (`GitChangeClass.foldedIntoDirectories`).
    var marks: [String: GitChangeClass] = [:]

    /// Reads the decorations of `filePath` below `root`, in `dir`. Only
    /// ever called for a repository with a HEAD: nothing here is defined
    /// without one (`diff HEAD` refuses, and the caller gates).
    @concurrent
    static func read(in dir: String, root: String, executable: String, inspecting filePath: String?) async -> GitDecorations {
        var stats = GitDecorations()

        // Two coordinate systems meet here: git reports repo-root-
        // relative paths (root — as git resolves it, possibly past a
        // symlinked cwd), while the explorer tree and editor paths
        // live in the user's view of `dir`. Marks are keyed in the
        // explorer's view — dir + the path's remainder below dir —
        // so both a subdirectory root and a symlinked root resolve;
        // the fallback (dir not under root) keys by the repo path.
        // The physical spellings come from the one resolver.
        let realRoot = PathResolver.real(root)
        let realDir = PathResolver.real(dir)
        // The starting directory's path below the repository root —
        // "" when it IS the root, nil when it lies outside the
        // repository (the fallback: the keys follow the repo paths).
        let dirBelowRoot: String? = realDir == realRoot
            ? "" : TreePath.subpath(of: realDir, under: realRoot)

        // The prefix every key is built on — the tree's root as its
        // rows spell it: the starting directory where it lies in the
        // repository, the repository root in the fallback. ONE name
        // for the keys and for the directory fold after the loop: the
        // two cannot drift apart.
        let base = dirBelowRoot == nil ? root : dir
        // The open file the way git spells it: its path below the
        // repository root, resolved through symlinks first (git's root
        // is the resolved one), the view-relative fallback covering
        // roots git reports verbatim; nil without a file to inspect or
        // outside the repository. ONE conversion for everything that
        // asks whether a repository path IS this file — the numstat
        // line, the porcelain entry, the diff pathspec below.
        let inspected: String? = filePath.flatMap {
            TreePath.subpath(of: PathResolver.real($0), under: realRoot)
                ?? TreePath.subpath(of: $0, under: root)
        }

        // The worktree's line totals, and the open file's own figures
        // from the record that names it. Read with `-z` (`Numstat`):
        // without it git quotes every non-ASCII path, and the record
        // would never name the file it describes.
        let numstat = await gitCommand(executable, ["diff", "HEAD", "--numstat", "-z"], in: dir)
        for entry in Numstat.parse(numstat.stdout) {
            stats.added += entry.added
            stats.deleted += entry.deleted
            if entry.path == inspected {
                stats.fileAdded = entry.added
                stats.fileDeleted = entry.deleted
            }
        }

        // Full status through the shared SwimCore parser: feeds the
        // explorer name marks (every changed file) and the open
        // file's XY class. Porcelain paths are repo-root-relative;
        // `--untracked-files=all` lists each file inside an
        // untracked directory instead of the collapsed `?? dir/`
        // entry — the tree shows files; a directory's mark is folded
        // from theirs below.
        let porcelain = await gitCommand(executable,
                                         ["status", "--porcelain", "-z", "--untracked-files=all"],
                                         in: dir).stdout

        var openXY: (x: Character, y: Character)?
        for entry in Porcelain.parse(porcelain) {
            // The entry's path below the tree's root — nil when the
            // entry lies elsewhere in the repository, not in the tree;
            // the repository root itself and the fallback take the
            // repo path as it is.
            let below: String?
            if let dirBelowRoot, !dirBelowRoot.isEmpty {
                below = TreePath.subpath(of: entry.path, under: dirBelowRoot)
            } else {
                below = entry.path
            }
            let key = below.map { TreePath.join(base, $0) }
            if let inspected, entry.path == inspected {
                openXY = (entry.x, entry.y)
            }
            if let key, let cls = entry.changeClass {
                stats.marks[key] = cls
            }
        }

        // The directories take the strongest class of what changed
        // below them: a collapsed, never-listed one shows that the way
        // down to a change starts here.
        stats.marks = GitChangeClass.foldedIntoDirectories(stats.marks, below: base)

        guard let filePath else { return stats }
        stats.filePath = filePath
        // The pathspec below is the open file's own repository path.
        guard let inspected else { return stats }

        // Green in its entirety only when untracked — a staged add
        // is staged through and through (the cached diff covers the
        // whole file), AM keeps its unstaged hunks on the staged base.
        let isNewFile = openXY != nil && openXY!.x == "?" && openXY!.y == "?"
        stats.fileIsNew = isNewFile

        // Untracked files never appear in `git diff` — for the open
        // file show its whole content as additions: its line count,
        // the number git itself reports once the file is staged (a
        // final newline ends the last line, it does not open another —
        // counting it made a four-line file read `+5`).
        if let xy = openXY, xy.x == "?" && xy.y == "?",
           let text = FileReader.text(at: filePath),
           !text.isEmpty {
            stats.fileAdded = text.split(separator: "\n", omittingEmptySubsequences: false).count
                - (text.hasSuffix("\n") ? 1 : 0)
        }

        // Line-level hunks for the gutter. Unstaged (working tree vs
        // index) is always fetched — a staged add can carry worktree
        // edits on top (AM). Staged hunks are fetched for everything
        // tracked-or-staged; only an untracked file is green in its
        // entirety.
        let spec = ":(top,literal)" + inspected
        stats.fileUnstaged = HunkLines.changedLines(
            await gitCommand(executable, ["diff", "--unified=0", "--", spec], in: dir)
                .stdout.split(separator: "\n", omittingEmptySubsequences: false))
        if !isNewFile {
            stats.fileStaged = HunkLines.changedLines(
                await gitCommand(executable, ["diff", "--cached", "--unified=0", "--", spec], in: dir)
                    .stdout.split(separator: "\n", omittingEmptySubsequences: false))
        }
        return stats
    }
}

/// Who is told that the repository state moved. The application takes
/// the landings and fans them out to the windows.
@MainActor
protocol GitManagerDelegate: AnyObject {
    /// A fresh status landed: the branch, the repository root, the
    /// three lists.
    func gitStatusDidChange(_ git: GitManager)
    /// The decorations landed: the trees' marks, the open file's line
    /// status and numbers, the worktree's totals.
    func gitDecorationsDidChange(_ git: GitManager)
}

/// The one owner of what swim knows about a repository, and the one
/// door to its git. No window asks git for state on its own: the
/// status bar's branch, the panel's list, the log's plate and the
/// explorer's marks all read what landed here last, so they cannot
/// disagree — they used to, each having asked the same question its
/// own way.
///
/// The state is read in two stages, because two different consumers
/// wait differently:
///
/// - the status (branch, root, list) is what a git panel's action
///   ends on. It stays the three questions it always was, so pressing
///   `a` costs what it cost.
/// - the decorations (line totals, tree marks, one file's hunks) ride
///   behind it on the same fresh status, and nobody waits for them.
///
/// `refresh` is for "the world may have changed", `inspect` for "the
/// active file did" — a tab switch re-reads the decorations alone and
/// leaves the panel's list, its open diff and the branch alone: a tab
/// switch is no world event. What went on OUTSIDE swim is the arrival
/// sweep's business (`refreshIfHeadMoved`): one cheap question, and a
/// full reading only when the answer moved.
@MainActor
final class GitManager {
    let workingDirectory: String
    /// The program the one-shot commands run: git. A test stands a
    /// script in its place.
    let executable: String
    weak var delegate: GitManagerDelegate?

    private(set) var status = GitStatus()
    private(set) var decorations = GitDecorations()
    /// True once a status has landed. Before it nothing is known: the
    /// boot's own reading is on its way, and it is the first arrival's
    /// answer (`refreshIfHeadMoved`).
    private var hasLanded = false

    /// The file the decorations are computed for: the active file at
    /// the latest request of either kind. The decorations stage reads
    /// it when it STARTS — after the status landing — so a tab switch
    /// during a refresh wins over the path the refresh was asked with.
    private var inspectedPath: String?

    /// Newest-wins, one slot per stage (`BackgroundTask`). Overlapping
    /// requests are safe without call-site bookkeeping.
    private let statusTask = BackgroundTask<GitStatus>()
    private let decorationTask = BackgroundTask<GitDecorations>()
    /// The arrival probe: one question at a time, the latest answer the
    /// one that counts.
    private let headTask = BackgroundTask<(commit: String?, branch: String?)>()

    init(workingDirectory: String, executable: String = gitExecutable) {
        self.workingDirectory = workingDirectory
        self.executable = executable
    }

    // MARK: - What the windows read

    var branch: String? { status.branch }
    /// The ` @ branch` a plate ends with — nothing where there is no
    /// branch to name (no repository, a branch without commits). The
    /// panel's, the log's and the commit editor's plates share it.
    var branchSuffix: String { branch.map { " @ \($0)" } ?? "" }
    var added: Int { decorations.added }
    var deleted: Int { decorations.deleted }
    var fileAdded: Int { decorations.fileAdded }
    var fileDeleted: Int { decorations.fileDeleted }

    /// How many status requests this manager has taken — the ordering
    /// rule of `BackgroundTask.generation`: the panel's open diff
    /// stamps itself with it, and a landing re-requests that diff only
    /// when its stamp is older than the request that landed. And it is
    /// what `refresh(inspecting:unlessAskedSince:)` compares: a request
    /// made since a caller's own work began stands for that caller.
    var generation: Int { statusTask.generation }

    /// The full message of a commit (subject and body) — what `Y`
    /// copies and the `C` prefill is made of: `git show -s --format=%B`,
    /// trimmed at its ends only (inner line breaks are the message).
    /// Nil where git refuses: no commits yet, an unknown revision.
    func commitMessage(of revision: String = "HEAD") async -> String? {
        let result = await run(["show", "-s", "--format=%B", revision])
        guard result.exitCode == 0 else { return nil }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Reading the repository

    /// The world may have changed — a finished command, a save, an
    /// action of the panel, the boot: the status, then (on its
    /// landing) the decorations of `filePath`, the file the editor
    /// shows now. Nil — no file to decorate.
    func refresh(inspecting filePath: String?) {
        inspectedPath = filePath
        readStatus()
    }

    /// The same refresh for the file the last request named — the git
    /// panel's actions, which have no editor of their own to ask.
    func refresh() {
        readStatus()
    }

    /// The active file changed, the world did not: the decorations of
    /// `filePath` alone. The panel is not told — its list is as true
    /// as it was, and an open diff is not re-requested for a tab
    /// switch (that would replace it with a loading plate for nothing).
    func inspect(_ filePath: String?) {
        inspectedPath = filePath
        // Nothing read yet, or no repository with a HEAD: there is
        // nothing to decorate, and no root to decorate below.
        guard hasHead else { return }
        readDecorations()
    }

    /// The world may have moved while nobody told us — a switch or a
    /// commit in another terminal, another tool. The arrival sweep asks
    /// one cheap question first: is HEAD still the commit on the branch
    /// we show? It costs one `rev-parse` (about a millisecond) and
    /// touches nothing on screen; only when the answer differs is the
    /// repository read again, for the file the last request named.
    /// (A change to the working files alone moves no HEAD — it is
    /// read when a tab reloads, a file is saved, a command ends.)
    ///
    /// Asked FIRST, before the sweep's own work. Whatever the sweep
    /// finds — a reloaded tab, a changed listing of the explorer —
    /// asks for the repository itself through
    /// `refresh(inspecting:unlessAskedSince:)`, the one rule of a
    /// trigger's reading, and this answer obeys it too: whoever asks
    /// first reads, the rest stand down.
    ///
    /// Not asked before the first status landed: the boot's own
    /// reading is on its way and is the first arrival's answer (some
    /// terminals report focus the moment reporting is on, so a first
    /// arrival can come before the first landing). Asked against an
    /// empty state, a repository's HEAD reads as "moved", and the
    /// request would supersede the boot's reading with a second one.
    func refreshIfHeadMoved() {
        guard hasLanded else { return }
        let directory = workingDirectory, executable = self.executable
        let asked = statusTask.generation
        headTask.start({ await GitStatus.head(in: directory, executable: executable) },
                       delivering: { [weak self] head in self?.headProbed(head, asked: asked) })
    }

    private func headProbed(_ head: (commit: String?, branch: String?), asked: Int) {
        guard head.commit != status.commit || head.branch != status.branch else { return }
        refresh(inspecting: inspectedPath, unlessAskedSince: asked)
    }

    /// Reads the repository unless a request was made since `asked` —
    /// the manager's `generation` when this caller's own work began.
    /// Such a request is already on its way, and of a world at least as
    /// new as this caller's reason to ask: ONE trigger, ONE reading —
    /// the first reason to ask reads, the rest stand down. (On top of a
    /// request already made, a second one is not a second reading's
    /// worth: it only supersedes the first, which then runs to
    /// completion for nothing.)
    func refresh(inspecting filePath: String?, unlessAskedSince asked: Int) {
        guard statusTask.generation == asked else { return }
        refresh(inspecting: filePath)
    }

    /// The one door to a one-shot git command — in the manager's
    /// directory, with its git, and never taking an optional lock (see
    /// `gitCommand`). A caller that needs another directory names it
    /// (the explorer asks `check-ignore` from the listed directory).
    /// Failures are the caller's to report.
    func run(_ args: [String], workDir: String? = nil, stdin: String? = nil) async -> Shell.Result {
        let directory = workDir ?? workingDirectory
        return await gitCommand(executable, args, in: directory.isEmpty ? nil : directory, stdin: stdin)
    }

    /// A repository with a HEAD — a branch with commits. Nothing is
    /// decorated without one (`diff HEAD` refuses), and before the
    /// first status landed nothing is known.
    private var hasHead: Bool { status.branch != nil }

    private func readStatus() {
        let directory = workingDirectory, executable = self.executable
        statusTask.start({ await GitStatus.read(in: directory, executable: executable) },
                         delivering: statusLanded)
    }

    private func statusLanded(_ fresh: GitStatus) {
        status = fresh
        hasLanded = true
        delegate?.gitStatusDidChange(self)
        // The decorations ride this landing: the root and the open
        // file's class are the status's own, read a moment ago — no
        // second probe of either. Not awaited by anyone.
        readDecorations()
    }

    /// The decorations of the inspected file, below the root the status
    /// named — the empty set where there is no HEAD.
    private func readDecorations() {
        let directory = workingDirectory, executable = self.executable
        let hasHead = self.hasHead, root = decorationsRoot, path = inspectedPath
        decorationTask.start({
            guard hasHead else { return GitDecorations() }
            return await GitDecorations.read(in: directory, root: root, executable: executable,
                                             inspecting: path)
        }, delivering: decorationsLanded)
    }

    private func decorationsLanded(_ fresh: GitDecorations) {
        decorations = fresh
        delegate?.gitDecorationsDidChange(self)
    }

    /// The decorations' root: what the status landing reported, the
    /// way paths are spelled; the working directory where git names
    /// none.
    private var decorationsRoot: String {
        status.repoRoot.isEmpty ? workingDirectory : PathResolver.normalize(status.repoRoot)
    }
}

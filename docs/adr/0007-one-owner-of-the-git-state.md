# ADR 0007: One owner of the repository state — `GitManager`

- **Status:** Accepted and carried out
- **Date:** 2026-12-11
- **Ships in:** after v0.1.36 (GitManager, StatusBarWindow,
  GitPanelWindow, GitLogWindow, GitBranchesWindow, CommandWindow,
  FileExplorerWindow, Application)

## Context

Three pipelines asked git the same question — which branch is this —
and each kept its own answer: the application's decoration fetch read
it for the status bar, the git panel's refresh read it for its plate,
the log's refresh read it for its own. The application then read the
PANEL's copy back for `Ctrl+Y` and the commit editor's plate. For the
sake of that copy the hidden panel re-read git at boot and after every
finished command — three processes each time, for a list nobody saw.

Facts measured before deciding anything, not assumed:

- the panel's list and the explorer's marks are two views of one
  `git status`, and they differ by a flag: the list collapses an
  untracked directory into a row (`--untracked-files=normal`), the
  marks name every file of it (`=all`). Collapsing `all` back is not
  derivable — a clean tracked file is absent from the status, so the
  list cannot tell whether a directory holds one. Two calls it is;
  only their owner can change.
- a panel action ends on its refresh. Three questions cost 4.8 ms on
  a small repository, seven cost 14 ms; on a large one `status` is
  the slowest call and would run twice. One pipeline that the action
  waited for would double its latency — and every key typed meanwhile
  is dropped (ADR 0006).
- on a branch without commits `rev-parse --abbrev-ref HEAD` exits 128
  and still prints `HEAD`. The panel showed `Git @ HEAD`; the status
  bar and the log showed nothing. Three surfaces, three behaviors.

Two more facts surfaced while the work was under way:

- a background `git status` takes the index lock to refresh the index.
  Racing it, 2 of 40 `git checkout`s failed with `index.lock: File
  exists`; with git's `--no-optional-locks`, 0 of 40. Every background
  read of swim could fail a commit or a checkout the user was running.
- the status bar counted an untracked file's final newline as a line:
  a four-line file read `+5` until it was staged, then `+4`.

## Decision

One object owns what swim knows about a repository, and it is the one
door to its git: `GitManager` (`Sources/Swim/Git/GitManager.swift`).

- **Two stages, because two consumers wait differently.** The status
  stage is three questions — HEAD (its commit and its branch), the
  root, the list — and it is what a panel action ends on, at the cost
  it always had. The decorations (line totals, tree marks, one file's
  hunks) start when the status lands and ride its root; nobody waits
  for them. Each landing is reported to the application, which fans it
  out.
- **`refresh(inspecting:)` for "the world may have changed";
  `inspect(_:)` for "the active file did".** A tab switch re-reads the
  decorations alone and tells the panel nothing — its list is as true
  as it was, and an open diff is not re-requested (that would flash
  its loading plate for nothing). The decorations stage reads the
  active file when it STARTS, so a tab switch during a status read
  wins over the path the refresh was asked with.
- **An arrival asks one question, and one trigger reads once.**
  Coming back to swim is the moment the outside gets in — a switch or
  a commit in another terminal. `refreshIfHeadMoved()` asks
  `rev-parse HEAD --abbrev-ref HEAD` first: one process, about a
  millisecond, nothing on screen, and only a moved HEAD is followed by
  a full reading. The question is asked BEFORE the sweep's own work —
  and never before the first status landed: the boot's own reading is
  the first arrival's answer. Whatever the sweep finds — a reloaded
  tab, a changed listing of the explorer — asks for the repository
  itself through `refresh(inspecting:unlessAskedSince:)`, the manager's
  one rule of a trigger's reading: a request made since a caller's own
  work began stands for it, for it reads a world at least as new. The
  answer obeys the rule too. Three reasons to read exist (the trigger —
  a finished command; a reloaded tab; a changed listing — a file from
  outside is new git state too) and one reading: the first reason to
  ask reads and the rest stand down; a reload never asks on its own. On
  top of a request already made, a second one is not a second reading's
  worth — `BackgroundTask` drops the superseded result, and that
  reading runs for nothing.
- **Windows read, they do not ask.** The status bar's branch and
  numbers, the panel's plate and the log's plate are read from the
  manager as they are drawn — no copies to drift. The reads more than
  one window needs are the manager's too: `branchSuffix` (the
  ` @ branch` of the panel's, the log's and the commit editor's plates)
  and `commitMessage(of:)` (the panel's `C`, Ctrl+Shift+Y, the log's
  `Y`). The panel's own fetch is gone: its list arrives through
  `gitStatusDidChange()`, and a hidden panel asks for nothing.
- **One door.** Every one-shot git command goes through `run(_:)` —
  the manager's directory, its git (a test stands a script in its
  place), and always `--no-optional-locks`. The per-status logic of
  the panel's keys stays in the panel, where it was verified against
  live git; the door is not a set of named operations.
- **The exit code names the branch.** A failed probe is no branch, on
  every surface: the panel's plate says `Git`, the commit editor's
  says `Commit`, the status bar shows none, `Ctrl+Y` copies nothing.
- **The count is git's own.** An untracked file shows as many lines
  as git will report once it is staged: a final newline ends the last
  line, it does not open another.

## Alternatives considered

- **One pipeline, one landing.** The simplest shape on paper, and the
  one that doubles the latency of every panel action. Rejected on the
  measurement above.
- **One `status` call with `=all`, collapsed for the panel.** Not
  derivable from the output. Deriving the explorer's marks from the
  collapsed list instead (a mark that propagates down an untracked
  directory in the tree) is new logic in the row builder for a call
  that costs 2 ms. Rejected.
- **The application as the owner.** It already holds the spaces, the
  layout and the LSP wiring; every window would still have had to ask
  it for git, and nothing of it can run headless. A separate object has
  one job and one delegate, and its tests need no application.
- **`GIT_OPTIONAL_LOCKS=0` in the child's environment instead of the
  argv option.** Same effect, but it needs an environment parameter on
  `Shell.run`, and it is invisible in a process list. The option is
  spelled once, in the door.
- **Named operations on the manager (`stage()`, `unstage()`).** They
  would move the panel's verified per-status plumbing behind a new
  abstraction for no caller but the panel. The thin door was kept.

## Consequences

- **Fewer processes, same latency.** Measured on the release binary
  through `strace`: the boot without a file 10 → 6 children, with a
  file 8; opening a file 3–5 (6–8 calls before; the arrival may add
  one listing for a directory that moved meanwhile), a tab switch 2–4;
  opening the panel and a finished command 5–7 (8–10 before); after a
  panel action the unawaited part 2–4 (5–7 before), the awaited part
  unchanged at one command plus three questions.
- **An arrival costs one process.** A `rev-parse` when nothing changed
  outside; plus one `check-ignore` per directory that moved; plus one
  reading (5–7) when HEAD moved, a tab was reloaded or a listing of the
  explorer changed — and never two, however many of these pile up.
  Before the rule, an arrival that found a rewritten tab read twice —
  11 processes for what 8 do now — and so did a finished command that
  rewrote an open file, and a discard's action: it read twice and
  waited for the second (11, now 8). The superseded reading was not
  free on a large repository: `status` is its slowest call.
- **The log costs more and lies less.** Its plate reads the manager,
  so opening the window asks for a refresh: 2 processes before, 6–8
  now — the price of a plate that never names the branch the user just
  left in another terminal.
- **The list follows more than it did.** A save and a create, delete
  or rename in the explorer re-read the repository; the open panel's
  list updates after them. Before, only the marks and the gutter did.
- **The explorer follows the disk.** Every loaded directory remembers
  the stamp it was listed with, and the external-change sweep lists
  again the ones that moved — nodes, expansion and selection kept, a
  selected entry that vanished leaving the cursor on the row that took
  its place. A file created, removed or renamed outside no longer waits
  for `:fe reset`; that command remains for what moves no stamp — an
  edited `.gitignore`. A listing that changed is read once with the
  repository: the file arrives with its git mark and in the open
  panel's list; a stamp that moved with the entries as they were (a
  temp file come and gone) costs the listing alone. A file's first save
  is the editor's own write to the explorer: that one directory is
  listed, and the tree points at the file; an ordinary save asks for
  nothing. An edit of the explorer's own — create, delete, rename,
  paste — lists again the directory it touched: one listing however
  deep the tree stands expanded, where a full rescan listed every
  expanded directory after every edit. `:fe reset` keeps the full
  rescan.
- **A hidden panel is silent.** It starts no git, and an open diff is
  not re-requested while it is hidden — a reopen closes that view
  anyway.
- **A background read never fails a foreground command.** With
  `--no-optional-locks` on every command of the door, a status racing
  a commit is a status that waits.
- **The panel became testable headless.** The door takes its
  executable at init, so a real repository and a script stand in for
  git without a terminal: `GitManagerTests` and
  `GitPanelWindowTests` pin the HEAD probe's four answers, the two
  status views, the stages and their ordering, the arrival probe and
  its one reading (a counting scripted git), the keys' effect on the
  repository. Seven pty scenarios pin the same on the built binary;
  four more pin the explorer following the disk, an edit of its own
  included.
- **Left as it is, knowingly.** Nothing is decorated in a repository
  without commits (no marks, no gutter) — as before the change; the
  command window's interactive session keeps its own executable and
  directory, which are its test seams; and an arrival's answer that
  lands after a newer request trusts that request — the two questions
  were asked microseconds apart, and a HEAD moving exactly between
  them is caught by the next arrival.

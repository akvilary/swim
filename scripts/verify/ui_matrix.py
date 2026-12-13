#!/usr/bin/env python3
"""The UI acceptance matrix: what must keep holding while the editor's
execution model is rebuilt on Swift Concurrency — and after it.

Every scenario drives the REAL editor on a pty and must simply pass:

  keys arrive whole and in order, in one write or in a burst;
  the terminal is restored on exit; a resize does not break input;
  background results reach the screen WITHOUT a keypress (the git panel,
  the branch picker, the log, a terminal command, a search, a server
  diagnostic);
  the stale-search-result refusal and its gb; the status-bar routing
  under the commit editor; the two messages of `r` in the write prompt;
  the ordering rules under real timing: the explorer follows the newest
  active file, an open diff follows a finished command, a file staged
  from its untracked diff is unstaged — not deleted — by the next `d`,
  and a clear while a command runs keeps that command's output;
  the one owner of the repository state: the panel's list follows a
  finished command, the log's plate names the manager's branch, and no
  surface names a branch in a repository without commits;
  what an arrival from outside brings: a branch switched in another
  terminal is read on coming back, a file made in the terminal shows in
  the explorer, a file rewritten outside reloads with its figure, and a
  discarded change leaves the open file and its figure — one reading
  of the repository per trigger; a file the editor saves for the first
  time is listed at once, a file created outside reaches the open panel
  on arrival — a changed listing is read once — and a file created in
  the explorer is listed and pointed at;
  write and quit the way vim spells them: `:wqa` writes every changed
  tab and leaves, stops on a tab whose file changed outside, `:x` leaves
  an unmodified file alone where `:wq` writes it, an unknown command is
  said aloud, and `:w` and `:e` typed in the explorer are the editor's
  commands (`:e` opens the file and raises the editor), and the answer
  `w` to the changed-on-disk question lets `:wq` close the tab and `:wqa`
  write the rest and quit.

    python3 scripts/verify/ui_matrix.py [--bin <swim binary>] [--only a,b] [--dump]

Exit status 0 when every scenario holds. Needs python3 and git.
"""
import argparse
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gd_matrix as gd  # noqa: E402  (the shared fixture, helpers and binary lookup)
from gd_matrix import ESC, key, sleep, run, typed, ctrl, write, first  # noqa: E402

SCENARIOS = []


def scenario(name, *, args=("a.go",), lsp=False, env=None, setup=None, quit=True):
    """Registers `build(proj) -> (script, check)`: the keys after the settle
    delay (`:qa!` is appended by the runner unless `quit` is False — for a
    scenario that must see the editor leave by itself) and
    `check(result) -> (ok, why)`. A `setup` may return environment for the
    editor of its own."""
    def register(build):
        SCENARIOS.append({"name": name, "build": build, "args": args, "lsp": lsp,
                          "env": env or {}, "setup": setup, "quit": quit})
        return build
    return register


def text(frame):
    return "\n".join(frame.lines)


def showing(result, needle, start=0):
    """The first frame at or after `start` whose rows or status contain `needle`."""
    return first(result["frames"], lambda f: needle in text(f) or needle in f.status, start)


def figure(frame):
    """The status bar shows its `+N`/`-N` figures — a change's line counts.
    They stand apart, after a space (`main +1 -1`); the `-8` of `utf-8`
    in the ruler is no figure."""
    return re.search(r"\s[+-]\d", frame.status) is not None


# --- input ------------------------------------------------------------------

@scenario("typing-order")
def typing_order(proj):
    """Two separate writes, fast: the text lands whole and in order."""
    def script(proj):
        return [typed("i"), sleep(0.3), typed("hello"), sleep(0.05), typed("world"),
                sleep(0.3), key(ESC), sleep(0.5)]

    def check(result):
        shown = showing(result, "helloworldpackage main")
        if shown is None:
            return False, "the typed text never appeared whole and in order"
        if first(result["frames"][shown:], lambda f: f.status.startswith("NORMAL")) is None:
            return False, "Escape did not leave insert mode"
        return True, "text whole and in order; Escape left insert mode"
    return script, check


@scenario("burst-in-one-write")
def burst(proj):
    """Insert mode, text and Escape delivered as ONE write."""
    def script(proj):
        return [key(b"ihelloworld\x1b"), sleep(0.8)]

    def check(result):
        if showing(result, "helloworldpackage main") is None:
            return False, "the burst's text did not land"
        if not result["frames"][-1].status.startswith("NORMAL"):
            return False, "the burst's Escape did not land: %r" % result["frames"][-1].status[:40]
        return True, "the whole burst landed, ending in normal mode"
    return script, check


def with_boot_stall(proj):
    """A FIFO for git's global config: every git of the root listing blocks
    on its open, and the boot — the listing — waits on that child until the
    scenario lets it go."""
    config = os.path.join(proj, "gitconfig")
    os.mkfifo(config)
    return {"GIT_CONFIG_GLOBAL": config}


@scenario("keys-typed-during-boot", setup=with_boot_stall, quit=False)
def keys_during_boot(proj):
    """Escape, then `:qa!` — typed while the editor is still booting. Typed
    0.4 s apart they are two keys. Left in the terminal's buffer until the
    boot ends, they reached the parser back to back: one unknown sequence
    where the Escape and the `:` were, and `qa!` landed in the buffer as
    an append and a split line."""
    config = os.path.join(proj, "gitconfig")

    def let_boot_finish():
        try:
            # Non-blocking: where no git is parked there is nothing to let through.
            os.close(os.open(config, os.O_WRONLY | os.O_NONBLOCK))   # the parked git reads EOF
        except OSError:
            pass
        os.remove(config)                 # whatever git starts from now on reads a file, not a pipe
        write(config, "")

    def script(proj):
        return [key(ESC), sleep(0.4), typed(":qa!"), key(b"\r"), sleep(0.3),
                run(let_boot_finish), sleep(1.5)]

    def check(result):
        if first(result["frames"], lambda f: f.status.startswith("INSERT")) is not None:
            return False, "keys typed during the boot were read as editing keys"
        if first(result["frames"], lambda f: f.status.startswith("COMMAND") and ":qa!" in f.status) is None:
            return False, "the command typed during the boot never reached the command line whole"
        return True, "typed during the boot: the command line got `:qa!` whole, and the editor left"
    return script, check


# --- terminal lifecycle -----------------------------------------------------

@scenario("quit-restores-terminal")
def quit_restores(proj):
    def script(proj):
        return []

    def check(result):
        if b"\x1b[?1049l" not in result["output"]:
            return False, "the alternate screen was never left"
        return True, "exited by itself and left the alternate screen"
    return script, check


@scenario("resize-keeps-input-working")
def resize(proj):
    def script(proj):
        return [("resize", (100, 24)), sleep(1.0), typed("i"), sleep(0.3), typed("after"),
                key(ESC), sleep(0.5)]

    def check(result):
        if showing(result, "afterpackage main") is None:
            return False, "keys typed after the resize did not land"
        if not result["frames"][-1].status.startswith("NORMAL"):
            return False, "the Escape after the resize did not land"
        return True, "input kept working after SIGWINCH"
    return script, check


# --- termination -----------------------------------------------------------

def restores(result):
    return b"\x1b[?1049l" in result["output"]


@scenario("sigterm-while-idle-restores-terminal", quit=False)
def sigterm_idle(proj):
    def script(proj):
        return [("signal", signal.SIGTERM), sleep(1.0)]

    def check(result):
        if not result["clean"]:
            return False, "the editor did not exit on SIGTERM"
        if not restores(result):
            return False, "the alternate screen was not left"
        return True, "exited on SIGTERM and left the alternate screen"
    return script, check


@scenario("sigterm-during-incomplete-sequence", quit=False)
def sigterm_stall(proj):
    """ESC [ and then silence: a sequence that never completes. The parser
    is parked waiting for its next byte — SIGTERM must still end the editor
    gracefully (the old loop could not see the signal while it was blocked
    in the read)."""
    def script(proj):
        return [key(b"\x1b["), sleep(0.5), ("signal", signal.SIGTERM), sleep(1.0)]

    def check(result):
        if not result["clean"]:
            return False, "the editor stayed parked in the incomplete sequence: SIGTERM was not honoured"
        if not restores(result):
            return False, "the alternate screen was not left"
        return True, "SIGTERM during a stalled sequence ended the editor gracefully"
    return script, check


# --- background results without a keypress ----------------------------------

@scenario("git-panel-opens-without-a-key")
def git_panel(proj):
    def script(proj):
        return [ctrl("g"), sleep(2.0)]

    def check(result):
        panel = showing(result, "Git @")
        if panel is None:
            return False, "the git panel's header never appeared"
        if first(result["frames"][panel:], lambda f: "main" in f.status) is None:
            return False, "the branch never reached the status bar"
        return True, "the panel and its branch arrived without a key"
    return script, check


@scenario("terminal-command-completes-without-a-key")
def terminal_command(proj):
    def script(proj):
        return [ctrl("t"), sleep(1.2), typed("echo swim-ok-4711"), key(b"\r"), sleep(1.5),
                ctrl("x"), sleep(0.6)]

    def check(result):
        echoed = showing(result, "swim-ok-4711")
        if echoed is None:
            return False, "the typed command never reached the terminal"
        output = first(result["frames"][echoed:], lambda f: text(f).count("swim-ok-4711") >= 2)
        if output is None:
            return False, "the command's output never appeared (no second occurrence)"
        return True, "the command echoed and its output arrived without a key"
    return script, check


@scenario("diagnostic-shows-without-a-key", lsp=True, env={"FAKE_LSP_DIAGNOSTIC": "swim-fake-diagnostic"})
def diagnostic_without_key(proj):
    """The server publishes a diagnostic on the open document's first line,
    where the cursor sits: it must reach the status bar with no key of ours."""
    def script(proj):
        return [sleep(3.0)]

    def check(result):
        if "diagnostic published" not in result["log"]:
            return False, "the fake server never published (server not started?)"
        if first(result["frames"], lambda f: "swim-fake-diagnostic" in f.status) is None:
            return False, "the diagnostic never reached the status bar"
        return True, "the diagnostic reached the status bar without a key"
    return script, check


# --- search -----------------------------------------------------------------

@scenario("search-result-jumps-and-gb-returns")
def search_jump(proj):
    def script(proj):
        return [ctrl("f"), sleep(1.0), typed("Defined"), key(b"\r"), sleep(2.0), sleep(0.3),
                key(b"\r"), sleep(0.6), key(b"\r"), sleep(1.5),            # expand, then open
                typed("g"), sleep(0.3), typed("b"), sleep(1.0)]

    def check(result):
        landed = first(result["frames"], lambda f: "4:1" in f.status and "Defined()" in text(f))
        if landed is None:
            return False, "the search result did not open the file at the match (4:1)"
        if first(result["frames"][landed:], lambda f: "1:1" in f.status) is None:
            return False, "gb did not return to where the jump was made"
        return True, "jump to the match, gb back to 1:1"
    return script, check


@scenario("stale-search-result-is-refused")
def stale_search_result(proj):
    target = os.path.join(proj, "f.txt")

    def replace_with_directory():
        os.remove(target)
        os.mkdir(target)

    def script(proj):
        return [run(lambda: write(target, "one\nNEEDLE here\n")),
                ctrl("f"), sleep(1.0), typed("NEEDLE"), key(b"\r"), sleep(2.0),
                run(replace_with_directory), sleep(0.8),
                key(b"\r"), sleep(0.6), key(b"\r"), sleep(1.5),            # expand, then "open"
                key(ESC), sleep(0.4), key(ESC), sleep(0.8),               # back to the editor
                typed("g"), sleep(0.3), typed("b"), sleep(1.0)]

    def check(result):
        refused = first(result["frames"], lambda f: "is a directory" in f.status)
        if refused is None:
            return False, "the stale result was not refused"
        if "Search" not in text(result["frames"][refused]):
            return False, "the refusal dumped the user out of the search space"
        if first(result["frames"][refused:], lambda f: "No previous position" in f.status) is None:
            return False, "the refused jump left a gb return point"
        return True, "refused in place; gb has nothing to return to"
    return script, check


# --- the commit editor ------------------------------------------------------

def with_directory(proj):
    os.mkdir(os.path.join(proj, "dirb"))


@scenario("commit-editor-routing", setup=with_directory)
def commit_routing(proj):
    """The commit editor keeps the keyboard; its own error and the app-wide
    error both show under it; the next key clears. (A pause follows every
    Escape: Esc and `:` read together parse as one escape sequence.)"""
    def script(proj):
        return [ctrl("g"), sleep(1.0), typed("c"), sleep(1.0), key(ESC), sleep(0.5),
                typed(":w"), key(b"\r"), sleep(1.2),                 # an empty message
                typed("k"), sleep(0.8),                              # the next key clears it
                typed(":s/zzz/x/"), key(b"\r"), sleep(1.2),           # its own error (E486)
                typed(":w"), key(b"\r"), sleep(1.2)]                 # then the app-wide one

    def check(result):
        empty = first(result["frames"], lambda f: "Git @" in text(f) and "Commit message is empty" in f.status)
        if empty is None:
            return False, "'Commit message is empty' never showed under the commit editor"
        cleared = first(result["frames"][empty + 1:], lambda f: "Git @" in text(f)
                        and "Commit message is empty" not in f.status and "is a directory" not in f.status)
        if cleared is None:
            return False, "the next key did not clear the message"
        own = first(result["frames"][cleared:], lambda f: "Git @" in text(f) and "Pattern not found" in f.status)
        if own is None:
            return False, "the commit editor's own `:s` error never showed"
        if first(result["frames"][own + 1:], lambda f: "Git @" in text(f) and "Commit message is empty" in f.status) is None:
            return False, "the app-wide message did not show after the commit editor's own one"
        return True, "empty, cleared, its own error, the app-wide one — all under the commit editor"
    return script, check


# --- `r` in the changed-on-disk prompt --------------------------------------

def with_fifo(proj):
    os.mkfifo(os.path.join(proj, "pipe"))


@scenario("r-in-prompt-cannot-read", args=("pipe",), setup=with_fifo)
def r_cannot_read(proj):
    def script(proj):
        return [typed("i"), sleep(0.3), typed("typed"), key(ESC), sleep(0.5), key(ESC), sleep(0.4),
                typed(":w"), key(b"\r"), sleep(1.5), typed("r"), sleep(1.5)]

    def check(result):
        prompt = first(result["frames"], lambda f: "Changed on disk" in f.status)
        if prompt is None:
            return False, "the prompt never armed for the never-read tab"
        if first(result["frames"][prompt + 1:], lambda f: "Cannot read the file — edits kept" in f.status) is None:
            return False, "`r` did not report the unreadable file as still there"
        return True, "prompt, then 'Cannot read the file — edits kept'"
    return script, check


def with_file(proj):
    write(os.path.join(proj, "gone.txt"), "alpha\nbeta\n")


@scenario("r-in-prompt-file-gone", args=("gone.txt",), setup=with_file)
def r_file_gone(proj):
    gone = os.path.join(proj, "gone.txt")

    def script(proj):
        return [typed("i"), typed("typed"), key(ESC), sleep(0.5),
                run(lambda: write(gone, "REWRITTEN\n")), sleep(0.8),
                key(ESC), sleep(0.4), typed(":w"), key(b"\r"), sleep(1.5),
                run(lambda: os.remove(gone)), sleep(0.8),
                typed("r"), sleep(1.5)]

    def check(result):
        prompt = first(result["frames"], lambda f: "Changed on disk" in f.status)
        if prompt is None:
            return False, "the prompt never armed after the outside rewrite"
        if first(result["frames"][prompt + 1:], lambda f: "File no longer exists on disk — edits kept" in f.status) is None:
            return False, "`r` did not report the vanished file"
        return True, "prompt, then 'File no longer exists on disk — edits kept'"
    return script, check


# --- a key's own command (an action) ----------------------------------------

def with_edit(proj):
    """The fixture's a.go is clean as committed; the scenario needs a change."""
    write(os.path.join(proj, "a.go"), gd.A_GO + "// dirty\n// edit\n")


def panel_open_on_staged(frame):
    """The panel is open and its list shows the staged section with a.go
    (the "Staged" header is drawn only when something is staged)."""
    rows = [line.strip() for line in frame.lines]
    return "Staged" in rows and any(row.endswith("a.go") for row in rows)


@scenario("panel-drops-keys-while-acting", setup=with_edit)
def panel_drops_keys(proj):
    """`a`, then Escape in the same burst, in the git panel. Staging is
    the window's action: git takes time, the key returns at once, and the
    keys typed meanwhile are dropped. The Escape must not be handled: an
    Escape handled during the action would close the panel at once, and
    the staged list would never be shown. The harness closes and quits
    by itself afterwards."""
    def script(proj):
        return [ctrl("g"), sleep(1.5), key(b"a\x1b"), sleep(1.5)]

    def check(result):
        if first(result["frames"], panel_open_on_staged) is None:
            return False, "the Escape typed during the action was handled: the panel closed before the staged list was shown"
        status = subprocess.run(["git", "status", "--porcelain"], cwd=proj,
                                capture_output=True, text=True).stdout
        if status != "M  a.go\n":                # staged by the `a`, and nothing else
            return False, "the `a` did not stage the file and nothing else: git status %r" % status
        if "// edit" not in open(os.path.join(proj, "a.go")).read():
            return False, "the edit was reverted"
        return True, "a staged the file; the Escape typed behind it was dropped, the panel stayed open on the staged list"

    return script, check


def with_two_staged(proj):
    """Two files staged: the cursor opens on the first, the second below it."""
    write(os.path.join(proj, "a.go"), gd.A_GO + "// one\n")
    write(os.path.join(proj, "b.go"), gd.B_GO + "// two\n")
    subprocess.run(["git", "add", "-A"], cwd=proj, check=True)


@scenario("panel-double-press-takes-one-row", setup=with_two_staged)
def panel_double_press(proj):
    """`D` twice in one burst on a staged row. The first press starts the
    window's action; the second is the same request while it runs: dropped,
    not held. Held, it would land after the refresh with the cursor on the
    NEXT row, and one double-press would discard two."""
    def script(proj):
        return [ctrl("g"), sleep(1.5), key(b"DD"), sleep(1.5)]

    def check(result):
        status = subprocess.run(["git", "status", "--porcelain"], cwd=proj,
                                capture_output=True, text=True).stdout
        if status != "M  b.go\n":                # b.go still staged; a.go clean
            return False, "a double-press discarded more (or less) than one row: git status %r" % status
        return True, "D twice in a burst discarded the first row only; the second is still staged"

    return script, check


def with_nested(proj):
    os.mkdir(os.path.join(proj, "nested"))
    write(os.path.join(proj, "nested/x.txt"), "inner line one\ninner line two\n")


@scenario("boot-reveal-into-an-unloaded-directory", args=("nested/x.txt",), setup=with_nested)
def boot_reveal_unloaded(proj):
    """`swim nested/x.txt`: the boot reveal has to expand `nested`, whose
    listing is not loaded yet and waits on git. The very first frame must
    already show it — no half-loaded tree first."""
    def script(proj):
        return [sleep(1.0)]

    def check(result):
        for rows in (f.lines for f in result["frames"][:1]):
            for a, b in zip(rows, rows[1:]):
                if "nested" in a and "x.txt" in b:
                    return True, "the first frame shows x.txt under its expanded directory"
        return False, "the first frame does not show x.txt under `nested`"

    return script, check


def with_lazy_ancestors(proj):
    """A file under a chain of directories none of which is loaded until a
    reveal walks them, and a file at the tree root."""
    chain = os.path.join(proj, "one", *("d%d" % n for n in range(1, 31)))
    os.makedirs(chain)
    write(os.path.join(chain, "a.txt"), "alpha\n")
    write(os.path.join(proj, "b.txt"), "beta\n")


@scenario("reveal-follows-the-newest-active-file", args=("b.txt",), setup=with_lazy_ancestors)
def reveal_follows_newest(proj):
    """`:e one/d1/…/d30/a.txt` and, right behind it, `:e b.txt`. The first
    reveal walks thirty never-loaded directories — one git call each — so
    it is still waiting when the second, which has nothing to load,
    selects b.txt. When the older reveal resumes it must not pull the tree
    back to a.txt: the tree follows the ACTIVE file. The selection is read
    back with `y`, whose message names the selected row."""
    deep = "one/" + "/".join("d%d" % n for n in range(1, 31)) + "/a.txt"

    def script(proj):
        # The pause lets the first reveal start waiting; the chain keeps
        # it waiting long after the second command was processed.
        return [typed(":e " + deep), key(b"\r"), sleep(0.02),
                typed(":e b.txt"), key(b"\r"), sleep(1.5),
                key(b"\t"), sleep(0.4), typed("y"), sleep(0.6)]

    def check(result):
        if showing(result, "Yanked ./one/") is not None:
            return False, "the tree was pulled back to the file under one/ while b.txt is the active file"
        if showing(result, "Yanked ./b.txt") is None:
            return False, "the explorer never reported its selected row (the focus or the yank was lost)"
        return True, "the tree follows the newest active file"

    return script, check


def with_dirty_file(proj):
    """The fixture commits `a.go` clean — the panel needs a change to list."""
    write(os.path.join(proj, "a.go"), gd.A_GO + "// uncommitted\n")


@scenario("open-diff-follows-a-finished-command", setup=with_dirty_file)
def open_diff_follows_command(proj):
    """A diff left open in the git panel while a terminal command appends
    to the file. The finished command refreshes the panel; the refresh
    re-requests the OPEN diff (no diff was asked for since it began), so
    the new line reaches the screen with no further key."""
    def script(proj):
        return [ctrl("g"), sleep(1.5), key(b"\r"), sleep(1.5),              # a.go's diff, left open
                ctrl("t"), sleep(1.0), typed("echo late-4712 >> a.go"), key(b"\r"),
                sleep(2.0), ctrl("t"), sleep(0.8)]

    def check(result):
        if first(result["frames"], lambda f: "+late-4712" in text(f)) is None:
            return False, "the open diff never showed the appended line"
        return True, "the background refresh reloaded the open diff"

    return script, check


def with_untracked(proj):
    write(os.path.join(proj, "new.txt"), "fresh file\n")


@scenario("staged-from-its-untracked-diff-then-d-keeps-the-file", setup=with_untracked)
def stage_from_untracked_diff(proj):
    """Enter on the untracked row, `a` (stage), then `d`. The second key
    must act on what the file IS now — staged: `d` unstages it. A view
    that kept its untracked mode made `d` delete the just-staged file
    from disk."""
    def script(proj):
        return [ctrl("g"), sleep(1.5), key(b"j"), sleep(0.4), key(b"\r"), sleep(1.5),
                key(b"a"), sleep(1.5), key(b"d"), sleep(1.5), key(ESC), sleep(0.4)]

    def check(result):
        if not os.path.exists(os.path.join(proj, "new.txt")):
            return False, "`d` deleted the file that `a` had just staged"
        status = subprocess.run(["git", "status", "--porcelain", "--", "new.txt"], cwd=proj,
                                capture_output=True, text=True).stdout.strip()
        if not status:
            return False, "new.txt vanished from the status list"
        return True, "`d` unstaged instead of deleting (status %r)" % status

    return script, check


@scenario("panel-list-follows-a-finished-command", setup=with_dirty_file)
def panel_list_follows_command(proj):
    """The panel is open on the Unstaged list while a command typed in the
    terminal stages the file. The finished command makes the manager
    re-read the repository, and the panel's list follows that landing
    with no further key — the list, not only the marks and the gutter."""
    def script(proj):
        return [ctrl("g"), sleep(1.5),                                     # the panel, on the unstaged list
                ctrl("t"), sleep(1.0), typed("git add a.go"), key(b"\r"),
                sleep(2.0), ctrl("t"), sleep(0.8)]

    def check(result):
        unstaged = showing(result, "Unstaged")
        if unstaged is None:
            return False, "the panel never showed the Unstaged section"
        if first(result["frames"][unstaged:], lambda f: "Staged" in text(f) and "A a.go" in text(f)) is None:
            return False, "the list never followed the finished command (no 'A a.go' under Staged)"
        status = subprocess.run(["git", "status", "--porcelain", "--", "a.go"], cwd=proj,
                                capture_output=True, text=True).stdout.strip()
        if status != "M  a.go":
            return False, "the command did not stage the file: git status %r" % status
        return True, "the list followed the finished command: a.go moved to Staged without a key"

    return script, check


@scenario("log-plate-names-the-branch")
def log_plate_names_branch(proj):
    """The log's plate reads the branch from the manager — the value the
    status bar shows, not a probe of the log's own."""
    def script(proj):
        return [ctrl("u"), sleep(2.0), key(ESC), sleep(0.6)]

    def check(result):
        if showing(result, "Log @ main") is None:
            return False, "the log's plate never named the branch"
        return True, "the plate named the branch the manager last landed"

    return script, check


def with_no_commits(proj):
    """A repository without commits: the fixture's file stays, untracked."""
    shutil.rmtree(os.path.join(proj, ".git"))
    subprocess.run(["git", "init", "-q", "-b", "main"], cwd=proj, check=True)


@scenario("a-repository-without-commits-names-no-branch", setup=with_no_commits)
def no_branch_without_commits(proj):
    """On a branch without commits `rev-parse --abbrev-ref HEAD` fails and
    still prints `HEAD`. No surface may name that as the branch: the
    panel's plate says `Git`, the commit editor's says `Commit`, and the
    status bar shows none (the panel alone used to print `Git @ HEAD`)."""
    def script(proj):
        return [ctrl("g"), sleep(2.0), key(b"c"), sleep(1.5)]

    def check(result):
        panel = first(result["frames"], lambda f: any(line.strip().startswith("Git (a: add") for line in f.lines))
        if panel is None:
            return False, "the panel's plate without a branch never appeared"
        if showing(result, "@ HEAD") is not None:
            return False, "a surface named HEAD as the branch"
        if first(result["frames"][panel:], lambda f: any(line.strip() == "Commit" for line in f.lines)) is None:
            return False, "the commit editor's plate never said just 'Commit'"
        if first(result["frames"][panel:], lambda f: "main" in f.status) is not None:
            return False, "the status bar named a branch"
        return True, "no surface named a branch where there is none"

    return script, check


@scenario("external-branch-switch-shows-on-arrival")
def external_branch_switch(proj):
    """Another terminal switched the branch while the user was away.
    Coming back — the terminal's focus-gained — is the arrival sweep:
    one `rev-parse` finds HEAD moved, and the repository is read whole.
    The status bar names the new branch with no key."""
    def script(proj):
        def outside():
            subprocess.run(["git", "checkout", "-q", "-b", "elsewhere"], cwd=proj, check=True)
        return [sleep(1.5), run(outside), sleep(0.5),
                key(b"\x1b[I"),                     # focus gained
                sleep(1.5)]

    def check(result):
        if first(result["frames"], lambda f: "main" in f.status) is None:
            return False, "the branch never reached the status bar"
        if first(result["frames"], lambda f: "elsewhere" in f.status) is None:
            return False, "the branch switched outside never showed after the arrival"
        return True, "the moved HEAD was read on arrival; the status bar followed"

    return script, check


@scenario("a-file-made-in-the-terminal-appears-in-the-explorer")
def file_from_terminal(proj):
    """A file created in the built-in terminal appears in the explorer
    when the command ends: the finished command's sweep relists the
    directory that moved, and the tree follows with no key."""
    def script(proj):
        return [ctrl("t"), sleep(1.0), typed("touch made-here.txt"), key(b"\r"), sleep(1.5)]

    def check(result):
        def tree_row(frame):
            # The explorer's row for the file shares its screen line
            # with the editor's text; the terminal's echo of the
            # command ("touch made-here.txt") is not a row.
            return any(re.search(r"(?<!touch )made-here\.txt", line) for line in frame.lines)
        if first(result["frames"], lambda f: "touch made-here.txt" in text(f)) is None:
            return False, "the command never reached the terminal"
        if first(result["frames"], tree_row) is None:
            return False, "the new file never appeared in the explorer"
        return True, "the explorer followed the finished command"

    return script, check


@scenario("a-discarded-change-leaves-the-open-file", setup=with_dirty_file)
def discard_leaves_the_open_file(proj):
    """`d` in the panel on the unstaged row discards the change: the open
    tab reloads from disk AND its figure follows — the status bar's `+1`
    goes with the line. The action ends on ONE reading of the repository,
    and that reading carries both: a tab reloaded on its own asks for
    nothing, and a second request on top of the action's would only
    supersede it — the first would run to completion for nothing."""
    def script(proj):
        return [ctrl("g"), sleep(1.5), key(b"d"), sleep(1.5), key(ESC), sleep(1.0)]

    def check(result):
        before = first(result["frames"], lambda f: "uncommitted" in text(f) and figure(f))
        if before is None:
            return False, "the dirty file's line or its figure never reached the screen"
        # After the panel closed for good: the line and the figure must
        # both be gone. (The panel's own frame is no anchor — its plate
        # is not in every frame; the mode the status bar names is, and
        # it may flicker while the action runs — so the last of it.)
        menus = [i for i, f in enumerate(result["frames"]) if f.status.startswith("MENU")]
        if not menus:
            return False, "the panel never took the focus"
        after = result["frames"][menus[-1] + 1:]
        if not after:
            return False, "the editor never got the focus back after the discard"
        if first(after, lambda f: "uncommitted" in text(f)) is not None:
            return False, "the discarded line is still in the editor: the tab did not reload"
        stale = first(after, figure)
        if stale is not None:
            return False, "the figure outlived the discard: the status bar shows %r" % after[stale].status
        status = subprocess.run(["git", "status", "--porcelain"], cwd=proj,
                                capture_output=True, text=True).stdout
        if status != "":
            return False, "the discard left a change behind: git status %r" % status
        return True, "the tab reloaded and the figure followed on the action's one reading"

    return script, check


@scenario("an-outside-rewrite-gets-its-figure-on-arrival")
def outside_rewrite_figure(proj):
    """A clean tracked file is rewritten outside while the user is away.
    Coming back reloads the tab (ADR 0001) and reads the repository ONCE
    for it: the new line and its `+1` reach the screen with no key. The
    arrival's HEAD question is asked first and, HEAD standing still,
    costs its one process; the reload's reading is the trigger's one."""
    def script(proj):
        def rewrite():
            with open(os.path.join(proj, "a.go"), "a") as handle:
                handle.write("// written outside\n")
        return [sleep(1.0), run(rewrite), sleep(0.5), key(b"\x1b[I"), sleep(1.5)]

    def check(result):
        landed = first(result["frames"], lambda f: "written outside" in text(f) and figure(f))
        if landed is None:
            return False, "the reload or its figure never reached the screen after the arrival"
        return True, "the tab reloaded on arrival and the figure followed with one reading"

    return script, check


@scenario("a-file-created-outside-reaches-the-open-panel")
def outside_file_in_open_panel(proj):
    """The git panel is open while a file is created outside swim. On
    returning, the explorer's listing changes — and that is the third
    reason to read the repository: the panel lists the new file as
    untracked with no further key. HEAD stood still and no tab was
    reloaded, so the arrival's question alone would have read nothing,
    and the file would have shown in the tree without its mark."""
    def script(proj):
        def create():
            write(os.path.join(proj, "outside.txt"), "from outside\n")
        return [ctrl("g"), sleep(1.5), run(create), sleep(0.5), key(b"\x1b[I"), sleep(1.5)]

    def check(result):
        if first(result["frames"], lambda f: "? outside.txt" in text(f)) is None:
            return False, "the panel never listed the file created outside"
        return True, "the changed listing was read once: the open panel lists the new file"

    return script, check


@scenario("a-new-file-saved-from-the-editor-appears-in-the-explorer")
def saved_new_file_in_explorer(proj):
    """`:e` of a file that does not exist yet, then `:w`: the explorer
    lists the new file with no further key. The save is the editor's own
    write: a file new to its directory's listing costs that one directory
    a listing; an ordinary save costs nothing (the unit tests pin both,
    and that the tree points at the saved file)."""
    def script(proj):
        return [typed(":e made-by-w.txt"), key(b"\r"), sleep(1.2),
                typed(":w"), key(b"\r"), sleep(1.5)]

    def check(result):
        if not os.path.exists(os.path.join(proj, "made-by-w.txt")):
            return False, "the `:w` never wrote the file"
        # The explorer's row for the file: its icon glyph and its name.
        # The tab bar names the file from the `:e` on, and is no row.
        def row(frame):
            return any(re.search(r"[\ue000-\uf8ff] made-by-w\.txt", line) for line in frame.lines)

        if first(result["frames"], row) is None:
            return False, "the saved file never appeared in the explorer"
        return True, "the explorer listed the saved file without a key"

    return script, check


@scenario("a-file-created-in-the-explorer-appears-in-the-tree", args=(".",))
def created_in_explorer(proj):
    """`a` in the explorer, a name typed, Enter: the file is created and
    the tree lists it at once and points at it. An edit of the explorer's
    own lists again the directory it touched — once, however deep the
    tree is expanded (a full rescan used to list every directory)."""
    def script(proj):
        return [sleep(0.5), typed("a"), sleep(0.8), typed("made-here.txt"), key(b"\r"), sleep(1.5)]

    def check(result):
        if not os.path.exists(os.path.join(proj, "made-here.txt")):
            return False, "the file was never created"
        # The explorer's row: its icon glyph and its name. The command
        # line echoes "create ./made-here.txt" — with no glyph before
        # the name, it is no row.
        def row(frame):
            return any(re.search(r"[\ue000-\uf8ff] made-here\.txt", line) for line in frame.lines)

        if first(result["frames"], row) is None:
            return False, "the created file never appeared in the explorer"
        return True, "the explorer created the file and listed it"

    return script, check


# --- write and quit, the way vim spells them --------------------------------


def second_tab():
    """Keys that open b.go in a second tab: the explorer takes the focus
    (Ctrl+E twice — close, reopen), the row below a.go is b.go, Enter
    opens it in the editor and hands the focus back."""
    return [ctrl("e"), sleep(0.5), ctrl("e"), sleep(0.8), key(b"j"), sleep(0.3), key(b"\r"), sleep(1.2)]


def read(path):
    with open(path) as handle:
        return handle.read()


@scenario("wqa-writes-every-changed-tab-and-quits", quit=False)
def wqa_writes_all_and_quits(proj):
    """Two changed tabs, `:wqa`: both files are written and the editor
    leaves by itself. The command is one command (`wqall`, `xa` is its
    twin) — not `:wq` with an `a`, and never a silence."""
    def script(proj):
        return [key(b"x"), sleep(0.3)] + second_tab() + [
            key(b"x"), sleep(0.3), typed(":wqa"), key(b"\r"), sleep(1.5)]

    def check(result):
        a, b = (read(os.path.join(proj, n)) for n in ("a.go", "b.go"))
        if a != gd.A_GO[1:] + "// dirty\n" or b != gd.B_GO[1:]:
            return False, "not both tabs were written: a.go %r… b.go %r…" % (a[:14], b[:14])
        if not result["clean"]:
            return False, "the files were written, but the editor did not leave on `:wqa`"
        return True, "every changed tab written, the editor gone — with no further key"

    return script, check


@scenario("wqa-stops-on-a-tab-whose-file-changed-on-disk")
def wqa_stops_on_a_changed_file(proj):
    """`:wqa` with a changed tab whose file was rewritten outside: the
    command stops on THAT tab — it becomes the active one, the W12
    question owns the command line — and nothing is written: not over
    the changed file, and not the tab after it."""
    def script(proj):
        def rewrite():
            write(os.path.join(proj, "a.go"), "// written outside\n")
        return [key(b"x"), sleep(0.3)] + second_tab() + [
            key(b"x"), sleep(0.3), run(rewrite), sleep(0.3),
            typed(":wqa"), key(b"\r"), sleep(1.5)]

    def check(result):
        if first(result["frames"], lambda f: "Changed on disk" in f.status) is None:
            return False, "the command did not stop on the changed file with its question"
        a, b = (read(os.path.join(proj, n)) for n in ("a.go", "b.go"))
        if a != "// written outside\n":
            return False, "the changed file was written over: %r" % a[:30]
        if b != gd.B_GO:
            return False, "the tab after the one that stopped the command was written"
        return True, "stopped on the changed tab with the question; nothing written"

    return script, check


@scenario("wq-answered-w-closes-the-tab", quit=False)
def wq_answered_w_closes(proj):
    """`:wq` meets a file changed outside: the question; the answer `w`
    writes — and the command goes on, as vim's confirm does: the tab
    closes and, it being the last, the editor leaves by itself."""
    def script(proj):
        def rewrite():
            write(os.path.join(proj, "a.go"), "// written outside\n")
        return [ctrl("e"), sleep(0.5), run(rewrite), sleep(0.3),
                typed(":wq"), key(b"\r"), sleep(1.2), key(b"w"), sleep(1.5)]

    def check(result):
        a = read(os.path.join(proj, "a.go"))
        if first(result["frames"], lambda f: "Changed on disk" in f.status) is None:
            return False, "the question was never asked"
        if a != gd.A_GO + "// dirty\n":
            return False, "the word did not write the buffer's text: %r…" % a[:24]
        if not result["clean"]:
            return False, "written, but the editor did not leave: the command did not go on"
        return True, "the answer wrote the file and the command closed the tab"

    return script, check


@scenario("wqa-answered-w-writes-the-rest-and-quits", quit=False)
def wqa_answered_w_finishes(proj):
    """`:wqa` with one tab's file changed outside and another tab changed:
    the question on the first; the answer `w` writes it — and the command
    goes on: the other tab is written and the editor leaves by itself."""
    def script(proj):
        def rewrite():
            write(os.path.join(proj, "a.go"), "// written outside\n")
        return [key(b"x"), sleep(0.3)] + second_tab() + [
            key(b"x"), sleep(0.3), run(rewrite), sleep(0.3),
            typed(":wqa"), key(b"\r"), sleep(1.2), key(b"w"), sleep(1.5)]

    def check(result):
        if first(result["frames"], lambda f: "Changed on disk" in f.status) is None:
            return False, "the question was never asked"
        a, b = (read(os.path.join(proj, n)) for n in ("a.go", "b.go"))
        if a != gd.A_GO[1:] + "// dirty\n" or b != gd.B_GO[1:]:
            return False, "not both tabs were written: a.go %r… b.go %r…" % (a[:14], b[:14])
        if not result["clean"]:
            return False, "both written, but the editor did not leave"
        return True, "the answer wrote the first tab, the command wrote the rest and left"

    return script, check


def quits_on(command, rewritten):
    """Builds a scenario: the explorer hidden (Ctrl+E), one unmodified
    file open, `command` — the editor leaves by itself. The file's
    mtime is taken before the run and compared after: `rewritten` says
    whether the command is expected to write an unmodified file."""
    def build(proj):
        seen = {}

        def script(proj):
            seen["mtime"] = os.stat(os.path.join(proj, "a.go")).st_mtime_ns
            return [ctrl("e"), sleep(0.5), typed(command), key(b"\r"), sleep(1.5)]

        def check(result):
            if not result["clean"]:
                return False, "the editor did not leave on `%s`" % command
            now = os.stat(os.path.join(proj, "a.go")).st_mtime_ns != seen["mtime"]
            if now != rewritten:
                return False, "an unmodified file was %s by `%s`" % (
                    "left alone" if rewritten else "rewritten", command)
            return True, "left on `%s`; the unmodified file %s" % (
                command, "rewritten" if rewritten else "untouched")

        return script, check
    return build


@scenario("x-leaves-an-unmodified-file-alone", quit=False)
def x_leaves_an_unmodified_file(proj):
    """`:x` on an unmodified file: the editor leaves, and the file is not
    rewritten — `:x` writes only when changes were made (vim)."""
    return quits_on(":x", rewritten=False)(proj)


@scenario("wq-writes-an-unmodified-file", quit=False)
def wq_writes_an_unmodified_file(proj):
    """`:wq` on the same file: the editor leaves, and the file IS
    rewritten — `:wq` always writes. The pair pins the difference."""
    return quits_on(":wq", rewritten=True)(proj)


@scenario("an-unknown-command-is-said-aloud")
def unknown_command_is_said_aloud(proj):
    """A command nobody knows is said aloud, as vim does (E492) — never
    dropped in silence. `:quall` is a wrong abbreviation of `:qall`."""
    def script(proj):
        return [typed(":quall"), key(b"\r"), sleep(1.0)]

    def check(result):
        if first(result["frames"], lambda f: "Not an editor command: quall" in f.status) is None:
            return False, "the wrong abbreviation was dropped in silence"
        return True, "said aloud, and the editor stayed"

    return script, check


@scenario("w-typed-in-the-explorer-saves-the-editors-file")
def w_from_the_explorer(proj):
    """`:w` typed at the explorer is the editor's command, as in vim: a
    file's commands act on the editor's tab from whichever window they
    were typed."""
    def script(proj):
        return [key(b"x"), sleep(0.3), ctrl("e"), sleep(0.5), ctrl("e"), sleep(0.8),
                typed(":w"), key(b"\r"), sleep(1.2)]

    def check(result):
        a = read(os.path.join(proj, "a.go"))
        if a != gd.A_GO[1:] + "// dirty\n":
            return False, "the editor's file was not saved from the explorer: %r…" % a[:16]
        return True, "the editor's file was saved by a command typed in the explorer"

    return script, check


@scenario("e-typed-in-the-explorer-opens-the-file-in-the-editor")
def e_from_the_explorer(proj):
    """`:e` typed at the explorer is the editor's command, as in vim: the
    file opens in the editor's tab, and the editor is raised and focused —
    the next key is the editor's (here `x` changes the opened file)."""
    def script(proj):
        return [ctrl("e"), sleep(0.5), ctrl("e"), sleep(0.8),
                typed(":e b.go"), key(b"\r"), sleep(1.2), key(b"x"), sleep(0.5)]

    def check(result):
        # The editor shows b.go, then with its first character gone — the
        # key after the command was the editor's (a buffer change; the
        # file on disk is not written). The line reads `<gutter>ackage
        # main`: a whitespace right before the "a" tells the deleted "p".
        if first(result["frames"], lambda f: "BLineThree" in text(f)) is None:
            return False, "the file never opened in the editor"
        if first(result["frames"], lambda f: "BLineThree" in text(f) and re.search(r"\sackage main", text(f))) is None:
            return False, "the editor was not focused after the command: `x` did not reach it"
        return True, "opened from the explorer, and the editor took the next key"

    return script, check


@scenario("clear-while-running-keeps-the-output")
def clear_while_running(proj):
    """Ctrl+L while a command runs clears the scrollback. The command's
    output, when it lands, must still be shown: a result belongs to its
    own command, not to whatever entry happens to be last."""
    def script(proj):
        return [ctrl("t"), sleep(1.0), typed("sleep 1; echo late-4713"), key(b"\r"), sleep(0.4),
                ctrl("l"), sleep(2.5)]

    def check(result):
        # The output line is the bare word; the typed command (cleared
        # with the rest) carried it inside a longer line.
        if first(result["frames"], lambda f: any(line.strip() == "late-4713" for line in f.lines)) is None:
            return False, "the output of the running command was dropped by the clear"
        return True, "the output landed after the clear"

    return script, check


@scenario("quit-while-a-terminal-command-runs")
def quit_during_terminal_command(proj):
    """A command still running in the terminal must not hold the editor
    hostage: the terminal closes, `:qa` exits cleanly and the terminal is
    restored (the runner enforces the clean exit)."""
    def script(proj):
        return [ctrl("t"), sleep(1.0), typed("sleep 30"), key(b"\r"), sleep(0.4), ctrl("t"), sleep(0.4)]

    def check(result):
        if showing(result, "sleep 30") is None:
            return False, "the command never reached the terminal"
        if not restores(result):
            return False, "the alternate screen was never left"
        return True, "exited cleanly with the command still running"

    return script, check


# --- runner ------------------------------------------------------------------

def run_one(binary, base, fake_bin, index, item):
    proj = gd.fresh_project(base, index)
    # A setup may also hand the editor environment of its own.
    given = item["setup"](proj) if item["setup"] else None
    script_of, check = item["build"](proj)
    env = dict(item["env"])
    env.update(given or {})
    if item["lsp"]:
        env = gd.fake_env(proj, fake_bin, **env)
    result = gd.run_editor(binary, item["args"], proj, script_of(proj), env or None, quit=item["quit"])
    result["log"] = gd.read_log(proj)
    result["name"] = item["name"]
    if not result["clean"]:
        return result, False, "the editor did not exit by itself with status 0"
    ok, why = check(result)
    return result, ok, why


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--bin", help="the swim binary to drive (default: a built product under .build)")
    parser.add_argument("--only", help="comma list of scenario names")
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--dump", action="store_true", help="print every distinct frame of each scenario")
    args = parser.parse_args()

    binary = args.bin or gd.find_binary()
    if not binary or not os.path.exists(binary):
        sys.exit("no swim binary found — build one (`swift build -c release`) or pass --bin")
    gd.check_environment()
    selected = SCENARIOS
    if args.only:
        names = set(args.only.split(","))
        selected = [s for s in SCENARIOS if s["name"] in names]
        missing = names - {s["name"] for s in selected}
        if missing:
            sys.exit("unknown scenario(s): " + ", ".join(sorted(missing)))

    work = tempfile.mkdtemp(prefix="swim-ui-matrix-")
    failed = 0
    try:
        base, fake_bin = gd.make_base(work)
        with ThreadPoolExecutor(max_workers=args.jobs) as pool:
            outcomes = list(pool.map(
                lambda item: run_one(binary, base, fake_bin, item[0], item[1]), enumerate(selected)))
        print("swim binary: %s\n" % binary)
        for result, ok, why in outcomes:
            if args.dump:
                gd.dump(result)
            print("%-44s %s %s" % (result["name"], "ok  " if ok else "FAIL", why))
        failed = sum(1 for _, ok, _ in outcomes if not ok)
        print("\n%d of %d scenarios hold" % (len(outcomes) - failed, len(outcomes)))
    finally:
        shutil.rmtree(work, ignore_errors=True)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()

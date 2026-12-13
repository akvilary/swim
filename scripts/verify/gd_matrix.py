#!/usr/bin/env python3
"""The `gd` matrix: what a late answer to "go to definition" may do.

An answer arrives between keys — after the user may have moved on. The
contract under test: it applies only while no key was pressed since the
question, so it never lands under a modal session, another window, a
half-typed command, an armed operator or a moved cursor; and a request
always names the document the cursor is actually on.

Every scenario runs the REAL editor on a pty against a fake `gopls`
(fake_gopls.py) that holds its answer long enough for the user to get
somewhere else first.

    python3 scripts/verify/gd_matrix.py --bin <swim binary> --expect red
    python3 scripts/verify/gd_matrix.py --bin <swim binary> --expect green

`--expect red`    the hazards must be OBSERVED (the harness can see them)
`--expect green`  no hazard, and `gd` keeps working before and after

Exit status 0 when the expectation holds. Needs python3 and git.
"""
import argparse
import glob
import os
import shutil
import stat
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ptyrun  # noqa: E402
import screen  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
ESC, CR = b"\x1b", b"\r"
ROOT = os.path.dirname(os.path.dirname(HERE))
# The one declaration of the terminal the editor runs on (pty and screen
# reconstruction must agree).
COLS, ROWS = 110, 30

A_GO = "package main\n\nfunc Alpha() {\n\tDefined()\n}\n"
B_GO = "package main\n\nfunc BLineThree() {\n\tb four\n}\n"
REWRITTEN = "package main\n// REWRITTEN OUTSIDE - a different size\n"


def key(data):
    return ("key", data)


def sleep(seconds):
    return ("sleep", seconds)


def run(action):
    return ("run", action)


def typed(text):
    return ("key", text.encode())


def ctrl(letter):
    return ("key", bytes([ord(letter) - 96]))


def write(path, text):
    with open(path, "w") as handle:
        handle.write(text)


QUIT = [key(ESC), sleep(0.4), typed(":qa!"), key(CR), sleep(1.0)]
GD = [typed("g"), sleep(0.4), typed("d")]


def first(frames, predicate, start=0):
    return screen.first_index(frames, predicate, start)


def between(frames, start, stop):
    """The frames strictly after `start` and before `stop` (to the end)."""
    if start is None:
        return []
    return frames[start + 1:(stop if stop is not None else len(frames))]


def shows_definition(frame):
    return "BLineThree()" in frame


# --- scenarios ----------------------------------------------------------------
# Each: `script` (the keys), `hazard` (True/False/None = observed / absent /
# inconclusive, with a sentence), optional `works` (what must hold in BOTH
# stages: gd itself keeps working), optional fake-server settings.

def plain(mode):
    def script(proj):
        steps = list(GD) + [sleep(3.0)]
        if mode == "found":
            steps += [typed("g"), sleep(0.4), typed("b"), sleep(1.5)]
        return steps

    def works(frames, log):
        if mode == "notfound":
            if first(frames, lambda f: "No definition found" in f.status) is None:
                return False, "no 'No definition found' message"
            return True, "the message shows"
        jumped = first(frames, lambda f: shows_definition(f) and "4:1" in f.status)
        if jumped is None:
            return False, "gd did not jump to b.go 4:1"
        if first(frames, lambda f: "Alpha()" in f and "1:1" in f.status, jumped) is None:
            return False, "gb did not return to a.go 1:1"
        return True, "gd jumps, gb returns"

    return {"script": script, "hazard": lambda frames, log: (False, "nothing to prevent"),
            "works": works, "modes": mode, "delays": "1", "control": True}


def write_confirm(mode):
    """The changed-on-disk prompt: armed by `:w` while the stale answer is held."""
    def script(proj):
        a = os.path.join(proj, "a.go")
        return [
            typed("i"), sleep(0.4), typed("x"), sleep(0.4), key(ESC), sleep(0.6),
        ] + GD + [
            sleep(0.8),
            run(lambda: write(a, REWRITTEN)), sleep(0.8),
            key(ESC), sleep(0.4), typed(":w"), key(CR), sleep(3.2),   # the answer lands here
            typed("a"), sleep(0.8),                                   # abort the prompt
        ] + GD + [sleep(1.8)]                                         # gd again, no session now

    def anchors(frames):
        armed = first(frames, lambda f: "Changed on disk" in f.status)
        abort = first(frames, lambda f: "Write aborted" in f.status, armed or 0)
        return armed, abort

    def hazard(frames, log):
        armed, abort = anchors(frames)
        if armed is None:
            return None, "anchor not found (the changed-on-disk prompt)"
        # No abort frame means the session could not be closed by its own key —
        # the orphaning IS the hazard; the scan then runs to the end.
        for i, frame in enumerate(between(frames, armed, abort), start=armed + 1):
            if shows_definition(frame):
                return True, "frame %d: the stale answer jumped under the prompt%s" % (
                    i, "" if abort is not None else " and orphaned the session")
            if "Changed on disk" not in frame.status:
                return True, "frame %d: the prompt was overwritten by %r" % (i, frame.status[:48])
        if abort is None:
            return None, "the prompt never closed and nothing was painted over it"
        return False, "the prompt intact until its abort key"

    def works(frames, log):
        armed, abort = anchors(frames)
        if armed is None or abort is None:
            return False, "anchors not found (prompt=%s, abort=%s)" % (armed, abort)
        if first(frames, lambda f: shows_definition(f) and "4:1" in f.status, abort) is None:
            return False, "gd after the session did not jump"
        return True, "prompt, abort, then gd jumps again"

    return {"script": script, "hazard": hazard, "works": works,
            "modes": mode + ",found", "delays": "4,0.5"}


def substitute_confirm(mode):
    """The `:s///c` walk: armed while the stale answer is held, closed by `l`."""
    def script(proj):
        return GD + [
            sleep(0.8),
            key(ESC), sleep(0.4), typed(":s/package/PKG/c"), key(CR), sleep(3.2),  # the answer lands here
            typed("l"), sleep(0.8),                                               # apply this one, quit
        ] + GD + [sleep(1.8)]

    def anchors(frames):
        armed = first(frames, lambda f: "replace with" in f.status)
        closed = first(frames, lambda f: "substitution" in f.status, armed or 0)
        return armed, closed

    def hazard(frames, log):
        armed, closed = anchors(frames)
        if armed is None:
            return None, "anchor not found (the `:s///c` prompt)"
        # No closing frame means the walk could not be closed by its own key —
        # the orphaning IS the hazard; the scan then runs to the end.
        for i, frame in enumerate(between(frames, armed, closed), start=armed + 1):
            if shows_definition(frame):
                return True, "frame %d: the stale answer jumped under the walk%s" % (
                    i, "" if closed is not None else " and orphaned the session")
            if "replace with" not in frame.status:
                return True, "frame %d: the prompt was overwritten by %r" % (i, frame.status[:48])
        if closed is None:
            return None, "the prompt never closed and nothing was painted over it"
        return False, "the prompt intact until its quit key"

    def works(frames, log):
        armed, closed = anchors(frames)
        if armed is None or closed is None:
            return False, "anchors not found (prompt=%s, closed=%s)" % (armed, closed)
        if first(frames, lambda f: shows_definition(f) and "4:1" in f.status, closed) is None:
            return False, "gd after the session did not jump"
        return True, "prompt, close, then gd jumps again"

    return {"script": script, "hazard": hazard, "works": works,
            "modes": mode + ",found", "delays": "4,0.5"}


def commit_editor():
    """Typing a commit message while the stale answer is held."""
    def script(proj):
        return GD + [
            sleep(0.8),
            ctrl("g"), sleep(1.0),           # the git panel
            typed("c"), sleep(1.0),          # the commit editor opens, insert mode, focused
            typed("ix"), sleep(3.2),         # typing — the answer lands here
            key(ESC), sleep(0.6),            # back to normal, still in the commit editor
        ]

    def hazard(frames, log):
        armed = first(frames, lambda f: "INSERT" in f.status and "Git @" in f)
        if armed is None:
            return None, "anchor not found (the commit editor typing in insert mode)"
        # The commit editor's own status has no file type and its own cursor;
        # the stolen keyboard shows up as the MAIN editor's signature.
        lost = first(frames, lambda f: "INSERT" not in f.status, armed + 1)
        if lost is None:
            return None, "the Escape key did not leave insert mode"
        signature = frames[lost].status
        if "[go]" in signature or "4:1" in signature:
            return True, "frame %d: the stale answer stole the keyboard (status: %r)" % (
                lost, signature.strip()[:60] + " … " + signature.strip()[-18:])
        if "Git @" not in frames[lost]:
            return True, "frame %d: the commit editor lost its header" % lost
        if first(frames, shows_definition, armed) is not None:
            return True, "the definition is on screen while typing a commit"
        return False, "the commit editor kept insert mode until its Escape"

    def works(frames, log):
        armed = first(frames, lambda f: "INSERT" in f.status and "Git @" in f)
        ok = armed is not None and first(frames, lambda f: "INSERT" not in f.status, armed + 1) is not None
        return ok, "commit editor anchors found" if ok else "anchors not found"

    return {"script": script, "hazard": hazard, "works": works, "delays": "4"}


HALF_TYPED = ":s/packa"


def command_typing():
    """A half-typed command line while the stale answer is held. The command
    completes into a substitution — observable on its own, independent of any
    other command's behaviour."""
    def script(proj):
        return GD + [
            sleep(0.8),
            key(ESC), sleep(0.4), typed(":"), sleep(0.4), typed("s/packa"), sleep(3.2),  # half-typed; the answer lands
            typed("ge/PKG"), sleep(0.4), key(CR), sleep(1.2),                             # `:s/package/PKG` + Enter
        ]

    def anchors(frames):
        armed = first(frames, lambda f: HALF_TYPED in f.status)
        end = first(frames, lambda f: "substitution" in f.status, (armed or 0) + 1)
        return armed, end

    def hazard(frames, log):
        armed, end = anchors(frames)
        if armed is None:
            return None, "anchor not found (half-typed command line)"
        for i, frame in enumerate(between(frames, armed, end), start=armed + 1):
            if shows_definition(frame):
                return True, "frame %d: the stale answer jumped under the command line" % i
            if HALF_TYPED not in frame.status:
                return True, "frame %d: the command line vanished: %r" % (i, frame.status[:48])
        if end is None:
            return None, "the command never completed (no substitution report)"
        return False, "the command line survived until Enter"

    def works(frames, log):
        armed, end = anchors(frames)
        if armed is None or end is None:
            return False, "anchors not found (command line=%s, completed=%s)" % (armed, end)
        if "Alpha()" not in frames[end]:
            return False, "the completed command ran on another file"
        return True, "`:s/package/PKG` ran in the origin file"

    return {"script": script, "hazard": hazard, "works": works, "delays": "4"}


def search_query():
    """Typing a search query while the stale answer is held."""
    def script(proj):
        return GD + [
            sleep(0.8),
            ctrl("f"), sleep(1.0), typed("qu"), sleep(0.4), typed("ery"), sleep(3.2),  # the answer lands here
            key(ESC), sleep(0.5), key(ESC), sleep(0.8),                                # back to the editor
        ]

    def hazard(frames, log):
        jumped = first(frames, shows_definition)
        if jumped is None:
            armed = first(frames, lambda f: "Search: query" in f)
            if armed is None:
                return None, "anchor not found (the search bar with the query)"
            return False, "the search space kept the keyboard"
        return True, "frame %d: the stale answer yanked the user out of the search" % jumped

    def works(frames, log):
        armed = first(frames, lambda f: "Search: query" in f)
        if armed is None:
            return False, "anchor not found (the search bar with the query)"
        if first(frames, lambda f: "Alpha()" in f and "Search:" not in f, armed) is None:
            return False, "Escape did not return to the editor"
        return True, "typed in the search bar, Escape returns to the editor"

    return {"script": script, "hazard": hazard, "works": works, "delays": "4"}


def armed_operator():
    """`d` armed, waiting for a motion, while the stale answer is held."""

    def script(proj):
        return GD + [
            sleep(0.8),
            typed("d"), sleep(3.4),      # armed — the answer lands here
            typed("j"), sleep(1.2),      # `dj`: two lines of the ACTIVE buffer
        ]

    def hazard(frames, log):
        jumped = first(frames, shows_definition)
        if jumped is not None:
            return True, "frame %d: the stale answer jumped under an armed operator" % jumped
        if "Alpha()" not in frames[-1]:
            return None, "the fixture's a.go is not on screen at the end"
        return False, "the armed operator stayed on its own buffer"

    def works(frames, log):
        last = frames[-1]
        if "Alpha()" in last and "package main" not in last:
            return True, "`dj` deleted a.go's first two lines, as typed"
        return False, "`dj` did not apply to a.go: %r" % " | ".join(last.lines[:3])

    return {"script": script, "hazard": hazard, "works": works, "delays": "4"}


def cursor_moved():
    """The cursor moved on while the stale answer was held."""

    def script(proj):
        return GD + [
            sleep(0.8),
            typed("j"), sleep(3.4),                       # moved — the answer lands here
            typed("g"), sleep(0.4), typed("b"), sleep(1.2),  # gb: nothing to return from
        ]

    def hazard(frames, log):
        jumped = first(frames, shows_definition)
        if jumped is not None:
            return True, "frame %d: the stale answer jumped after the cursor moved" % jumped
        return False, "no jump after the cursor moved"

    def works(frames, log):
        if first(frames, lambda f: "Alpha()" in f and "2:1" in f.status) is None:
            return False, "the cursor is not at a.go 2:1"
        if first(frames, lambda f: "No previous position" in f.status) is None:
            return False, "gb found a return point the voided jump should not have left"
        return True, "cursor at a.go 2:1; gb reports no previous position"

    return {"script": script, "hazard": hazard, "works": works, "delays": "4"}


def double_gd():
    """Two questions in flight: the first slow (b.go line 4), the second fast (b.go line 1)."""
    def script(proj):
        return GD + [
            sleep(0.8),
            typed("j"), sleep(0.4),
        ] + GD + [sleep(4.0)]          # the fast second answer, then the slow first one

    def hazard(frames, log):
        stale = first(frames, lambda f: "4:1" in f.status)
        if stale is not None:
            return True, "frame %d: the superseded first answer was applied" % stale
        return False, "the superseded first answer was dropped"

    def works(frames, log):
        if first(frames, lambda f: shows_definition(f) and "1:1" in f.status) is None:
            return False, "the second answer did not land on b.go 1:1"
        return True, "the second answer applied, the first left it alone"

    return {"script": script, "hazard": hazard, "works": works,
            "delays": "4,0.5", "lines": "3,0"}


def burst():
    """`gdj` delivered in one write against an instant server: whichever wins the race is safe."""
    def script(proj):
        return [typed("gdj"), sleep(3.0)]

    def hazard(frames, log):
        return False, "nothing to prevent — a boundary, observed"

    def works(frames, log):
        last = frames[-1]
        if shows_definition(last) and "5:1" in last.status:
            return True, "the answer won the tick: jump, then j (b.go 5:1)"
        if "Alpha()" in last and "2:1" in last.status:
            return True, "the key won the tick: no jump, j in a.go (2:1)"
        return False, "neither expected outcome: %r" % " | ".join(last.lines[:3])

    return {"script": script, "hazard": hazard, "works": works, "delays": "0", "info": True}


def double_gd_reverse():
    """Two questions in flight, answered TOGETHER and newest first — the
    out-of-order completion that overwrites a one-slot mailbox: the stale
    answer lands after the current one."""
    def script(proj):
        return GD + [
            sleep(0.8),
            typed("j"), sleep(0.4),
        ] + GD + [sleep(4.0)]          # one write answers both: #2 (b.go 1) then #1 (b.go 4)

    def landed(frames):
        return first(frames, lambda f: shows_definition(f) and "1:1" in f.status) is not None

    def hazard(frames, log):
        answered = log.count("definition answer sent")
        if answered < 2:
            return None, "the server did not answer both requests together (%d answer(s))" % answered
        if landed(frames):
            return False, "the current answer applied, the stale one dropped"
        return True, "both answers arrived; the current one was lost behind the stale one"

    def works(frames, log):
        if not landed(frames):
            return False, "the second answer did not land on b.go 1:1"
        return True, "the second answer applied"

    # Both requests must still be unanswered when the newest one's delay
    # elapses: the first holds 4 s, the second arrives 1.6 s later and
    # holds 0.3 s — so one write carries both, newest first.
    return {"script": script, "hazard": hazard, "works": works,
            "delays": "4,0.3", "lines": "3,0", "reverse": True, "requests": 2}


def commit_gd():
    """gd asked from the commit editor — after `:e` tried to give it a file:
    a scratch editor holds a message, never a document to ask about."""

    def script(proj):
        return [
            ctrl("g"), sleep(1.0),                       # the git panel
            typed("c"), sleep(1.0),                      # the commit editor opens
            key(ESC), sleep(0.5),                        # normal mode IN the commit editor
            typed(":e a.go"), key(CR), sleep(0.8),       # must be refused: no file enters
        ] + GD + [sleep(4.5)]                            # asked here; a request would answer by now

    def hazard(frames, log):
        if "definition request" in log:
            return True, "a definition request was sent from the commit editor"
        jumped = first(frames, shows_definition)
        if jumped is not None:
            return True, "frame %d: the answer stole the keyboard from the commit editor" % jumped
        return False, "no request, no jump"

    def works(frames, log):
        if first(frames, lambda f: "No file in the commit editor" in f.status) is None:
            return False, "no refusal of `:e` in the commit editor"
        if first(frames, lambda f: "No file name" in f.status and "Git @" in f) is None:
            return False, "no 'No file name' message under the commit editor"
        return True, "`:e` refused; the commit editor's own gd refused on the spot"

    return {"script": script, "hazard": hazard, "works": works, "delays": "4", "asks": False}


def server_dies():
    """The server exits right after the handshake. Its output ends, which is how
    the editor learns a server is gone: it must stay usable, reap the dead
    client on the next key, say so on `gd`, and start a fresh server at the
    next file of that language — re-opening the first one in it."""

    def script(proj):
        return [sleep(2.5),                                     # answered, then gone
                typed("l"), sleep(0.6)                          # any key of the editor's: the dead client is reaped
                ] + GD + [sleep(1.0),                           # gd: nobody left to ask
                typed(":e b.go"), key(CR), sleep(2.0),          # another file of the language: a fresh server
                typed(":e a.go"), key(CR), sleep(1.5)]          # and the first one opens in it

    def works(frames, log):
        if first(frames, lambda f: "No LSP server for this file type" in f.status) is None:
            return False, "no 'No LSP server for this file type' once the server was gone"
        started, answered = log.count("server started"), log.count("initialize answered")
        if started != 2 or answered != 2:
            return False, "expected a fresh server after the reap; log shows %d starts, %d handshakes" % (started, answered)
        opened = [line.split("didOpen ")[1].strip() for line in log.splitlines() if "didOpen " in line]
        if [uri.rsplit("/", 1)[-1] for uri in opened[-2:]] != ["b.go", "a.go"]:
            return False, "the fresh server did not take both files; it saw %s" % opened
        return True, "death noticed, reaped on a key, a fresh server took both files"

    return {"script": script, "hazard": lambda frames, log: (False, "nothing to prevent"),
            "works": works, "asks": False, "env": {"FAKE_LSP_DIE": "1"}}


def server_mask():
    """The server is started by a KEY here (Enter on the file in the explorer), not at
    launch — the spawn happens in a main-actor job. A child inherits the spawning
    thread's signal mask, and the runtime's threads keep theirs blocked: a server
    started with SIGTERM blocked cannot be stopped by the editor. The fake logs
    the mask it began with, the same way on Linux and macOS."""

    def script(proj):
        return [sleep(0.3), key(CR), sleep(1.5)]

    def works(frames, log):
        if "server started with signal mask 0000000000000000" in log:
            return True, "the server started with nothing blocked"
        seen = [line.split("signal mask ")[1] for line in log.splitlines() if "signal mask" in line]
        return False, "the server started with signals blocked (SigBlk=%s)" % (seen[0] if seen else "not logged")

    return {"script": script, "hazard": lambda frames, log: (False, "nothing to prevent"),
            "works": works, "asks": False, "args": []}


SCENARIOS = [
    ("server-signal-mask", server_mask()),
    ("server-dies-after-handshake", server_dies()),
    ("plain-found", plain("found")),
    ("plain-notfound", plain("notfound")),
    ("write-confirm-found", write_confirm("found")),
    ("write-confirm-notfound", write_confirm("notfound")),
    ("substitute-confirm-found", substitute_confirm("found")),
    ("substitute-confirm-notfound", substitute_confirm("notfound")),
    ("commit-editor-insert", commit_editor()),
    ("command-typing", command_typing()),
    ("search-query", search_query()),
    ("armed-operator", armed_operator()),
    ("cursor-moved", cursor_moved()),
    ("double-gd", double_gd()),
    ("double-gd-reverse", double_gd_reverse()),
    ("burst-gdj", burst()),
    ("gd-in-commit-editor", commit_gd()),
]


# --- fixture and runner -------------------------------------------------------

def make_workdir(prefix):
    """Where a run keeps its fixtures: `/tmp` where it can be written — the
    same short paths on a Mac as on Linux. The Mac's own temp root
    (`/var/folders/…/T/`) spells a fixture's path some thirty characters
    longer, and a status message that quotes a path (`"…" is a directory`)
    loses its reason at the edge of the bar."""
    for root in ("/tmp", None):
        try:
            return tempfile.mkdtemp(prefix=prefix, dir=root)
        except OSError:
            continue


def make_base(work):
    """A git repository with two Go files, the working tree dirty (the git
    panel's `c` offers a commit when there is a change), plus the fake server."""
    proj = os.path.join(work, "base")
    os.mkdir(proj)
    write(os.path.join(proj, "a.go"), A_GO)
    write(os.path.join(proj, "b.go"), B_GO)
    identity = ["-c", "user.name=T", "-c", "user.email=t@example.invalid"]
    for args in (["init", "-q", "-b", "main"], ["add", "-A"], identity + ["commit", "-q", "-m", "init"]):
        subprocess.run(["git", *args], cwd=proj, check=True)
    write(os.path.join(proj, "a.go"), A_GO + "// dirty\n")
    fake_bin = os.path.join(work, "fakebin")
    os.mkdir(fake_bin)
    fake = os.path.join(fake_bin, "gopls")
    shutil.copy(os.path.join(HERE, "fake_gopls.py"), fake)
    os.chmod(fake, os.stat(fake).st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    return proj, fake_bin


def fresh_project(base, index):
    """A per-scenario copy of the fixture with its own repository metadata
    (a copy of .git would point at the shared one)."""
    work = os.path.join(os.path.dirname(base), "cell-%02d" % index)
    shutil.copytree(base, work, ignore=shutil.ignore_patterns(".git"))
    shutil.rmtree(os.path.join(work, ".git"), ignore_errors=True)
    proj = work
    identity = ["-c", "user.name=T", "-c", "user.email=t@example.invalid"]
    for args in (["init", "-q", "-b", "main"], ["add", "-A"], identity + ["commit", "-q", "-m", "init"]):
        subprocess.run(["git", *args], cwd=proj, check=True)
    write(os.path.join(proj, "a.go"), A_GO + "// dirty\n")
    return proj


def fake_env(proj, fake_bin, **settings):
    """The environment that makes swim start the fake server instead of a real
    one, with the fake's behaviour for one scenario. A setting given as None
    means "not set" (a caller passes its cell's absent keys through)."""
    settings = {name: value for name, value in settings.items() if value is not None}
    env = {
        "PATH": fake_bin + os.pathsep + os.environ.get("PATH", ""),
        "FAKE_LSP_LOG": os.path.join(proj, "server.log"),
        "FAKE_LSP_TARGET": "file://" + os.path.join(proj, "b.go"),
        "FAKE_LSP_DELAYS": settings.get("delays", "4"),
        "FAKE_LSP_MODES": settings.get("modes", "found"),
        "FAKE_LSP_LINES": settings.get("lines", "3"),
        "FAKE_LSP_REVERSE": "1" if settings.get("reverse") else "0",
    }
    # anything else (e.g. FAKE_LSP_DIAGNOSTIC) passes straight through
    for name in settings:
        if name not in ("delays", "modes", "lines", "reverse"):
            env[name] = settings[name]
    return env


def run_editor(binary, args, proj, script, env=None, quit=True):
    """The real editor on a pty over `script`: a settle delay first and —
    unless a scenario must see the editor leave by ITSELF — `:qa!` last.
    Returns the raw output, whether it exited by itself with status 0, and
    the reconstructed frames."""
    tail = list(QUIT) if quit else [sleep(1.5)]
    output, clean = ptyrun.run(binary, list(args), proj, env, [sleep(1.5)] + list(script) + tail,
                               cols=COLS, rows=ROWS, quit_grace=3.0)
    return {"output": output, "clean": clean, "frames": screen.reconstruct(output, cols=COLS, rows=ROWS),
            "proj": proj}


def read_log(proj):
    path = os.path.join(proj, "server.log")
    if not os.path.exists(path):
        return ""
    with open(path) as handle:
        return handle.read()


def run_scenario(binary, base, fake_bin, name, cell, index):
    proj = fresh_project(base, index)
    result = run_editor(binary, cell.get("args", ["a.go"]), proj, cell["script"](proj),
                        fake_env(proj, fake_bin, delays=cell.get("delays"), modes=cell.get("modes"),
                                 lines=cell.get("lines"), reverse=cell.get("reverse"),
                                 **cell.get("env", {})))
    result.update({"name": name, "cell": cell, "log": read_log(proj), "work": proj})
    return result


def judge(result, expect):
    """Returns (ok, line). `None` from a hazard check means the harness could not see."""
    cell, frames, log = result["cell"], result["frames"], result["log"]
    hazard, why = cell["hazard"](frames, log)
    works, detail = (True, "") if "works" not in cell else cell["works"](frames, log)
    verdict = "observed" if hazard is True else "absent" if hazard is False else "INCONCLUSIVE"
    requests = "/".join(l.split(" ", 1)[1] for l in log.splitlines() if "definition request" in l)
    line = "hazard %-12s works %-3s | %s | %s | server: %s%s" % (
        verdict, "yes" if works else "NO", why, detail, requests or "no definition request",
        "" if result["clean"] else "  [editor did not exit cleanly]")
    if cell.get("asks", True) and log.count("definition request") < cell.get("requests", 1):
        # A scenario about a late answer proves nothing if its question was
        # never sent (a server that did not start would pass every "nothing
        # happened" check).
        return False, line + "  <-- the scenario's own question was never asked"
    if cell.get("control") or cell.get("info"):
        # The positive controls and the observed boundary are judged by what must
        # work — but only once the rule exists: before it, the boundary has a
        # third outcome (a key first, then the late answer) that is not ours to
        # pin, so the red stage only reports it.
        if cell.get("info") and expect == "red":
            return True, line
        return works and result["clean"], line
    if hazard is None:
        return False, line + "  <-- the harness cannot see this scenario"
    if expect == "red":
        # The hazard must be SEEN here; what the fix will restore is not expected yet.
        return hazard is True, line
    return hazard is False and works and result["clean"], line


def dump(result):
    """Every distinct frame of one scenario: status line and the first rows."""
    print("--- %s: %d frames" % (result["name"], len(result["frames"])))
    previous = None
    for index, frame in enumerate(result["frames"]):
        signature = (frame.lines, frame.status)      # a status-only repaint is a transition too
        if signature == previous:
            continue
        previous = signature
        print("  %2d | %-44s | %s" % (index, " | ".join(frame.lines[1:3])[:44],
                                      frame.status.strip()[:34] + " … " + frame.status.strip()[-22:]))


def find_binary():
    # The product is `Swim` (Package.swift's executable target); a
    # case-insensitive macOS volume also answers the lowercase spelling,
    # Linux does not.
    patterns = [".build/out/Products/Release-*/Swim", ".build/apple/Products/Release/Swim",
                ".build/release/Swim", ".build/debug/Swim"]
    for pattern in patterns:
        found = sorted(glob.glob(os.path.join(ROOT, pattern)))
        if found:
            return found[0]
    return None


def check_environment():
    """Fails fast, with a message that names the cause, when a matrix cannot
    run honestly: git is needed for the fixture, and a real gopls anywhere
    would win over the fake (swim looks its fixed locations up before PATH)
    — the scenarios would then silently test the wrong server."""
    if shutil.which("git") is None:
        sys.exit("git is needed for the fixture")
    real = shutil.which("gopls") or next(
        (p for p in (os.path.expanduser("~/go/bin/gopls"),) if os.path.exists(p)), None)
    if real:
        sys.exit("a real gopls is installed (%s): swim would start it instead of the fake — "
                 "the matrix needs the fake to be the only gopls" % real)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--bin", help="the swim binary to drive (default: a built product under .build)")
    parser.add_argument("--expect", choices=["red", "green"], required=True)
    parser.add_argument("--only", help="comma list of scenario names")
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--dump", action="store_true", help="print every distinct frame of each scenario")
    args = parser.parse_args()

    binary = args.bin or find_binary()
    if not binary or not os.path.exists(binary):
        sys.exit("no swim binary found — build one (`swift build -c release`) or pass --bin")
    check_environment()
    selected = SCENARIOS
    if args.only:
        names = set(args.only.split(","))
        selected = [s for s in SCENARIOS if s[0] in names]
        missing = names - {s[0] for s in selected}
        if missing:
            sys.exit("unknown scenario(s): " + ", ".join(sorted(missing)))

    work = make_workdir("swim-gd-matrix-")
    failed = []
    try:
        base, fake_bin = make_base(work)
        with ThreadPoolExecutor(max_workers=args.jobs) as pool:
            results = list(pool.map(
                lambda item: run_scenario(binary, base, fake_bin, item[1][0], item[1][1], item[0]),
                enumerate(selected)))
        print("swim binary: %s\nexpect: %s\n" % (binary, args.expect))
        for result in results:
            if args.dump:
                dump(result)
            ok, line = judge(result, args.expect)
            print("%-26s %s  %s" % (result["name"], "ok  " if ok else "FAIL", line))
            if not ok:
                failed.append(result)
        print()
        print("%d of %d scenarios as expected (%s)" % (len(results) - len(failed), len(results), args.expect))
    finally:
        shutil.rmtree(work, ignore_errors=True)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()

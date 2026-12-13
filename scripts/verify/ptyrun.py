"""Runs the swim binary on a fresh pty and feeds it a timed script.

The one piece of plumbing shared by every end-to-end check: a real
terminal (a pty), the real editor process, raw bytes in, raw bytes out.
Only the Python standard library, so the same code runs on Linux and
macOS.

A script is a list of steps, each one of:

    ("sleep", seconds)          wait
    ("key", bytes)              write raw bytes to the terminal
    ("run", callable)           do something on the host between keys
    ("resize", (cols, rows))    resize the pty (SIGWINCH for the editor)
    ("signal", signum)          deliver a signal to the editor (`kill`)

`run` returns the raw byte stream the editor wrote and its wait status.
The editor is expected to exit by itself (the script ends with `:qa!`);
if it does not within `quit_grace` seconds it is killed and the status
says so.
"""
import fcntl
import os
import pty
import signal
import struct
import termios
import threading
import time


def run(binary, args, cwd, env=None, script=(), *, cols, rows, quit_grace=4.0):
    """Runs the editor on a `cols` x `rows` pty. Returns (output_bytes, exited_cleanly: bool)."""
    # The child changes directory before it execs: a relative path would
    # then point somewhere else.
    binary = os.path.abspath(binary)
    pid, master = pty.fork()
    if pid == 0:
        # The child sets its own window size BEFORE the editor can ask
        # for it — no race with the parent, and the pty is already this
        # process's controlling terminal (pty.fork did setsid + TIOCSCTTY).
        try:
            fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
            os.chdir(cwd)
            if env:
                os.environ.update(env)
            os.environ.setdefault("TERM", "xterm-256color")
            os.execv(binary, [binary, *args])
        except BaseException:
            os._exit(127)

    out = bytearray()

    def reader():
        while True:
            try:
                chunk = os.read(master, 65536)
            except OSError:
                break
            if not chunk:
                break
            out.extend(chunk)

    thread = threading.Thread(target=reader, daemon=True)
    thread.start()

    for kind, value in script:
        if kind == "sleep":
            time.sleep(value)
        elif kind == "key":
            try:
                os.write(master, value)
            except OSError:
                pass  # the editor is gone; the cell reports it
        elif kind == "run":
            value()
        elif kind == "signal":
            # To the editor itself, from the outside — what `kill` does.
            os.kill(pid, value)
        elif kind == "resize":
            # From the master side: the kernel delivers SIGWINCH to whatever
            # runs on the other end of the pty, exactly as a real resize would.
            cols, rows = value
            fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))

    deadline = time.time() + quit_grace
    status = None
    while time.time() < deadline:
        done_pid, st = os.waitpid(pid, os.WNOHANG)
        if done_pid:
            status = st
            break
        time.sleep(0.05)
    if status is None:
        os.kill(pid, signal.SIGKILL)
        _, status = os.waitpid(pid, 0)
        clean = False
    else:
        clean = os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0
    try:
        os.close(master)
    except OSError:
        pass
    thread.join(timeout=2.0)
    return bytes(out), clean

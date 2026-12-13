#!/usr/bin/env python3
"""A fake `gopls` with one purpose: answer `textDocument/definition` LATE
and on demand, so a test can land an answer while the editor is doing
something else.

It speaks just enough LSP over stdio to make swim's client ready (an
`initialize` result with a `capabilities` object), then answers each
definition request after its own delay, with its own result. Everything
is driven by the environment, one editor run at a time:

    FAKE_LSP_LOG      where every message is logged with a timestamp
    FAKE_LSP_TARGET   the uri a found answer points at
    FAKE_LSP_DELAYS   comma list of per-request delays in seconds
                      (the last value repeats; default 1)
    FAKE_LSP_MODES    comma list of per-request outcomes: found | notfound
    FAKE_LSP_LINES    comma list of per-request 0-based target lines
    FAKE_LSP_REVERSE  "1": every request that arrives while an older one is
                      still unanswered is answered TOGETHER with it, newest
                      first, in ONE write, one delay after the newest
                      arrival — the out-of-order completion a sequential
                      server cannot produce
    FAKE_LSP_DIAGNOSTIC  a message: one second after a document is opened,
                      publish it as an error diagnostic on that document's
                      first line (server-initiated, no request of ours)
    FAKE_LSP_DIE      "1": the FIRST server the editor starts exits right
                      after answering initialize — the crash + reap path

swim finds this script through its PATH fallback: a server whose usual
locations do not exist is looked up along PATH, the way a shell does.
"""
import json
import os
import signal
import sys
import threading
import time

LOG = os.environ.get("FAKE_LSP_LOG", "/tmp/fake-gopls.log")
TARGET = os.environ.get("FAKE_LSP_TARGET", "")
REVERSE = os.environ.get("FAKE_LSP_REVERSE") == "1"
DIAGNOSTIC = os.environ.get("FAKE_LSP_DIAGNOSTIC", "")
DIE = os.environ.get("FAKE_LSP_DIE") == "1"   # exit right after answering initialize (the crash + reap path)


def _list(name, default):
    raw = os.environ.get(name, "")
    return raw.split(",") if raw else [default]


DELAYS = [float(v) for v in _list("FAKE_LSP_DELAYS", "1")]
MODES = _list("FAKE_LSP_MODES", "found")
LINES = [int(v) for v in _list("FAKE_LSP_LINES", "3")]


def log(message):
    with open(LOG, "a") as handle:
        handle.write("%.3f %s\n" % (time.time(), message))


def frame(obj):
    body = json.dumps(obj).encode("utf-8")
    return ("Content-Length: %d\r\n\r\n" % len(body)).encode("ascii") + body


def send(wire):
    sys.stdout.buffer.write(wire)
    sys.stdout.buffer.flush()


def describe(ordinal):
    """(delay, outcome, 0-based line) of request number `ordinal`."""
    pick = lambda values, default: values[min(ordinal, len(values) - 1)] if values else default  # noqa: E731
    return pick(DELAYS, 1.0), pick(MODES, "found"), pick(LINES, 3)


def answer(mid, ordinal):
    """The wire bytes answering request `mid`, which was definition request
    number `ordinal` (0-based)."""
    _, outcome, line = describe(ordinal)
    result = None if outcome == "notfound" else {
        "uri": TARGET, "range": {"start": {"line": line, "character": 0},
                                 "end": {"line": line, "character": 4}}}
    return frame({"jsonrpc": "2.0", "id": mid, "result": result})


def read_message():
    length = None
    while True:
        line = sys.stdin.buffer.readline()
        if not line:
            return None
        if line in (b"\r\n", b"\n"):
            break
        if line.lower().startswith(b"content-length:"):
            length = int(line.split(b":", 1)[1].strip())
    return json.loads(sys.stdin.buffer.read(length).decode("utf-8")) if length else {}


# --- reverse mode: one write for a whole batch of answers, newest first ------
_pending = []            # [(ordinal, mid, arrival, delay)]
_lock = threading.Lock()


def flusher():
    """Answers every request still pending once the newest of them has
    waited its delay — all in ONE write, so they land in one read."""
    while True:
        time.sleep(0.002)
        with _lock:
            if not _pending or time.time() < _pending[-1][2] + _pending[-1][3]:
                continue
            batch, _pending[:] = list(_pending), []
        os.write(1, b"".join(answer(mid, ordinal) for ordinal, mid, _, _ in reversed(batch)))
        for ordinal, mid, _, _ in batch:
            log("definition answer sent (#%d: %s)" % (ordinal + 1, describe(ordinal)[1]))


def publish_diagnostic(_, uri):
    """A server-initiated publish one second after the didOpen: the editor
    must show it without any key of ours."""
    time.sleep(1.0)
    os.write(1, frame({
        "jsonrpc": "2.0", "method": "textDocument/publishDiagnostics",
        "params": {"uri": uri, "diagnostics": [{
            "range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 7}},
            "severity": 1, "message": DIAGNOSTIC}]}}))
    log("diagnostic published")


def has_died_before():
    """FAKE_LSP_DIE ends ONE server — the scenario's — not every server the
    editor starts afterwards; the log (per project) remembers the first death."""
    try:
        with open(LOG) as handle:
            return "exiting after the handshake" in handle.read()
    except OSError:
        return False


def signal_mask():
    """The signals this server started with BLOCKED, as the 16-hex-digit mask
    `/proc` reports. A child inherits the mask of the thread that spawned it —
    a server whose editor spawned it with SIGTERM blocked cannot be stopped by
    that editor. Asked of the thread itself (pthread_sigmask), so the answer
    is the same on Linux and on macOS, which has no `/proc`."""
    blocked = signal.pthread_sigmask(signal.SIG_BLOCK, [])  # blocks nothing: an empty set only reads the mask
    return "%016x" % sum(1 << (int(number) - 1) for number in blocked)


def main():
    log("server started with signal mask %s" % signal_mask())
    if REVERSE:
        threading.Thread(target=flusher, daemon=True).start()
    ordinal = 0
    while True:
        message = read_message()
        if message is None:
            log("stdin closed")
            return
        method, mid = message.get("method"), message.get("id")
        if method == "initialize":
            send(frame({"jsonrpc": "2.0", "id": mid, "result": {"capabilities": {}}}))
            log("initialize answered")
            if DIE and not has_died_before():
                log("exiting after the handshake")
                return
        elif method == "textDocument/didOpen":
            uri = message.get("params", {}).get("textDocument", {}).get("uri")
            log("didOpen %s" % uri)
            if DIAGNOSTIC:
                log("diagnostic scheduled for the opened document")
                threading.Thread(target=publish_diagnostic, args=(mid, uri), daemon=True).start()
        elif method == "textDocument/definition":
            delay, outcome, line = describe(ordinal)
            log("definition request #%d (hold %.1fs, %s, line %d)" % (ordinal + 1, delay, outcome, line))
            if REVERSE:
                with _lock:
                    _pending.append((ordinal, mid, time.time(), delay))
            else:
                time.sleep(delay)
                send(answer(mid, ordinal))
                log("definition answer sent (#%d: %s)" % (ordinal + 1, outcome))
            ordinal += 1
        elif mid is not None:
            send(frame({"jsonrpc": "2.0", "id": mid, "result": None}))


if __name__ == "__main__":
    main()

"""Reconstructs what a pty byte stream actually showed on screen.

A small ANSI interpreter for the sequences a diff-painting TUI emits:
CUP (absolute cursor position), relative moves, EL (erase line), ED
(erase display), SGR and private sequences (skipped — text only),
carriage return / newline, and the alt-screen switch. A frame is
snapshotted at every cursor-style write (DECSCUSR), which the renderer
emits once per painted frame, and once more at the end of the stream —
the screen as it stood when the editor left the alt screen.
"""
import re

_TOKEN = re.compile(
    r"\x1b\[([0-9; ]*)([A-Za-z@`])"        # CSI: params (DECSCUSR has SP) + final
    r"|\x1b\[[?>=!][0-9;]*[A-Za-z@`~]"     # private CSI (> = ? ! prefix)
    r"|\x1b\][^\x07\x1B]*(?:\x07|\x1b\\)"  # OSC (title, hyperlinks)
    r"|\x1b[()][0-9A-Za-z]"                # charset designation
    r"|\x1b[NOMcDE78=>]"                   # two-byte escapes
    r"|\r|\n|\t|[^\x1b\r\n\t]+"
)


class Frame:
    """One painted screen: every non-empty row, stripped."""

    def __init__(self, rows):
        self.rows = rows
        self.lines = [row.rstrip() for row in rows if row.strip()]
        self.status = rows[-1].strip() if rows else ""

    def __contains__(self, needle):
        return any(needle in line for line in self.lines)

    def __repr__(self):
        return "Frame(" + " | ".join(self.lines[:3]) + " … " + self.status + ")"


def reconstruct(stream, cols, rows):
    """Reconstructs the screens a `cols` x `rows` terminal showed. Returns
    the list of frames, oldest first (the last = the final screen)."""
    start = stream.find(b"\x1b[?1049h")          # alt screen on
    end = stream.find(b"\x1b[?1049l", start)     # alt screen off
    if end < 0:
        end = len(stream)
    data = stream[start:end].decode("utf-8", errors="replace")

    def blank():
        return [[" "] * cols for _ in range(rows)]

    screen = blank()
    r = c = 0
    frames = []

    for m in _TOKEN.finditer(data):
        tok = m.group(0)
        if tok.startswith("\x1b[") and m.group(2) is not None:
            raw = m.group(1).replace(" ", "")
            fin = m.group(2)
            parts = [int(p) if p else None for p in raw.split(";")] if raw else []

            def arg(i, default):
                if i < len(parts) and parts[i] is not None:
                    return parts[i]
                return default

            n1 = arg(0, None)
            if fin in "Hf":
                r = min(rows - 1, max(0, arg(0, 1) - 1))
                c = min(cols - 1, max(0, arg(1, 1) - 1))
            elif fin == "J":
                if (n1 or 0) == 2:
                    screen = blank()
            elif fin == "K":
                mode = n1 or 0
                lo, hi = (c, cols) if mode == 0 else (0, c + 1) if mode == 1 else (0, cols)
                for x in range(lo, hi):
                    screen[r][x] = " "
            elif fin == "A":
                r = max(0, r - (n1 or 1))
            elif fin == "B":
                r = min(rows - 1, r + (n1 or 1))
            elif fin == "C":
                c = min(cols - 1, c + (n1 or 1))
            elif fin == "D":
                c = max(0, c - (n1 or 1))
            elif fin == "G":
                c = min(cols - 1, max(0, (n1 or 1) - 1))
            elif fin == "q":
                frames.append(Frame(["".join(row) for row in screen]))
        elif tok == "\r":
            c = 0
        elif tok == "\n":
            r = min(rows - 1, r + 1)
        elif tok == "\t":
            c = min(cols - 1, (c // 8 + 1) * 8)
        elif tok.startswith("\x1b"):
            pass
        else:
            for ch in tok:
                if r < rows and c < cols:
                    screen[r][c] = ch
                c += 1
                if c >= cols:
                    c, r = 0, min(rows - 1, r + 1)

    frames.append(Frame(["".join(row) for row in screen]))
    return frames


def first_index(frames, predicate, start=0):
    """The index of the first frame at or after `start` satisfying the
    predicate, or None."""
    for i in range(start, len(frames)):
        if predicate(frames[i]):
            return i
    return None

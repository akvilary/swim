# ADR 0004: The static search header — a full-width bar above the split

- **Status:** Accepted
- **Date:** 2026-12-02
- **Ships in:** v0.1.35 (SearchBarWindow, LayoutManager, Spaces, Application)

## Context

The advanced search wizard (ADR 0003's window) asks three questions whose
prompts — ` Advanced search: `, ` Extension: `, ` Case-sensitive (y/n): ` —
lived inside the search results window: a 1/3-width side panel (30 columns
at the common terminal width, 60 is the app's minimum). Long prompts starved
the typing cells; the count plate truncated; every prompt-width compromise
was a fight against the panel's geometry. The request: the input line and
the hint occupy the FULL terminal width, the tree|preview split below.

The window model made the naive reading impossible: a window is ONE
rectangle, windows never overlap (paint order over `Space.windows`'
dictionary iteration is not deterministic), so "full-width rows 0-1 above a
30-column window with a preview beside it" cannot be drawn by the existing
windows — a full-width surface must be its own window.

## Decision

**A static full-width header bar.** `SearchBarWindow` — rows 0-1, full
width, in BOTH input and menu modes; the tree|preview split sits below it
at `y = 2` and NEVER moves (no relayout on insert↔menu transitions). In
input mode the bar renders the input row and the phase hint; in menu mode
the two-row plate (query+spec / count or spinner). The layout is a branch
of the search space's geometry (`LayoutManager.searchBarHeight`).

**A passive mirror, not a second state machine.** The bar holds no state
and is never focused (Space.focusable excludes it — keys belong to the
search window): it projects SearchResultsWindow's input/plate state the way
the status bar projects the command line (`commandSource` — the weak
source, pulled on every repaint). The search window keeps every bit of the
logic — phases, keys, search, the Esc law, freshness; only the RENDERING
of its header moved out. The insert caret is computed at the bar's width
(the search window's own caret override is deleted — while input runs, the
bar's is the space's only caret). The scan's spinner is TICKED by the bar
(the renderer owns the animation): the mirrored window may be hidden under
a preview maximize while the bar still shows the glyph.

**Maximize treats the bar as chrome.** It is excluded from
`maximizeHidden` (beside the status bar) and its rows are reserved for a
maximized search window (the identity check: the maximized window in the
search space is searchResults or preview, both below the bar) — hiding the
bar would blind insert-mode typing and drop the caret, since the bar is the
search chrome's only renderer.

## Consequences

- Prompts have room; the plate never truncates at the panel's width; the
  wizard's typing surface scrolls at the full terminal width.
- The split below never jumps on mode transitions.
- The mirror is live by construction: `Space.update()` polls every window
  before updating any (a landing consumed by one window's poll is visible
  to every window's update in the same pass), and every landing re-renders
  through the nested `requestRender()` pass; the bar re-reads the source
  on each repaint — no cache to go stale.
- The base Window gained `drawPlateRow` (row-parameterized; `drawHeader`
  delegates) — one painter for the headerPlate mechanism and the bar's two
  rows, closing a duplication lamented when the search window's private
  twin was born.

## Alternatives considered

- **The dynamic bar** (visible only during input; the plate stays inside
  the panel in menu mode): rejected — a relayout on every insert↔menu
  transition (`a`/`i`/submit/Esc), the split jumping two rows each way.
- **No bar — the search window becomes its own full-width strip** (its rect
  collapsing to its two header rows during input, the preview taking the
  body): the AK-47 option — dramatically simpler (~80 lines, zero new
  windows, every maximize/spinner/ordering concern impossible rather than
  fixed) — rejected deliberately: it hides the preview during input, keeps
  the plate truncated in the panel, and jumps the layout at the
  transitions. The cosmetics the static bar buys were judged worth the
  machinery; this ADR records that judgment.
- **Moving the input into the status bar** (the command-line surface):
  rejected — the request was a full-width TOP header with a hint row;
  the status bar is a bottom, shared, single-row surface with a fixed
  right block.

## References

- ARCHITECTURE.md — the search section (the bar, the static split), the
  Window base section (`drawInputRow`/`drawPlateRow`), LayoutManager,
  Spaces
- Sources/Swim/Window/SearchBarWindow.swift; Sources/Swim/App/LayoutManager.swift
- Tests/SwimTests/SearchBarWindowTests.swift

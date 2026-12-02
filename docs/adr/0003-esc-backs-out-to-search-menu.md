# ADR 0003: Esc in the search window's insert mode backs out to the menu

- **Status:** Accepted
- **Date:** 2026-12-02
- **Ships in:** v0.1.35 (SearchResultsWindow)
- **Amends:** the ARCHITECTURE.md search-section law "Escape closes the space from EITHER mode — one key, one meaning"

## Context

Until v0.1.34 the search window's `Escape` had one meaning everywhere in the
search space: close it. That law was deliberate — recorded in the search
section's keys list — and set the window apart from its siblings: the branch
picker's insert Esc leaves the typing phase and resets the filter, the git
log's insert Esc returns to the list KEEPING its query.

v0.1.35 grew the search window a second input shape: the advanced wizard
(`a` / Ctrl+Shift+F) — three sequential questions (query → file extensions →
case sensitivity) whose answers exist only in the input buffer until the
last Enter runs the search. Two things broke under the old law:

1. An Esc in the wizard's third phase would close the whole search space and
   discard three answers at once — while the session's previous results
   tree, which the window still holds, would reappear on the next open
   anyway. The input would be lost, the data would not.
2. The session's FIRST open lands in the query input (by design, since the
   session-restore change) — and with no session behind it, Esc there CLOSED
   the window, while `a` (the wizard's key) lives in menu mode. The wizard
   was reachable on a first open only through the Ctrl+Shift+F hotkey — and
   a terminal that claims that combo for its own binding (Ghostty does)
   turns the first open into a dead end: input → Esc → the window closes →
   reopen → input again.

## Decision

`Escape` in insert mode — either shape, plain query or wizard — ALWAYS
backs out one level to the menu view, through the same restore path
`reopen`'s session branch uses (`restoreMenuView`: menu mode, the wizard's
phase dropped, the synchronous freshness walk over the tree's leaves, rows
ensured, the preview re-bound). From menu mode Esc closes, as before. The
window never closes from the input directly — closing from insert is
Esc, Esc.

The never-searched session (the first open's Esc) lands in the EMPTY menu
view: the freshness walk no-ops on a nil root, and the plate shows the entry
keys (` (i/a: search/advanced) `) instead of a lying count — the input is no
dead end, the wizard one `a` away in every terminal.

This is the picker's and the log's grammar exactly (insert Esc → the list,
menu Esc → close) — the three input-surface windows now share one law.

## Consequences

- The plain input's Esc changed with the wizard's: typing `i` and Esc
  returns to the tree instead of closing the window. Closing is one more
  Esc away, as in the picker and the log.
- The rule is state-INDEPENDENT and predictable: which key does what never
  depends on invisible session state.
- The restore path is one shared function (`restoreMenuView`), not a second
  inline copy of reopen's branch — the freshness walk runs on every arrival
  at the menu view from anywhere.
- The back-out transition also drops the wizard's phase, so a stale phase
  cannot leak into a later plain query.
- Ctrl+Shift+F stays bound (terminals that deliver it — WezTerm, foot,
  xterm level 2 — keep the one-key entry); where the terminal claims the
  combo (Ghostty), the byte never arrives and Esc → `a` is the path.

## Alternatives considered

- **The old law unchanged:** rejected — the wizard's three-answer
  investment vs. a close that also discards a draft while the results tree
  survives anyway.
- **State-dependent cancel-or-close** (cancel when session state or a scan
  is behind the input, close on the first open): an intermediate design,
  rejected in review — which of the two happens depends on invisible
  session state, and its close-arm keeps the Ghostty first-open dead end.
- **Split semantics — plain Esc closes, wizard Esc cancels:** rejected —
  one key, two meanings, inside one mode.
- **A new global hotkey for terminals that claim Ctrl+Shift+F:** rejected —
  every combo carries its own claim risk, and Esc → `a` is
  terminal-independent; the wizard's menu key IS the entry.
- **Backspace-on-empty steps the wizard back a phase:** rejected (the
  user's decision) — the wizard stays strictly forward; the sibling
  windows' per-phase buffers exist precisely to restore typing on cancel,
  a trade this design does not make.

## References

- ARCHITECTURE.md — the search section's "Query input" and "Escape" law
- Sources/Swim/Window/SearchResultsWindow.swift (`restoreMenuView`,
  `handleInputKey`)
- Tests/SwimTests/AdvancedSearchFlowTests.swift
  (`escFromTheFirstOpenLandsInTheMenuView`,
  `firstOpenEscThenAEntersTheWizard`,
  `escCancelsTheWizardToTheMenuView`,
  `escCancelsThePlainInputToTheMenuView`)

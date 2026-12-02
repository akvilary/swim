import Foundation
import SwimCore

/// The search space's full-width header strip — a PASSIVE mirror
/// window, the status bar's `commandSource` idiom's second instance:
/// while the search window takes input (the plain query or the
/// advanced wizard) it renders the input row and the phase hint;
/// while the results are browsed it renders the two-row plate (the
/// query line, the count line). The search window owns ALL the
/// state and logic — this window owns only the full-width geometry
/// the search window's own narrow rect cannot give it: the layout
/// reserves rows 0-1 for the bar and the tree|preview split below
/// never moves (the static search header — ADR 0004).
///
/// Liveness is inherited, not built: `Space.update()` repaints every
/// visible window on the key branch and on every spinner tick, and
/// every landing re-renders through the nested `requestRender()` pass
/// — the bar re-reads the source on each of those, so there is no
/// cache to go stale. The bar is never focused (`Space.focusable()`
/// filters it out — keys belong to the search window), holds no
/// state, and drives no logic: a projection surface, exactly the way
/// the status bar projects the command line. The scan's spinner
/// animation is driven from HERE — the renderer owns the animation
/// (the SpinnerWindow conformance): the source may be hidden (a
/// preview maximize) while the bar still shows its glyph.
class SearchBarWindow: Window {
    /// The mirrored search window — the status bar's `commandSource`
    /// shape. Weak: the Application owns both for the process
    /// lifetime; headless tests hold the source strongly.
    weak var source: SearchResultsWindow?

    // MARK: - SpinnerWindow (the renderer owns the animation)

    var spinnerActive: Bool {
        visible && (source?.isSearching ?? false)
    }

    func tickSpinner() {
        // The spinner VALUE lives on the source (the plate's count
        // line embeds its glyph); the tick advances it there. The
        // source's own conformance is gone on purpose: a hidden
        // source must not freeze the visible bar's animation.
        source?.tickSpinner()
    }

    // MARK: - Drawing

    override func update() {
        clear()
        guard let src = source else { return }
        if src.inputMode {
            drawInputRow(prompt: src.activePrompt, text: src.inputBuffer, caret: src.inputCursorPos)
            if !src.phaseHint.isEmpty {
                // Only a question that needs explaining gets its hint
                // row — the query question carries none (it is the
                // search box itself), and so does the plain input.
                drawPlateRow(src.phaseHint, row: 1, fg: Theme.fg)
            }
        } else {
            drawPlateRow(src.plateQueryLine, row: 0, fg: Theme.fg)
            drawPlateRow(src.plateCountLine, row: 1, fg: Theme.fg)
        }
    }

    // MARK: - The typing caret

    /// The insert caret of the mirrored input row, computed at THIS
    /// window's full width — while the source takes input it is the
    /// only non-nil cursor in the search space (the source's own
    /// override is gone; the status bar's command caret is mutually
    /// exclusive with insert by focus rules, so the aggregation
    /// stays deterministic). Own `visible` guards an invisible
    /// mirror no less than the source's flags.
    override func cursorRenderInfo() -> CursorRenderInfo? {
        guard visible, let src = source,
              src.visible, src.focused, src.inputMode else { return nil }
        guard let col = inputCaretCol(prompt: src.activePrompt, text: src.inputBuffer, caret: src.inputCursorPos) else { return nil }
        return .insertCaret(row: y, col: x + col)
    }
}

extension SearchBarWindow: SpinnerWindow {}

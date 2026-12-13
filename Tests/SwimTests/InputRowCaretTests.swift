import Testing
import SwimCore
@testable import Swim

/// The shared input-row caret math (`Window.inputCaretCol` — ONE
/// implementation behind the branch picker's, the git log's and the
/// search's input rows, three byte-identical copies before it
/// existed): the column is the prompt's width plus the InputLine
/// window's caret offset, nil past the window edge — the same
/// numbers `drawInputRow` draws from, pinned here so the drawn text
/// and the rendered caret can never drift apart.
@MainActor
struct InputRowCaretTests {

    private func makeWindow(width: Int) -> Window {
        let w = Window(x: 0, y: 0, width: width, height: 5)
        return w
    }

    @Test func caretParksAtPromptEndOnEmptyText() {
        let w = makeWindow(width: 40)
        #expect(w.inputCaretCol(prompt: " Search: ", text: "", caret: 0) == 9)
    }

    @Test func caretFollowsTyping() {
        let w = makeWindow(width: 40)
        #expect(w.inputCaretCol(prompt: " Search: ", text: "hello", caret: 5) == 14)
    }

    @Test func columnIsWithinTheWindowNotTheScreen() {
        // The helper returns the column INSIDE the window — the
        // caller adds the window's own x for the screen column.
        let w = makeWindow(width: 40)
        w.x = 10
        #expect(w.inputCaretCol(prompt: " Search: ", text: "hi", caret: 2) == 11)
    }

    @Test func nilPastTheWindowEdge() {
        // A prompt wider than the window: the caret has no cell.
        let w = makeWindow(width: 5)
        #expect(w.inputCaretCol(prompt: " Search: ", text: "", caret: 0) == nil)
    }

    @Test func overflowSlidesToTheTail() {
        // Text longer than the capacity: the InputLine window rests
        // on the tail, the caret rides its end — the col stays inside.
        let w = makeWindow(width: 20)
        // capacity = 20 - 9 - 2 = 9; "0123456789ABCDEF" (16 chars):
        // the resting tail shows the last 9, the caret at the text's
        // end sits 9 cells past the window's start.
        #expect(w.inputCaretCol(prompt: " Search: ", text: "0123456789ABCDEF", caret: 16) == 18)
    }

    @Test func degenerateCapacityStillYieldsAPromptEndCaret() {
        // A prompt leaving no typing cells (the half-screen minimum's
        // narrowest case): nothing is visible, the caret parks at the
        // prompt's end rather than firing past the edge.
        let w = makeWindow(width: 10)
        #expect(w.inputCaretCol(prompt: " Search: ", text: "abc", caret: 3) == 9)
    }
}

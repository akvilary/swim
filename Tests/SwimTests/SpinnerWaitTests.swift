import Testing
import Foundation
@testable import Swim

/// `SpinnerWait`: a tick only while the wait runs and its window is
/// shown — an idle editor animates nothing.
@MainActor
@Suite struct SpinnerWaitTests {

    private func shownWindow() -> (FileExplorerWindow, StubDelegate) {
        let stub = StubDelegate()
        let window = FileExplorerWindow()
        window.visible = true
        window.delegate = stub
        return (window, stub)
    }

    @Test func ticksWhileTheWaitRunsThenStops() async {
        let (window, stub) = shownWindow()
        let wait = SpinnerWait()
        #expect(!wait.isActive)
        wait.begin(shownBy: window)
        #expect(wait.isActive)
        let first = wait.glyph
        // The tick advances the spinner and repaints the window.
        let advanced = await eventually { wait.glyph != first }
        #expect(advanced)
        await eventually { stub.renders > 0 }
        #expect(stub.renders > 0)

        wait.end()
        #expect(!wait.isActive)
        let stopped = wait.glyph
        let rendersAtEnd = stub.renders
        try? await Task.sleep(for: .milliseconds(350))
        #expect(wait.glyph == stopped, "the spinner went on after the wait ended")
        #expect(stub.renders == rendersAtEnd, "a tick painted after the wait ended")
    }

    @Test func aBeginWhileRunningKeepsTheOneWait() async {
        let (window, _) = shownWindow()
        let wait = SpinnerWait()
        wait.begin(shownBy: window)
        wait.begin(shownBy: window)            // a restarted fetch lands in the same wait
        wait.end()
        #expect(!wait.isActive, "two begins left a second timer behind")
        let glyph = wait.glyph
        try? await Task.sleep(for: .milliseconds(250))
        #expect(wait.glyph == glyph)
    }

    @Test func aHiddenWindowIsNotRepainted() async {
        let stub = StubDelegate()
        let window = FileExplorerWindow()
        window.visible = false
        window.delegate = stub
        let wait = SpinnerWait()
        wait.begin(shownBy: window)
        try? await Task.sleep(for: .milliseconds(350))
        #expect(stub.renders == 0, "a hidden window was repainted")
        wait.end()
    }

    @Test func theWaitOutlivingItsWindowIsQuiet() async {
        // The window is held weakly: a wait that outlives it ticks
        // nothing and still ends cleanly.
        var window: FileExplorerWindow? = FileExplorerWindow()
        window?.visible = true
        let wait = SpinnerWait()
        wait.begin(shownBy: window!)
        window = nil
        try? await Task.sleep(for: .milliseconds(250))
        #expect(wait.isActive)
        wait.end()
        #expect(!wait.isActive)
    }
}

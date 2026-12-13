import Foundation
import Testing
@testable import Swim

/// The action gate of `Window.act`: a key's own command runs off the key.
/// The key handler returns at once, the window is busy until the action
/// lands, and the window repaints through the application (which drops the
/// window's keys meanwhile — Application's side, driven by the pty matrix).
@MainActor
@Suite struct WindowActionTests {

    @Test func theKeyReturnsAtOnceAndTheActionLandsLater() async {
        let stub = StubDelegate()
        let w = FileExplorerWindow()
        w.delegate = stub
        var done = false
        w.act {
            try? await Task.sleep(for: .milliseconds(60))
            done = true
        }
        // At once: busy, nothing done yet — the key that asked is long gone.
        #expect(w.isActing)
        #expect(!done)
        #expect(stub.renders == 0)
        await waitUntil(w) { !$0.isActing }
        #expect(done)
        // The landing repaints through the application, exactly once.
        #expect(stub.renders == 1)
        #expect(w.dirty)
    }

    @Test func aSecondRequestWhileActingIsDropped() async {
        let stub = StubDelegate()
        let w = FileExplorerWindow()
        w.delegate = stub
        var ran: [Int] = []
        w.act {
            try? await Task.sleep(for: .milliseconds(60))
            ran.append(1)
        }
        w.act { ran.append(2) }         // dropped: one action at a time
        await waitUntil(w) { !$0.isActing }
        #expect(ran == [1])
        // After the landing the window takes actions again.
        w.act { ran.append(3) }
        await waitUntil(w) { !$0.isActing }
        #expect(ran == [1, 3])
    }

    @Test func aFailedActionStillLands() async {
        // An action that throws must not leave the window busy forever.
        let stub = StubDelegate()
        let w = FileExplorerWindow()
        w.delegate = stub
        struct Boom: Error {}
        var caught = false
        w.act {
            do { throw Boom() } catch { caught = true }
        }
        await waitUntil(w) { !$0.isActing }
        #expect(caught)
        #expect(stub.renders == 1)
    }
}

import Testing
import Foundation
import SwimCore
@testable import Swim

/// A MODAL session — the changed-on-disk write confirm, the `:s///c`
/// walk — owns the editor from its first prompt until its quit key, and
/// the buffer it was armed against must not be swapped underneath it
/// (`hasInteractiveSession` is what the external-change sweep reads to
/// skip the active tab). The window facts; what the app does with them
/// is verified against the real binary (scripts/verify).
@MainActor
struct InteractiveSessionTests {

    /// A `:s///c` walk owns the editor from the first prompt until its
    /// quit key; before and after, the editor holds no session.
    @Test func aSubstituteConfirmSessionOwnsTheEditorUntilItEnds() {
        let w = makeTestEditor(lineCount: 3)
        w.buffer?.insert("xx", at: 0)
        #expect(w.hasInteractiveSession == false)
        #expect(w.executeCommand("s/x/y/c"))
        #expect(w.hasInteractiveSession)

        press("q", on: w)
        #expect(w.hasInteractiveSession == false)
    }

    /// The changed-on-disk write confirm is the other modal session — and
    /// the reason the sweep skips the ACTIVE tab while it is armed: the
    /// prompt's w/r/q/a semantics belong to the EXACT buffer the user was
    /// looking at. A portable recipe for a no-stamp tab over a
    /// stat-able disk: a dangling link reads as nothing; once its target
    /// appears, `:w` asks.
    @Test func theWriteConfirmOwnsTheBufferAndTheSweepSkipsIt() throws {
        try withTempDirectory("session") { dir in
            let target = dir + "/late.txt"
            let link = dir + "/late-link"
            try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)

            let w = makeTestEditor(lineCount: 0)
            _ = try w.tabs.open(path: link)
            #expect(w.hasInteractiveSession == false)
            try "arrived".write(toFile: target, atomically: true, encoding: .utf8)
            w.write()                    // the write `:w` asks the application for
            #expect(w.hasInteractiveSession)

            // The skip is what protects the session: with it nothing moves…
            #expect(w.tabs.reloadChangedOnDisk(skipping: w.tabs.active).isEmpty)
            #expect(w.buffer?.getAllText().isEmpty == true, "the buffer under the prompt is untouched")
            // …and without it the very same sweep would swap that buffer.
            #expect(w.tabs.reloadChangedOnDisk().count == 1)
            #expect(w.buffer?.getAllText() == "arrived")

            // Escape aborts the prompt and releases the editor.
            _ = w.handleKey(.escape)
            #expect(w.hasInteractiveSession == false)
            #expect(w.lastError == "Write aborted")
        }
    }
}

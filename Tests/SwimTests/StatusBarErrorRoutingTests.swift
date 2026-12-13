import Testing
import Foundation
import SwimCore
@testable import Swim

/// Which transient error the status bar shows — the routing rule,
/// pinned without an Application. The regression that motivated the
/// pin: surfacing the commit editor's OWN errors once hid every
/// app-level one while it had focus ("Commit message is empty" set on
/// the app-wide slot and never shown).
@MainActor
struct StatusBarErrorRoutingTests {

    @Test func commitEditorsOwnErrorWinsWhileItHasFocus() {
        #expect(StatusBarWindow.routedError(
            commitFocused: true, commitError: "\"~/d\" is a directory", appError: nil)
            == "\"~/d\" is a directory")
    }

    @Test func appErrorShowsWhileTheCommitEditorHasFocusAndNoErrorOfItsOwn() {
        // THE regression pin: `:w` on an empty commit message reports
        // through the app-wide slot — with the commit editor focused.
        #expect(StatusBarWindow.routedError(
            commitFocused: true, commitError: nil, appError: "Commit message is empty")
            == "Commit message is empty")
    }

    @Test func theCommitEditorsOwnErrorOutranksAnAppError() {
        // Both set (one key can reach both): the window the user
        // is typing into explains itself first.
        #expect(StatusBarWindow.routedError(
            commitFocused: true, commitError: "own", appError: "app") == "own")
    }

    @Test func outsideTheCommitEditorOnlyTheAppSlotShows() {
        // A commit error cannot linger here — Application clears both
        // slots on every key — and must never leak into another focus.
        #expect(StatusBarWindow.routedError(
            commitFocused: false, commitError: "stale?", appError: "app") == "app")
        #expect(StatusBarWindow.routedError(
            commitFocused: false, commitError: "stale?", appError: nil) == nil)
    }
}

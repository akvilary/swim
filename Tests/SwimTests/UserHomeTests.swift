import Testing
import Foundation
@testable import Swim

/// UserHome's tilde policy — the home authority's own expansion rule,
/// pure (the home is a parameter; the process binding is set once in
/// main.swift and tests never touch it). The subtle case is `~user`:
/// it names a specific ACCOUNT, so it must NOT resolve against the
/// session's home — Foundation's passwd-based expansion is exactly
/// right there (and exactly wrong for the bare `~`, which is why the
/// policy lives here at all).
struct UserHomeTests {

    @Test func bareTildeIsTheGivenHome() {
        #expect(UserHome.expandTilde("~", home: "/custom") == "/custom")
    }

    @Test func tildeSlashJoinsTheGivenHome() {
        #expect(UserHome.expandTilde("~/src", home: "/custom") == "/custom/src")
        #expect(UserHome.expandTilde("~/", home: "/custom") == "/custom/")
    }

    @Test func plainPathIsUnchanged() {
        #expect(UserHome.expandTilde("plain/dir", home: "/custom") == "plain/dir")
        #expect(UserHome.expandTilde("a~b", home: "/custom") == "a~b")
    }

    @Test func tildeUserNamesAnAccountNotTheSessionHome() {
        // ~root is an ACCOUNT reference — passwd, not the given home.
        // The load-bearing property: it never resolves against the
        // session home (on a system without the root passwd entry the
        // expansion returns unchanged — still not the session home).
        let expanded = UserHome.expandTilde("~root", home: "/custom")
        #expect(!expanded.hasPrefix("/custom"))
    }
}

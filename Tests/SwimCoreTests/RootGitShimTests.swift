import Testing
import Foundation
import SwimCore

/// RootGitShim — the shim's composed content and its include
/// selection: the include order (precedence — XDG before ~/.gitconfig
/// within a home, root's home before the invoking user's, the user's
/// ~/.gitconfig LAST, so its single-valued keys, the identity, win).
/// GIT_CONFIG_GLOBAL replaces BOTH of git's global locations
/// (~/.gitconfig AND ~/.config/git/config) — includePaths re-includes
/// the existing ones in git's own order. Pure tests: the filesystem is
/// a set of paths, nothing here touches a disk.
struct RootGitShimTests {

    private let root = "/root"
    private let user = "/home/alice"

    /// The lookup over a fixed set of "existing" files.
    private func existing(_ paths: String...) -> (String) -> Bool {
        let set = Set(paths)
        return { set.contains($0) }
    }

    // MARK: - Content

    @Test func shimIsOnlyTheIncludes() {
        #expect(RootGitShim.compose(includes: []) == "")
        let text = RootGitShim.compose(includes: [root + "/.gitconfig", user + "/.gitconfig"])
        #expect(text == "[include]\n"
            + "\tpath = \(root)/.gitconfig\n"
            + "\tpath = \(user)/.gitconfig\n")
    }

    /// The ownership guard is git's to keep: a `safe.directory` of any
    /// kind — `*` above all — in this file would let any local user run
    /// code as root through a planted repository (ADR 0005).
    @Test func shimCarriesNoSafeDirectory() {
        let text = RootGitShim.compose(includes: [root + "/.gitconfig"])
        #expect(!text.contains("safe"), "\(text)")
        #expect(!text.contains("*"), "\(text)")
    }

    // MARK: - Include selection

    @Test func includePathsMirrorGitsPrecedence() {
        // Root carries only the classic file; the user is an XDG
        // layout — every EXISTING location, in git's own order, the
        // user's classic file LAST (identity wins).
        let exists = existing(root + "/.gitconfig", user + "/.config/git/config", user + "/.gitconfig")
        #expect(RootGitShim.includePaths(rootHome: root, userHome: user, exists: exists) == [
            root + "/.gitconfig",
            user + "/.config/git/config",
            user + "/.gitconfig",
        ])
    }

    @Test func includePathsSkipMissingAndHandleNoUser() {
        // Nothing exists — nothing to include; a missing location never
        // appears in the list, with or without an invoking user, and a
        // user's file is not included when there is no user.
        #expect(RootGitShim.includePaths(rootHome: root, userHome: user, exists: existing()) == [])
        #expect(RootGitShim.includePaths(rootHome: root, userHome: nil, exists: existing()) == [])
        #expect(RootGitShim.includePaths(rootHome: root, userHome: nil,
                                         exists: existing(user + "/.gitconfig")) == [])
    }

    @Test func includePathsDedupeWhenTheInvokingUserIsRoot() {
        // `sudo` from a root shell resolves the invoking user to
        // root: the same home twice must not double every
        // multi-valued key. Both of the home's locations, XDG first.
        let exists = existing(root + "/.gitconfig", root + "/.config/git/config")
        #expect(RootGitShim.includePaths(rootHome: root, userHome: root, exists: exists)
                == [root + "/.config/git/config", root + "/.gitconfig"])
    }

    // MARK: - The degraded bridge (RootContext)

    @Test func degradedBridgeProducesTheOneShotNotice() {
        let ctx = RootContext(isRoot: true, userHome: "/home/alice", isGitBridgeDegraded: true)
        #expect(ctx.gitBridgeNotice == "root session: git bridge failed — repositories may be refused")
    }

    @Test func healthyBridgeAndNonRootStaySilent() {
        #expect(RootContext(isRoot: true, userHome: "/home/alice").gitBridgeNotice == nil)
        #expect(RootContext(isRoot: false).gitBridgeNotice == nil)
    }
}

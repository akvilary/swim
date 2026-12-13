import Foundation

/// The home directory this process resolves user-scoped paths against
/// — set once in main.swift's bootstrap (the AppLocale doctrine: a
/// value, immutable for the process lifetime), the same seam as
/// `Color.outputSupport` and `IconSet.tier`.
///
/// `NSHomeDirectory()` alone is WRONG under elevation: corelibs
/// resolves it through the REAL uid's passwd entry (probed: it
/// ignores $HOME entirely, before and after setenv), so a root run
/// sees /root. The bootstrap points a `sudo` run at the INVOKING
/// user's home — LSP discovery (`LSPServers.Spec.paths(home:)`) and
/// the terminal's `cd`/`~` follow it; child processes get the same
/// home through the `HOME` env var set in the same bootstrap
/// (`RootSession`).
enum UserHome {
    nonisolated(unsafe) static var path: String = NSHomeDirectory()

    /// Tilde expansion for a GIVEN home — `~` and `~/x` resolve
    /// against it; `~user` names a specific ACCOUNT, so it falls
    /// through to Foundation's passwd-based expansion (the correct
    /// source for another account's home — and the reason NSString's
    /// own expansion could not serve the bare `~`: it too is
    /// passwd-based, probed, deaf to the session's home under
    /// elevation); anything else is unchanged. The `home` default is
    /// the session binding — callers pass an explicit home only to
    /// inject one in tests (the process binding is set once in
    /// main.swift and tests never touch it).
    static func expandTilde(_ arg: String, home: String = UserHome.path) -> String {
        if arg == "~" { return home }
        if arg.hasPrefix("~/") { return home + arg.dropFirst() }
        return (arg as NSString).expandingTildeInPath
    }
}

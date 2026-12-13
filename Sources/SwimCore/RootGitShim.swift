import Foundation

/// The session-scoped git configuration a root run needs — composed
/// here (pure), installed by `RootSession` at the App boundary.
///
/// WHY a file at all: under `sudo` the editor points HOME at the
/// invoking user's, so git would read that user's global config and
/// never root's own. `GIT_CONFIG_GLOBAL` points git at this file
/// instead — and it REPLACES both of git's global locations
/// (`~/.gitconfig` AND `~/.config/git/config`, probed), so the shim
/// re-includes the existing ones (`includePaths`); the user's real
/// files stay the source of truth — included by path, never copied,
/// never written, the invoking user's `~/.gitconfig` LAST (its
/// single-valued keys, the identity, win). The env channel also
/// reaches git invocations swim does not own — hooks, and any LSP
/// server that shells out to git (gopls does).
///
/// What it deliberately does NOT carry: any `safe.directory` entry.
/// git's ownership guard stays exactly as git keeps it — a root-run
/// git trusts a repository owned by root or by the `SUDO_UID` user
/// (git's own rule since 2.36.2; Ubuntu 22.04's 2.34 carries it as a
/// backport) and refuses every other. Widening it to `*`, as an
/// earlier version of this file did, would hand root to any local
/// user: a `.git` planted above a directory somebody opens with
/// `sudo swim` (`/tmp/.git` covers everything under `/tmp`) makes the
/// `git status` the editor runs there execute that repository's own
/// configuration — `core.fsmonitor`, hooks — as root (ADR 0005).
public enum RootGitShim {

    /// The EXISTING global-config files to include, in git's own
    /// precedence: XDG before `~/.gitconfig` within a home, root's
    /// home before the invoking user's, the user's `~/.gitconfig`
    /// LAST — its single-valued keys (the identity) win. Missing
    /// files are filtered (git silently ignores a missing include;
    /// the filter is politeness, not load-bearing). `exists` is the
    /// caller's view of the filesystem — the production default, or
    /// a test's.
    public static func includePaths(rootHome: String, userHome: String?,
                                    exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> [String] {
        var paths: [String] = []
        var seen = Set<String>()
        for home: String? in [rootHome, userHome] {
            guard let home else { continue }
            for candidate in [home + "/.config/git/config", home + "/.gitconfig"] {
                // Order-preserving dedupe: `sudo` from a root shell
                // resolves the invoking user to root — userHome ==
                // rootHome — and a doubled include doubles every
                // multi-valued key (single-valued ones are idempotent,
                // multi-valued — insteadOf, safe.directory — are not).
                if exists(candidate), seen.insert(candidate).inserted {
                    paths.append(candidate)
                }
            }
        }
        return paths
    }

    /// The shim's text: the include paths and nothing else — empty
    /// when there is nothing to include.
    public static func compose(includes: [String]) -> String {
        var text = ""
        if !includes.isEmpty {
            text += "[include]\n"
            for path in includes {
                text += "\tpath = \(path)\n"
            }
        }
        return text
    }
}

import Foundation
import SwimCore
#if canImport(Glibc)
@preconcurrency import Glibc
#else
@preconcurrency import Darwin
#endif

/// Root-session bootstrap — the ONE place elevation is detected and
/// the process is pointed at the invoking user's context. Called from
/// main.swift after the --version/--help early exits and BEFORE the
/// first environment read (ColorSupport.detect) and Application
/// construction, so every later consumer — UserHome, every child
/// spawn — sees the adjusted process.
///
/// The model (ADR 0005): `sudo` elevates FILE ACCESS only; home, git
/// configuration/identity, LSP discovery and the terminal's `cd` stay
/// the invoking user's. Two channels, one detection, because the
/// platform reads "home" two incompatible ways (probed): in-process
/// Foundation (`NSHomeDirectory`, `expandingTildeInPath`) resolves
/// the REAL uid's passwd entry and is deaf to $HOME — hence the
/// `UserHome` binding; child processes (git, /bin/sh, LSP servers)
/// read the environment — hence setenv, which the live
/// `ProcessInfo.environment` propagates to every spawn
/// (AppLocale.childEnvironment is the single env policy all spawns
/// go through).
enum RootSession {

    /// The installed git shim's path — removed by `teardown()`.
    /// Set-once from the bootstrap, read-once at exit, both on the
    /// main thread; nonisolated(unsafe) like the rest of the seam
    /// family.
    nonisolated(unsafe) private static var shimPath: String?

    /// Detects elevation and applies the session adjustments.
    /// Returns the detection result for the UI (isRoot — the badge;
    /// a failed git bridge — the one-shot error report). A
    /// non-root run changes NOTHING — the root branch is the only
    /// code path with side effects.
    static func bootstrap() -> RootContext {
        let root = detect()
        guard root.isRoot else { return root }

        if let home = root.userHome {
            UserHome.path = home
            setenv("HOME", home, 1)
        }
        // Caches follow the FILE OWNER, not the config: the children
        // now see the invoking user's home (the point of the HOME
        // channel — gitconfig, shells), and XDG-defaulting children
        // (clangd's index, gopls's build cache) would otherwise
        // deposit root-owned files in the user's ~/.cache. The
        // redirect is the XDG-spec-sanctioned knob for exactly this;
        // root's own home is resolved (getpwuid(0)) like every other
        // home in this file, not hardcoded.
        setenv("XDG_CACHE_HOME", rootHome + "/.cache", 1)

        var degraded = false
        if let shim = installGitShim(for: root) {
            setenv("GIT_CONFIG_GLOBAL", shim, 1)
        } else {
            // Degradation must be visible, not silent — the README
            // promises git works; RootContext carries the failure to
            // the one-shot startup message.
            degraded = true
        }
        return RootContext(isRoot: root.isRoot, userHome: root.userHome,
                           isGitBridgeDegraded: degraded)
    }

    /// Removes the session-scoped git shim — the normal exit path
    /// only (main.swift's defer). A crash orphans the file in /tmp:
    /// 0600, root-owned, non-secret content — litter, the same class
    /// as the never-unlinked askpass helper.
    static func teardown() {
        if let shim = shimPath {
            try? FileManager.default.removeItem(atPath: shim)
            shimPath = nil
        }
    }

    /// Elevation detection: euid 0 plus the user sudo recorded.
    /// SUDO_UID is sudo's numeric stamp (authoritative); SUDO_USER
    /// resolves through passwd as the fallback — either way only the
    /// home matters. A root run WITHOUT a resolvable sudo record —
    /// `su -`, a login shell, a container exec, a deleted account —
    /// keeps root's own context: userHome nil, no HOME rewrite, no
    /// user-gitconfig include; the git ownership bypass and the badge
    /// still apply.
    private static func detect() -> RootContext {
        guard geteuid() == 0 else { return RootContext(isRoot: false) }
        let env = ProcessInfo.processInfo.environment
        if let uidString = env["SUDO_UID"], let uid = Int32(uidString),
           let pw = getpwuid(uid_t(uid)) {
            return RootContext(isRoot: true, userHome: home(of: pw))
        }
        if let user = env["SUDO_USER"],
           let pw = user.withCString({ getpwnam($0) }) {
            return RootContext(isRoot: true, userHome: home(of: pw))
        }
        return RootContext(isRoot: true, userHome: nil)
    }

    /// The entry's home, or nil for a broken record — a passwd entry
    /// with an empty pw_dir is "no home", not a home: an empty
    /// UserHome would silently degrade every user-scoped path (LSP
    /// candidates like "/.cargo/bin/…", an empty HOME for children).
    private static func home(of pw: UnsafeMutablePointer<passwd>) -> String? {
        guard let dir = pw.pointee.pw_dir else { return nil }
        let home = String(cString: dir)
        return home.isEmpty ? nil : home
    }

    /// Root's own home — getpwuid(0), the honest source (containers
    /// and special setups can move it); "/root" only as the
    /// unreachable fallback.
    private static var rootHome: String {
        if let pw = getpwuid(0), let home = home(of: pw) { return home }
        return "/root"
    }

    /// Writes the session git shim and returns its path (nil —
    /// degraded: git's ownership guard stays strict and the panel
    /// simply won't resolve; nothing else changes). Include order is
    /// precedence (RootGitShim.includePaths — root's config first,
    /// the invoking user's LAST, its identity wins).
    private static func installGitShim(for root: RootContext) -> String? {
        let includes = RootGitShim.includePaths(rootHome: rootHome, userHome: root.userHome)
        // pid+uuid: unguessable in world-writable /tmp (no
        // pre-planting), 0600 root-owned (no tampering).
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("swim-root-gitconfig-\(getpid())-\(UUID().uuidString)")
            .path
        do {
            try FileWriter.write(RootGitShim.compose(includes: includes),
                                 to: path, owner: .current(mode: 0o600))
            shimPath = path
            return path
        } catch {
            return nil
        }
    }
}

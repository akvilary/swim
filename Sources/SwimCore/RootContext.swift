/// The root-session detection value — what elevation produced: the
/// flag the UI consumes, the invoking user's home the session
/// adjustments consume, and the git bridge's health (a failed shim
/// install degrades the README's "git works in your repositories"
/// promise and must be visible, not silent). Pure data: the
/// effectful detection (geteuid, passwd lookups) lives at the App
/// boundary (`RootSession.detect`, Sources/Swim/Core/RootSession.swift).
///
/// The model (ADR 0005): `sudo swim` elevates FILE ACCESS only —
/// home, git configuration/identity, LSP discovery and the terminal's
/// `cd` stay the invoking user's. A root run WITHOUT a sudo record
/// (su -, a login shell, a container exec) or with an unresolvable
/// one keeps root's own context: userHome stays nil — only the git
/// ownership bypass and the badge still apply.
public struct RootContext: Sendable {
    /// The process runs with euid 0.
    public let isRoot: Bool
    /// The invoking user's home directory, when resolved through
    /// passwd — nil when there is no sudo record to resolve (the
    /// session then keeps root's own home).
    public let userHome: String?
    /// The session git shim could not be installed (read-only or
    /// full /tmp, a planted directory at the unguessable name): the
    /// ownership bypass is off — root git will refuse user-owned
    /// repositories. Degradation, surfaced once; the badge keeps
    /// marking the session either way.
    public let isGitBridgeDegraded: Bool

    public init(isRoot: Bool, userHome: String? = nil, isGitBridgeDegraded: Bool = false) {
        self.isRoot = isRoot
        self.userHome = userHome
        self.isGitBridgeDegraded = isGitBridgeDegraded
    }

    /// The one-shot startup message for the degraded bridge — an
    /// ERROR report (a function failed), not the rejected identity
    /// notice (ADR 0005: explaining the user's own sudo back to
    /// them); it rides the transient status-bar line any startup
    /// error would take.
    public var gitBridgeNotice: String? {
        guard isGitBridgeDegraded else { return nil }
        return "root session: git bridge failed — repositories may be refused"
    }
}

#if canImport(System)
import System
#else
import SystemPackage
#endif
import Subprocess
import SwimCore

/// How every child of the editor starts — the one-shot git commands
/// (`Shell`), the interactive git session (`InteractiveShell`), the
/// language servers (`LSPClient`). They all go through `swift-subprocess`,
/// the Swift project's own process library: it owns the platform code
/// (Linux and macOS), so this file holds only the editor's policy.
enum ChildProcess {

    /// The exit code swim works with, whatever ended the child: Foundation's
    /// `Process` encoding the callers already read — the status it exited
    /// with, or the number of the signal that killed it (git dying of
    /// SIGTERM reads 15). A launch failure reads -1; `Shell` reports it.
    static func exitCode(of status: TerminationStatus) -> Int32 {
        switch status {
        case .exited(let code): return Int32(code)
        case .signaled(let signal): return Int32(signal)
        }
    }
}

extension Executable {

    /// An executable at an absolute path — how swim names every program it
    /// runs (git, sh, a server): no PATH search.
    static func at(_ path: String) -> Executable { .path(FilePath(path)) }
}

extension String {

    /// This path as the working directory the library takes.
    var asFilePath: FilePath { FilePath(self) }
}

extension Subprocess.Environment {

    /// The environment every child of the editor gets: the user's own,
    /// with the app's locale on top (AppLocale — a French desktop must not
    /// leak into git's messages), and whatever a session adds on top of
    /// both (the askpass routing of an interactive git command).
    static func swim(adding extra: [String: String] = [:]) -> Self {
        var values = AppLocale.current.childEnvironment()
        values.merge(extra) { _, added in added }
        var environment: [Key: String] = [:]
        for (name, value) in values {
            // Failable in form only: any string is a name.
            if let key = Key(rawValue: name) { environment[key] = value }
        }
        return .custom(environment)
    }
}

extension PlatformOptions {

    /// A child of the editor runs in a process group of its own, never in
    /// the editor's: the terminal's signals (a hangup's SIGHUP, a stop) and
    /// its input belong to swim, and a tool that grabs the terminal must not
    /// take the editor's keys with them.
    static var swim: PlatformOptions {
        var options = PlatformOptions()
        options.processGroupID = 0
        return options
    }

    /// A session the editor ends by stopping it — git waiting for a
    /// credential, a language server. Cancelling its run ends it the
    /// polite way: SIGTERM, a second's grace, then SIGKILL. A process
    /// that ignores the term still dies; one that honours it leaves
    /// cleanly. The signals go to the child's whole process group — safe,
    /// and only safe, because `swim` gave the child a group of its own:
    /// what the child spawned (ssh, an askpass helper, a server's worker)
    /// is stopped with it instead of outliving the editor.
    static var swimSession: PlatformOptions {
        var options = swim
        options.teardownSequence = [.gracefulShutDown(toProcessGroup: true,
                                                       allowedDurationToNextStep: .seconds(1))]
        return options
    }
}

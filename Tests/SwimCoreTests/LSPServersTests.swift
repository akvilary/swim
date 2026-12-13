import Testing
import SwimCore

/// LSPServers — THE single wiring table (routing + launch data + behavior
/// in one row per server). The fixtures pin the whole table: the
/// ext → (server, languageId) map, the unrouted boundary, extension
/// uniqueness across rows, the C-family sync with the tokenizer's
/// vocabulary, launch-data sanity, keyed access, the product
/// decisions (clangd's -std=c++20 fallback, python's behavior row),
/// and the home parameterization (the table carries NO home of its
/// own — the App seam supplies it through paths(home:)).
@Suite struct LSPServersTests {

    /// The complete routing expectation table: (ext, serverKey, languageId).
    private static let routing: [(ext: String, key: String, id: String)] = [
        ("swift", "swift", "swift"),
        ("cs", "csharp", "csharp"),
        ("csx", "csharp", "csharp"),
        ("go", "go", "go"),
        ("rs", "rust", "rust"),
        ("sh", "bash", "shellscript"),
        ("bash", "bash", "shellscript"),
        ("py", "python", "python"),
        ("pyw", "python", "python"),
        ("pyi", "python", "python"),
        ("c", "c", "c"),
        // Headers parse as C++ in the flagless fallback — the superset-
        // safe choice (a .h with classes/templates must not parse as
        // C/ObjC; plain C headers survive C++ mode). See LSPServers.
        ("h", "cpp", "cpp"),
        ("cpp", "cpp", "cpp"),
        ("cc", "cpp", "cpp"),
        ("cxx", "cpp", "cpp"),
        ("hpp", "cpp", "cpp"),
        ("hxx", "cpp", "cpp"),
    ]

    @Test func wholeRoutingTable() {
        for (ext, key, id) in Self.routing {
            #expect(LSPServers.serverKey(forExt: ext) == key, "serverKey(\(ext))")
            #expect(LSPServers.languageId(forExt: ext) == id, "languageId(\(ext))")
        }
    }

    /// The table's extension set is exactly the fixture's — nothing
    /// routed beyond what is pinned, nothing pinned beyond what routes.
    @Test func tableExtensionsAreExactlyTheFixture() {
        let tableExts = LSPServers.all.flatMap { $0.languages.flatMap(\.extensions) }
        #expect(Set(tableExts) == Set(Self.routing.map(\.ext)))
    }

    /// An extension in two rows would make routing order-dependent —
    /// nondeterministic. Pinned: every extension belongs to exactly one
    /// server (and one language of it).
    @Test func everyExtensionBelongsToExactlyOneServer() {
        let all = LSPServers.all.flatMap { $0.languages.flatMap(\.extensions) }
        #expect(Set(all).count == all.count)
    }

    /// Everything unrouted — near-family spellings the table
    /// deliberately does not claim (hh, ObjC .m/.mm, upper-case .C/.H —
    /// every extension table in the project is case-sensitive) — has no
    /// server and falls to the historical "plaintext" languageId.
    @Test func unroutedExtensionsHaveNoServer() {
        for ext in ["", "txt", "md", "json", "hh", "m", "mm", "C", "H", "ts", "js", "dart"] {
            #expect(LSPServers.serverKey(forExt: ext) == nil, "serverKey(\(ext))")
            #expect(LSPServers.languageId(forExt: ext) == "plaintext", "languageId(\(ext))")
        }
    }

    /// Path-addressed lookups share the extraction policy with the
    /// table (the seam Application uses): a path routes, a dotless or
    /// extension-less path does not.
    @Test func pathAddressedLookups() {
        #expect(LSPServers.serverKey(forPath: "/any/dir/main.cpp") == "cpp")
        #expect(LSPServers.serverKey(forPath: "/any/dir/main.c") == "c")
        #expect(LSPServers.languageId(forPath: "/any/dir/util.h") == "cpp")
        #expect(LSPServers.serverKey(forPath: "/any/dir/README") == nil)
        #expect(LSPServers.languageId(forPath: "/any/dir/README") == "plaintext")
    }

    /// The invariant that would have caught the historical gaps: a file
    /// that reaches a server must never be didOpened as "plaintext".
    @Test func routedExtensionsNeverPlaintext() {
        for (ext, _, _) in Self.routing {
            #expect(LSPServers.languageId(forExt: ext) != "plaintext")
        }
    }

    /// Sync with the syntax layer: every extension served by a clangd
    /// row is a C-family vocabulary word of the tokenizer — a new
    /// extension joins both tables or neither.
    @Test func cFamilySyncedWithSyntaxVocabulary() {
        let clangdExts = LSPServers.all
            .filter { $0.command == "clangd" }
            .flatMap { $0.languages.flatMap(\.extensions) }
        #expect(!clangdExts.isEmpty)
        for ext in clangdExts {
            #expect(!SyntaxTokenizer.keywords(for: ext).isEmpty,
                    "keywords(for: \(ext)) is empty — wiring and syntax tables drifted")
        }
    }

    /// Launch-data sanity: every row is discoverable (a command name and
    /// candidate paths) and keyed uniquely.
    @Test func serversAreLaunchable() {
        for spec in LSPServers.all {
            #expect(!spec.command.isEmpty)
            #expect(!spec.paths(home: "/home/user").isEmpty, "\(spec.key): no candidate paths")
            #expect(!spec.languages.isEmpty, "\(spec.key): no languages")
        }
        #expect(Set(LSPServers.all.map(\.key)).count == LSPServers.all.count)
    }

    /// Keyed access — details resolve BY KEY (the join token of the
    /// wiring): every row from its own key, a foreign key to nothing.
    @Test func detailsResolveByKey() {
        for spec in LSPServers.all {
            #expect(LSPServers.spec(forKey: spec.key) == spec, "spec(forKey: \(spec.key))")
        }
        #expect(LSPServers.spec(forKey: "nosuchserver") == nil)
    }

    /// The C-family fallback standards are product decisions pinned
    /// per row — the whole point of the family split: C++ without a
    /// database parses as c++20 (clangd's own gnu++17 default leaves
    /// std::ranges unresolvable), C carries NO fallback std (a C++ std
    /// on a .c is a driver error and parses the file as C++ — false
    /// diagnostics on valid C, probed). Changing either must be
    /// conscious.
    @Test func cFamilyFallbackStandardsPinnedPerRow() {
        #expect(LSPServers.spec(forKey: "cpp")?.fallbackFlags == ["-std=c++20"])
        #expect(LSPServers.spec(forKey: "c")?.fallbackFlags == [])
    }

    /// The typed behavior-to-row correspondence: the settings behavior
    /// belongs to the python row and to nothing else (the executable
    /// switch is exhaustive; this pins the table's side of the link).
    @Test func pythonBehaviorBelongsToThePythonRow() {
        let withBehavior = LSPServers.all.filter { $0.behavior != .none }
        #expect(withBehavior.map(\.key) == ["python"])
        #expect(withBehavior.allSatisfy { $0.behavior == .pythonWorkspaceSettings })
    }

    // MARK: - Home parameterization

    /// The home-scoped candidates join the GIVEN home — the App seam
    /// supplies it (UserHome; an elevated run resolves the INVOKING
    /// user's binaries instead of freezing /root into the static,
    /// which the old NSHomeDirectory() spelling would have done).
    @Test func homeSuffixedPathsJoinTheGivenHome() {
        guard let rust = LSPServers.spec(forKey: "rust") else {
            Issue.record("rust row missing")
            return
        }
        #expect(rust.paths(home: "/home/bob")
                == rust.systemPaths + ["/home/bob/.cargo/bin/rust-analyzer"])
    }

    @Test func everyRowsHomeScopedEntriesCarryTheHome() {
        for spec in LSPServers.all {
            let paths = spec.paths(home: "/home/alice")
            #expect(paths.count == spec.systemPaths.count + spec.homeSuffixes.count,
                    "\(spec.key): paths(home:) must be the exact concatenation")
            #expect(paths.prefix(spec.systemPaths.count) == spec.systemPaths[...],
                    "\(spec.key): system paths lead, unchanged")
            for suffix in spec.homeSuffixes {
                #expect(paths.contains("/home/alice" + suffix),
                        "\(spec.key): home suffix \(suffix) missing")
            }
        }
    }

    /// The freeze-hazard pin, discriminated by TWO homes: a home
    /// leaked into a suffix would pass any single-home contains-check
    /// (a frozen `/root/...` or `/Users/...` path) but cannot match
    /// BOTH — every position is either exactly a system path or
    /// exactly home+suffix for the home it was called with.
    @Test func theTableCarriesNoHomeOfItsOwn() {
        for spec in LSPServers.all {
            let a = spec.paths(home: "/home/alice")
            let b = spec.paths(home: "/home/bob")
            #expect(a.count == b.count, "\(spec.key): the shape must not depend on the home")
            #expect(a.prefix(spec.systemPaths.count) == b.prefix(spec.systemPaths.count),
                    "\(spec.key): the system portion must not depend on the home")
            for (i, pair) in zip(a, b).enumerated() {
                if pair.0 == pair.1 {
                    #expect(i < spec.systemPaths.count,
                            "\(spec.key): \(pair.0) is home-INDEPENDENT but sits in the suffix region — a frozen home")
                } else {
                    let suffix = spec.homeSuffixes[i - spec.systemPaths.count]
                    #expect(pair.0 == "/home/alice" + suffix, "\(spec.key): position \(i) for alice")
                    #expect(pair.1 == "/home/bob" + suffix, "\(spec.key): position \(i) for bob")
                }
            }
        }
    }

    // MARK: - The executable lookup

    /// The lookup is the shell's: the row's own candidates first, in the
    /// table's order; then the first executable of that name along the
    /// path. Done in the process and pure — a closure stands in for the
    /// filesystem.
    @Test func executableTakesTheRowsCandidatesThenThePath() throws {
        let spec = try #require(LSPServers.spec(forKey: "swift"))
        let path = "/usr/local/bin:/opt/tools/bin"
        let installed = ["/usr/local/bin/sourcekit-lsp", "/opt/tools/bin/sourcekit-lsp"]
        #expect(LSPServers.executable(for: spec, home: "/home/alice", searchPath: path,
                                      isExecutable: { _ in false }) == nil)
        // The row's own `/usr/local/bin` candidate precedes its PATH lookup.
        #expect(LSPServers.executable(for: spec, home: "/home/alice", searchPath: path,
                                      isExecutable: installed.contains) == "/usr/local/bin/sourcekit-lsp")
        // Without that candidate, the path answers — its first entry wins.
        #expect(LSPServers.executable(for: spec, home: "/home/alice", searchPath: path,
                                      isExecutable: { $0 == "/opt/tools/bin/sourcekit-lsp" })
                == "/opt/tools/bin/sourcekit-lsp")
        // A home-scoped candidate of the row's own comes before the path, whichever answers.
        let own = spec.paths(home: "/home/alice").last!
        #expect(LSPServers.executable(for: spec, home: "/home/alice", searchPath: path,
                                      isExecutable: { $0 == own || $0 == "/opt/tools/bin/sourcekit-lsp" }) == own)
    }

    /// Only an executable counts: a file that merely sits at a fixed path
    /// (a broken install) is not a server, and the lookup goes on.
    @Test func executableIsNotAMereFile() throws {
        let spec = try #require(LSPServers.spec(forKey: "swift"))
        let candidates = spec.paths(home: "/home/alice")
        let second = candidates[1]
        #expect(LSPServers.executable(for: spec, home: "/home/alice", searchPath: "",
                                      isExecutable: { $0 == second }) == second)
    }

    /// The path search: the first executable in order; empty entries are
    /// skipped; a RELATIVE entry is never searched — it names a directory
    /// only the caller's working directory could resolve.
    @Test func pathLookupSkipsEmptyAndRelativeEntries() {
        let everywhere = LSPServers.onPath("tool", searchPath: "/usr/bin::/opt/tools/bin/:bin", isExecutable: { _ in true })
        #expect(everywhere == "/usr/bin/tool", "empty entries are skipped, the first absolute entry answers")
        let inOpt = LSPServers.onPath("tool", searchPath: "/usr/bin::/opt/tools/bin/:bin", isExecutable: { $0.hasPrefix("/opt/") })
        #expect(inOpt == "/opt/tools/bin/tool", "a trailing slash is not doubled")
        #expect(LSPServers.onPath("tool", searchPath: "bin", isExecutable: { _ in true }) == nil,
                "a relative entry names a directory only the caller's working directory could resolve")
        #expect(LSPServers.onPath("tool", searchPath: "", isExecutable: { _ in true }) == nil)
    }

    /// macOS carries Swift's server inside the Command Line Tools, not on
    /// PATH: the row names where Xcode puts it, beside Homebrew's.
    @Test func swiftRowCarriesXcodesOwnLocation() throws {
        let spec = try #require(LSPServers.spec(forKey: "swift"))
        #expect(spec.systemPaths.contains("/Library/Developer/CommandLineTools/usr/bin/sourcekit-lsp"))
        #expect(spec.systemPaths.contains("/opt/homebrew/bin/sourcekit-lsp"))
    }
}

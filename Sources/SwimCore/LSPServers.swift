import Foundation

/// LSP servers — THE single table of language-server wiring. One row
/// per server: the languages it serves (file extensions + didOpen
/// languageId) and its launch data (command, candidate paths, argv,
/// clangd-style fallback flags) and the typed post-start Behavior.
/// Routing and launch data cannot drift apart — they are the same row.
///
/// Projections cover both consumption directions: BY EXTENSION
/// (`serverKey`/`languageId`, the per-keystroke routing of every LSP
/// touchpoint) and BY KEY (`spec(forKey:)` — the key is the join token
/// of the wiring: this table emits it, `lspClients` is keyed by it,
/// behavior resolves from it). The pure half of server wiring; the
/// effectful half: discovery and the start loop live in
/// `Application.setupLSP` (the procedure, not the languages), behavior
/// in `LSPServerSetup` (an exhaustive switch over `Behavior`).
///
/// C family — TWO rows of one clangd binary, because the flagless
/// fallback standard is per language FAMILY: a `-std` flag carries the
/// family, so a single flat fallbackFlags list cannot serve both (a
/// probed .c under [-std=c++20] got the driver error "not allowed with
/// 'C'" AND parsed as C++ — false diagnostics on valid C). The C row
/// carries no fallback flags (clangd's own .c default, gnu17, is
/// already correct); the C++ row bumps the flagless default from
/// clangd's gnu++17 to c++20 (std::ranges unresolvable otherwise). A
/// compile database entry (cmake's CMAKE_CXX_STANDARD via
/// CMAKE_EXPORT_COMPILE_COMMANDS) always wins over any fallback. In the
/// C++ row `.h` opens as "cpp" — the hint matters only in the flagless
/// fallback, and C++ is the superset-safe choice for headers (a `.h`
/// with classes/templates must not parse as C or ObjC; plain C headers
/// survive C++ mode — the old "objective-c" mapping was dead code, `.h`
/// never reached a server). The extension set mirrors
/// `SyntaxTokenizer.keywords(for:)`'s C family — pinned by tests.
/// Upper-case `.C`/`.H` are deliberately unrouted: every extension
/// table in the project is case-sensitive.
///
/// The historical gaps this table closed (it replaced three drifting
/// vocabularies — Application's switch, SyntaxTokenizer.languageId and
/// the keyword table): `csx` → "csharp", `pyw`/`pyi` → "python" (they
/// fell to "plaintext" although their files reached a server), `hpp`/
/// `hxx` unlisted, `.h` mapped to a dead "objective-c".
public enum LSPServers {

    /// Post-start behavior beyond launch data — the executable
    /// (LSPServerSetup) switches on this exhaustively; a new case fails
    /// compilation there until handled.
    public enum Behavior: Sendable, Equatable {
        case none
        /// Push workspace settings via workspace/didChangeConfiguration
        /// unless the project carries its own server config.
        case pythonWorkspaceSettings
    }

    /// One language a server serves: the file extensions it covers (no
    /// dot, case-sensitive) and the didOpen languageId. A server with
    /// per-language variance (the C family's two parse modes) carries
    /// several entries; an extension must not appear twice across the
    /// whole table (pinned by tests).
    public struct Language: Sendable, Equatable {
        public let extensions: Set<String>
        public let languageId: String

        public init(extensions: Set<String>, languageId: String) {
            self.extensions = extensions
            self.languageId = languageId
        }
    }

    /// One server row. `fallbackFlags` become clangd-style
    /// initializationOptions.fallbackFlags — flags applied ONLY to the
    /// no-compile-database fallback command; a database entry (cmake's
    /// CMAKE_CXX_STANDARD via CMAKE_EXPORT_COMPILE_COMMANDS) always
    /// wins. `behavior` is the typed link to LSPServerSetup's switch —
    /// declared on the row, so a key rename can never detach it.
    public struct Spec: Sendable, Equatable {
        public let key: String
        public let command: String
        /// Fixed, system-wide candidate paths — user-independent.
        public let systemPaths: [String]
        /// Home-scoped candidates as suffixes of a home directory
        /// (leading slash included, e.g. "/.cargo/bin/rust-analyzer").
        /// The table deliberately carries NO home of its own: the App
        /// seam supplies it through `paths(home:)`. The natural
        /// spelling — `NSHomeDirectory()` — resolves the REAL uid's
        /// passwd entry (probed: deaf to $HOME), so a `sudo` run would
        /// bake /root into this `static let` and the invoking user's
        /// binaries would silently vanish from discovery.
        public let homeSuffixes: [String]
        public let arguments: [String]
        public let fallbackFlags: [String]
        public let behavior: Behavior
        public let languages: [Language]

        public init(key: String, command: String, systemPaths: [String],
                    homeSuffixes: [String],
                    arguments: [String] = [], fallbackFlags: [String] = [],
                    behavior: Behavior = .none, languages: [Language]) {
            self.key = key
            self.command = command
            self.systemPaths = systemPaths
            self.homeSuffixes = homeSuffixes
            self.arguments = arguments
            self.fallbackFlags = fallbackFlags
            self.behavior = behavior
            self.languages = languages
        }

        /// The full candidate list for a home directory: system-wide
        /// paths first, then the home-scoped suffixes appended to the
        /// given home.
        public func paths(home: String) -> [String] {
            systemPaths + homeSuffixes.map { home + $0 }
        }

        /// The wire form of this row's server-specific initialize
        /// options (nil when the server needs none) — the clangd
        /// `fallbackFlags` key lives HERE, with the row's data, not in
        /// the caller's loop.
        public var initializationOptions: [String: Any]? {
            fallbackFlags.isEmpty ? nil : ["fallbackFlags": fallbackFlags]
        }
    }

    /// The clangd candidates — shared by the C family's two rows (one
    /// binary, per-family fallback), so the discovery list exists once
    /// and cannot drift between the rows. System-wide entries and
    /// home-scoped suffixes (joined to the caller's home by
    /// `Spec.paths(home:)`).
    private static let clangdSystemPaths: [String] = [
        "/usr/bin/clangd",
        "/usr/local/bin/clangd",
        "/home/linuxbrew/.linuxbrew/bin/clangd",
        "/opt/homebrew/bin/clangd",
    ]

    private static let clangdHomeSuffixes: [String] = ["/.local/bin/clangd"]

    public static let all: [Spec] = [
        Spec(
            key: "swift",
            command: "sourcekit-lsp",
            systemPaths: [
                "/usr/bin/sourcekit-lsp",
                "/usr/local/bin/sourcekit-lsp",
                "/home/linuxbrew/.linuxbrew/bin/sourcekit-lsp",
                "/opt/homebrew/bin/sourcekit-lsp",
                // Xcode's own: macOS carries the server inside its
                // Command Line Tools, not on PATH.
                "/Library/Developer/CommandLineTools/usr/bin/sourcekit-lsp",
            ],
            homeSuffixes: ["/.swiftenv/shims/sourcekit-lsp"],
            languages: [Language(extensions: ["swift"], languageId: "swift")]
        ),
        Spec(
            key: "csharp",
            command: "omnisharp",
            systemPaths: [
                "/usr/bin/omnisharp",
                "/usr/local/bin/omnisharp",
            ],
            homeSuffixes: ["/.dotnet/tools/omnisharp"],
            arguments: ["-lsp"],
            languages: [Language(extensions: ["cs", "csx"], languageId: "csharp")]
        ),
        Spec(
            key: "go",
            command: "gopls",
            systemPaths: [
                "/usr/bin/gopls",
                "/usr/local/bin/gopls",
                "/home/linuxbrew/.linuxbrew/bin/gopls",
                "/opt/homebrew/bin/gopls",
            ],
            homeSuffixes: ["/go/bin/gopls"],
            languages: [Language(extensions: ["go"], languageId: "go")]
        ),
        Spec(
            key: "rust",
            command: "rust-analyzer",
            systemPaths: [
                "/usr/bin/rust-analyzer",
                "/usr/local/bin/rust-analyzer",
                "/home/linuxbrew/.linuxbrew/bin/rust-analyzer",
                "/opt/homebrew/bin/rust-analyzer",
            ],
            homeSuffixes: ["/.cargo/bin/rust-analyzer"],
            languages: [Language(extensions: ["rs"], languageId: "rust")]
        ),
        Spec(
            key: "bash",
            command: "bash-language-server",
            systemPaths: [
                "/usr/bin/bash-language-server",
                "/usr/local/bin/bash-language-server",
                "/home/linuxbrew/.linuxbrew/bin/bash-language-server",
                "/opt/homebrew/bin/bash-language-server",
            ],
            homeSuffixes: [
                "/.npm-global/bin/bash-language-server",
                "/.local/bin/bash-language-server",
            ],
            arguments: ["start"],
            languages: [Language(extensions: ["sh", "bash"], languageId: "shellscript")]
        ),
        // Python: basedpyright only — it is the pyright fork that implements
        // semantic tokens (pyright lacks them entirely). pip/uv install.
        // Its settings push after start is the row's Behavior, executed in
        // LSPServerSetup.
        Spec(
            key: "python",
            command: "basedpyright-langserver",
            systemPaths: [
                "/usr/local/bin/basedpyright-langserver",
                "/usr/bin/basedpyright-langserver",
                "/home/linuxbrew/.linuxbrew/bin/basedpyright-langserver",
                "/opt/homebrew/bin/basedpyright-langserver",
            ],
            homeSuffixes: ["/.local/bin/basedpyright-langserver"],
            arguments: ["--stdio"],
            behavior: .pythonWorkspaceSettings,
            languages: [Language(extensions: ["py", "pyw", "pyi"], languageId: "python")]
        ),
        // C family — TWO rows of one binary: the flagless fallback
        // standard is PER LANGUAGE FAMILY (a -std flag carries the
        // family, so one flat fallbackFlags list would poison the other
        // half — probed: a .c file under [-std=c++20] gets BOTH the
        // driver error "not allowed with 'C'" AND parses as C++, false
        // diagnostics on valid C). The C row needs NO fallback flags —
        // clangd's own .c default (gnu17) is already correct; the C++
        // row bumps the flagless default from gnu++17 to c++20
        // (std::ranges unresolvable otherwise), and a database entry
        // (cmake's CMAKE_CXX_STANDARD via CMAKE_EXPORT_COMPILE_COMMANDS)
        // always wins for both.
        Spec(
            key: "c",
            command: "clangd",
            systemPaths: clangdSystemPaths,
            homeSuffixes: clangdHomeSuffixes,
            languages: [Language(extensions: ["c"], languageId: "c")]
        ),
        Spec(
            key: "cpp",
            command: "clangd",
            systemPaths: clangdSystemPaths,
            homeSuffixes: clangdHomeSuffixes,
            fallbackFlags: ["-std=c++20"],
            languages: [
                Language(extensions: ["h", "cpp", "cc", "cxx", "hpp", "hxx"], languageId: "cpp"),
            ]
        ),
    ]

    /// The table's keyed access — the KEY is the join token of the
    /// whole wiring (this table emits it, `lspClients` is keyed by it,
    /// behavior resolves from it). nil for a key with no row
    /// (unreachable from setupLSP, where keys come from rows;
    /// defensive for future callers).
    public static func spec(forKey key: String) -> Spec? {
        all.first { $0.key == key }
    }

    /// The filesystem's answer to the lookup below: a regular file that
    /// is executable (the test's `access(X_OK)` alone also passes a
    /// searchable directory).
    public static func isExecutableFile(atPath path: String) -> Bool {
        PathResolver.isRegularFile(path) && FileManager.default.isExecutableFile(atPath: path)
    }

    /// Where a row's server is, when it is installed: the first of the
    /// row's candidates that is an executable file — the table's fixed
    /// paths, then the home-scoped ones — else the first executable of
    /// that name along `searchPath`. The PATH lookup every shell does is
    /// done here in the process: no child to spawn for it, and nothing
    /// that depends on a `which` being installed. Only absolute entries
    /// of the path are searched; a relative one names a directory only
    /// the caller's working directory could resolve. `isExecutable` is
    /// the caller's view of the filesystem, which keeps the lookup a
    /// pure function of its inputs.
    public static func executable(for spec: Spec, home: String, searchPath: String,
                                  isExecutable: (String) -> Bool) -> String? {
        for path in spec.paths(home: home) {
            if isExecutable(path) { return path }
        }
        return onPath(spec.command, searchPath: searchPath, isExecutable: isExecutable)
    }

    /// The first executable named `command` along a `:`-separated path.
    public static func onPath(_ command: String, searchPath: String,
                              isExecutable: (String) -> Bool) -> String? {
        for directory in searchPath.split(separator: ":") {
            guard directory.hasPrefix("/") else { continue }
            let candidate = directory.hasSuffix("/") ? "\(directory)\(command)" : "\(directory)/\(command)"
            if isExecutable(candidate) { return candidate }
        }
        return nil
    }

    /// The language entry covering the extension, with its server.
    private static func language(forExt ext: String) -> (spec: Spec, language: Language)? {
        for spec in all {
            if let language = spec.languages.first(where: { $0.extensions.contains(ext) }) {
                return (spec, language)
            }
        }
        return nil
    }

    /// The `lspClients` key owning this extension, nil when no language
    /// server is configured for it — nil short-circuits the whole
    /// pipeline (didOpen/didChange/didClose, semantic tokens,
    /// diagnostics, `gd`).
    public static func serverKey(forExt ext: String) -> String? {
        language(forExt: ext)?.spec.key
    }

    /// The `textDocument/didOpen` languageId for this extension;
    /// "plaintext" for extensions without a server.
    public static func languageId(forExt ext: String) -> String {
        language(forExt: ext)?.language.languageId ?? "plaintext"
    }

    /// Path-addressed conveniences — the extension-extraction policy
    /// (NSString pathExtension: no dot, case-sensitive, "" for none)
    /// lives with the table, not at its callers.
    public static func serverKey(forPath path: String) -> String? {
        serverKey(forExt: (path as NSString).pathExtension)
    }

    public static func languageId(forPath path: String) -> String {
        languageId(forExt: (path as NSString).pathExtension)
    }
}

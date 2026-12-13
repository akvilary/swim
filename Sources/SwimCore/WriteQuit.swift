/// The write-and-quit family of the command line, spelled the way vim
/// spells it. A command is a NAME that may be shortened to any
/// unambiguous beginning — in vim's help `:qa[ll]`: `qa` is the part every
/// spelling keeps, `ll` the optional rest — with `!` glued to its end.
/// Nothing else combines: `:wqa` is ONE command (`wqall`), not `:wq` with
/// an `a`; `:q !` with a space is no command of this family.
///
/// What a command DOES is the caller's — an editor writes, the
/// application closes and quits — but its SPELLING is decided here, once:
/// a window, the editor and the application cannot disagree about what
/// the user typed.
public enum WriteQuit: Equatable, Sendable {
    /// `:w[rite][!]` — write the current tab.
    case write(force: Bool)
    /// `:q[uit][!]`, `:bd[elete][!]` — close the current window or tab.
    case quit(force: Bool)
    /// `:wq[!]` — write, then close.
    case writeQuit(force: Bool)
    /// `:x[it][!]`, `:exi[t][!]` — write when changes were made, then
    /// close.
    case exit(force: Bool)
    /// `:qa[ll][!]`, `:quita[ll][!]` — quit the application.
    case quitAll(force: Bool)
    /// `:wqa[ll][!]`, `:xa[ll][!]` — write every changed tab, then quit.
    case writeQuitAll(force: Bool)

    /// The command `text` names — nil when it names none: an unknown
    /// word, or a spelling shorter than a name keeps (`:qu` is `:quit`,
    /// `:qa` is `:qall`, `:quall` is nothing — vim's E492).
    public static func parse(_ text: String) -> WriteQuit? {
        let force = text.hasSuffix("!")
        let name = force ? String(text.dropLast()) : text
        guard let spelling = spellings.first(where: {
            name.count >= $0.stem.count && $0.full.hasPrefix(name)
        }) else { return nil }
        return WriteQuit(kind: spelling.kind, force: force)
    }

    private enum Kind { case write, quit, writeQuit, exit, quitAll, writeQuitAll }

    private init(kind: Kind, force: Bool) {
        switch kind {
        case .write: self = .write(force: force)
        case .quit: self = .quit(force: force)
        case .writeQuit: self = .writeQuit(force: force)
        case .exit: self = .exit(force: force)
        case .quitAll: self = .quitAll(force: force)
        case .writeQuitAll: self = .writeQuitAll(force: force)
        }
    }

    /// One spelling of a command: `stem` — the shortest there is, the
    /// part every abbreviation keeps; `full` — the longest. A text names
    /// the command when it is at least the stem and a beginning of the
    /// full name (vim's square brackets, read literally). No two rows
    /// answer to one text: the stems are what they are so that `w`, `wq`,
    /// `wqa` and `xa`, `x` and `exi`, `q`, `qa` and `quita` each keep
    /// their own.
    private static let spellings: [(stem: String, full: String, kind: Kind)] = [
        ("w", "write", .write),
        ("wq", "wq", .writeQuit),
        ("wqa", "wqall", .writeQuitAll),
        ("xa", "xall", .writeQuitAll),
        ("x", "xit", .exit),
        ("exi", "exit", .exit),
        ("q", "quit", .quit),
        ("qa", "qall", .quitAll),
        ("quita", "quitall", .quitAll),
        ("bd", "bdelete", .quit),
    ]
}

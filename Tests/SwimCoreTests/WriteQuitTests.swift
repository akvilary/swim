import Testing
import SwimCore

/// The same command with `!` — what every spelling answers to when the
/// user forces it.
private extension WriteQuit {
    var forced: WriteQuit {
        switch self {
        case .write: .write(force: true)
        case .quit: .quit(force: true)
        case .writeQuit: .writeQuit(force: true)
        case .exit: .exit(force: true)
        case .quitAll: .quitAll(force: true)
        case .writeQuitAll: .writeQuitAll(force: true)
        }
    }
}

/// The command line's write-and-quit family, spelled the way vim spells
/// it: a name shortened to any unambiguous beginning, `!` glued to it,
/// and nothing else — `:wqa` is one command, not a combination.
struct WriteQuitTests {

    /// Every spelling vim's help lists, and the `!` of each.
    @Test func everySpellingNamesItsCommand() {
        let spelled: [(text: String, command: WriteQuit)] = [
            ("w", .write(force: false)), ("wr", .write(force: false)),
            ("wri", .write(force: false)), ("writ", .write(force: false)),
            ("write", .write(force: false)),
            ("wq", .writeQuit(force: false)),
            ("wqa", .writeQuitAll(force: false)), ("wqal", .writeQuitAll(force: false)),
            ("wqall", .writeQuitAll(force: false)), ("xa", .writeQuitAll(force: false)),
            ("xal", .writeQuitAll(force: false)), ("xall", .writeQuitAll(force: false)),
            ("x", .exit(force: false)), ("xi", .exit(force: false)), ("xit", .exit(force: false)),
            ("exi", .exit(force: false)), ("exit", .exit(force: false)),
            ("q", .quit(force: false)), ("qu", .quit(force: false)),
            ("qui", .quit(force: false)), ("quit", .quit(force: false)),
            ("bd", .quit(force: false)), ("bdelete", .quit(force: false)),
            ("qa", .quitAll(force: false)), ("qal", .quitAll(force: false)),
            ("qall", .quitAll(force: false)), ("quita", .quitAll(force: false)),
            ("quitall", .quitAll(force: false)),
        ]
        for (text, command) in spelled {
            #expect(WriteQuit.parse(text) == command, "\"\(text)\"")
            #expect(WriteQuit.parse(text + "!") == command.forced, "\"\(text)!\"")
        }
    }

    /// The names keep their beginnings apart — the short spellings of
    /// neighbouring commands are different commands, never a prefix
    /// read as another.
    @Test func theShortestSpellingsAreTheirOwnCommands() {
        #expect(WriteQuit.parse("w") == .write(force: false))
        #expect(WriteQuit.parse("wq") == .writeQuit(force: false))
        #expect(WriteQuit.parse("wqa") == .writeQuitAll(force: false))
        #expect(WriteQuit.parse("x") == .exit(force: false))
        #expect(WriteQuit.parse("xa") == .writeQuitAll(force: false))
        #expect(WriteQuit.parse("q") == .quit(force: false))
        #expect(WriteQuit.parse("qa") == .quitAll(force: false))
        #expect(WriteQuit.parse("quit") == .quit(force: false))
        #expect(WriteQuit.parse("quita") == .quitAll(force: false))
    }

    /// What names no command of the family — vim's E492: a wrong
    /// abbreviation, another case, another word, a `!` that is not
    /// last. (`:e` is a command, but of another family: the editor's.)
    @Test func nothingElseIsACommand() {
        for text in ["", "!", "quall", "exitall", "wa", "qw", "e", "W", "Q", "X",
                     "qa!!", "!q", " q", "q ", "forcequit", "help", "42", "wq x"] {
            #expect(WriteQuit.parse(text) == nil, "\"\(text)\"")
        }
    }
}

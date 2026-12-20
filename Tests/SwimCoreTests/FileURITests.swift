import Testing
@testable import SwimCore

/// The LSP document URI and its mirror: what a language server is told
/// about a document, and what swim makes of what it answers.
struct FileURITests {
    /// The common case is byte for byte what it was before the
    /// encoding: a path of URI-admitted characters.
    @Test func anAsciiPathIsSpelledAsBefore() {
        #expect(FileURI.encode("/home/u/dev/a.go") == "file:///home/u/dev/a.go")
        #expect(FileURI.encode("/tmp/swim-lsp-1234-5678/b.swift") == "file:///tmp/swim-lsp-1234-5678/b.swift")
        #expect(FileURI.decode("file:///home/u/dev/a.go") == "/home/u/dev/a.go")
    }

    /// What a URI must encode — the non-ASCII of a Cyrillic name, the
    /// space, `#`, `?` — and the round trip back.
    @Test func whatAUriRequiresIsEncoded() {
        let uri = FileURI.encode("/tmp/кв/a b#c?d.swift")
        #expect(uri == "file:///tmp/%D0%BA%D0%B2/a%20b%23c%3Fd.swift")
        #expect(FileURI.decode(uri) == "/tmp/кв/a b#c?d.swift")
        // A percent sign of the name itself, lest it read as an escape.
        #expect(FileURI.encode("/tmp/100%.swift") == "file:///tmp/100%25.swift")
        #expect(FileURI.decode("file:///tmp/100%25.swift") == "/tmp/100%.swift")
    }

    /// Either spelling decodes: percent-encoded, from any server; raw,
    /// from one that echoes what a client sent before this encoding.
    @Test func bothSpellingsDecode() {
        #expect(FileURI.decode("file:///tmp/%D0%BA%D0%B2/%D1%84%D0%B0%D0%B9%D0%BB.swift") == "/tmp/кв/файл.swift")
        #expect(FileURI.decode("file:///tmp/кв/файл.swift") == "/tmp/кв/файл.swift")
    }

    @Test func anotherSchemeAndABarePathPassThrough() {
        #expect(FileURI.decode("untitled:Untitled-1") == "untitled:Untitled-1")
        #expect(FileURI.decode("/tmp/a.go") == "/tmp/a.go")
    }
}

import Testing
@testable import SwimCore

/// Fixtures for the `--numstat -z` parser — every record shape swim
/// consumes, pinned against real git's output.
struct NumstatTests {
    @Test func plainRecords() {
        let output = "12\t3\tSources/a.swift\0" + "0\t1\tb.txt\0"
        #expect(Numstat.parse(output) == [
            Numstat.Entry(added: 12, deleted: 3, path: "Sources/a.swift"),
            Numstat.Entry(added: 0, deleted: 1, path: "b.txt"),
        ])
    }

    /// A rename's path is empty and the old and the new names follow as
    /// the next two fields; the entry names the file as it is now —
    /// the un-z form would print `old => new`, a string naming neither.
    @Test func aRenameKeepsTheNewName() {
        let output = "0\t0\t\0old/a.txt\0new/b.txt\0" + "4\t2\tc.txt\0"
        #expect(Numstat.parse(output) == [
            Numstat.Entry(added: 0, deleted: 0, path: "new/b.txt"),
            Numstat.Entry(added: 4, deleted: 2, path: "c.txt"),
        ])
    }

    /// The reason for `-z`: a non-ASCII name comes raw, where the
    /// un-z form quotes it as `"\320\272\320\262/…"`.
    @Test func rawPathsSurvive() {
        let output = "0\t1\tкв/заметка & «файл».txt\0"
        #expect(Numstat.parse(output) == [Numstat.Entry(added: 0, deleted: 1, path: "кв/заметка & «файл».txt")])
    }

    /// A binary file counts nothing; a tab inside a name stays in the
    /// path; the empty field after the last NUL, a field without the
    /// tabs and one with a single tab are no records.
    @Test func exoticShapesAreHonest() {
        let output = "-\t-\tlogo.png\0" + "1\t2\ta\tb.txt\0" + "\0" + "garbage\0" + "1\t2\0"
        #expect(Numstat.parse(output) == [
            Numstat.Entry(added: 0, deleted: 0, path: "logo.png"),
            Numstat.Entry(added: 1, deleted: 2, path: "a\tb.txt"),
        ])
    }

    @Test func emptyOutput() {
        #expect(Numstat.parse("") == [])
    }
}

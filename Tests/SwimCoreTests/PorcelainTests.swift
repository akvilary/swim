import Testing
@testable import SwimCore

/// Regression fixtures for the `--porcelain -z` parser and the change
/// classification — every entry shape swim consumes. Keep in sync with
/// the two consumers (git panel status list, Application decoration
/// fetch): the rename orig-field consumption is the subtle part.
struct PorcelainTests {
    @Test func plainEntries() {
        let output = "M  a.txt\0 M b.txt\0?? new.txt\0A  staged.txt\0"
        #expect(Porcelain.parse(output) == [
            Porcelain.Entry(x: "M", y: " ", path: "a.txt", origPath: nil),
            Porcelain.Entry(x: " ", y: "M", path: "b.txt", origPath: nil),
            Porcelain.Entry(x: "?", y: "?", path: "new.txt", origPath: nil),
            Porcelain.Entry(x: "A", y: " ", path: "staged.txt", origPath: nil),
        ])
    }

    @Test func renameConsumesOrigField() {
        // The orig path arrives as the NEXT NUL field — it must not be
        // misparsed as an entry of its own.
        let output = "R  new.txt\0old.txt\0 M next.txt\0"
        let entries = Porcelain.parse(output)
        #expect(entries.count == 2)
        #expect(entries[0] == Porcelain.Entry(x: "R", y: " ", path: "new.txt", origPath: "old.txt"))
        #expect(entries[1].path == "next.txt")
    }

    @Test func stagedCopyKeepsOrig() {
        let output = "C  copy.txt\0src.txt\0"
        #expect(Porcelain.parse(output) == [
            Porcelain.Entry(x: "C", y: " ", path: "copy.txt", origPath: "src.txt")
        ])
    }

    @Test func rawPathsSurvive() {
        // -z keeps exotic names raw: no quoting, no escapes.
        let output = "?? кв/иллица & «имя».txt\0"
        #expect(Porcelain.parse(output).first?.path == "кв/иллица & «имя».txt")
    }

    @Test func shortFieldsSkipped() {
        let output = "XY\0?? ok.txt\0"
        #expect(Porcelain.parse(output).map(\.path) == ["ok.txt"])
    }

    @Test func emptyOutput() {
        #expect(Porcelain.parse("").isEmpty)
    }

    @Test func classifyPrecedence() {
        // Any worktree change (Y) outranks the index: MM/AM → unstaged.
        // Untracked is the only green class; a staged add counts as
        // staged (the panel's A letter wears stagedColor too); a fully
        // staged change is staged; nothing-to-color shapes are nil.
        #expect(GitChangeClass.classify(x: "?", y: "?") == .added)
        #expect(GitChangeClass.classify(x: "A", y: " ") == .staged)
        #expect(GitChangeClass.classify(x: "M", y: " ") == .staged)
        #expect(GitChangeClass.classify(x: "R", y: " ") == .staged)
        #expect(GitChangeClass.classify(x: "D", y: " ") == .staged)
        #expect(GitChangeClass.classify(x: " ", y: "M") == .unstaged)
        #expect(GitChangeClass.classify(x: "M", y: "M") == .unstaged)
        #expect(GitChangeClass.classify(x: "A", y: "M") == .unstaged)
        #expect(GitChangeClass.classify(x: " ", y: "D") == .unstaged)
        #expect(GitChangeClass.classify(x: "U", y: "U") == .unstaged)  // conflict
        #expect(GitChangeClass.classify(x: " ", y: " ") == nil)
    }

    @Test func entryChangeClassMatchesClassify() {
        let entry = Porcelain.Entry(x: "A", y: "M", path: "f", origPath: nil)
        #expect(entry.changeClass == .unstaged)
    }

    // MARK: The directory fold

    /// Every directory below the root on a changed file's way down
    /// takes the file's class; the file's own mark stays as it was.
    @Test func theFoldMarksEveryDirectoryBelowTheRoot() {
        #expect(GitChangeClass.foldedIntoDirectories(
            ["/r/s/d/f.txt": .added], below: "/r") == [
            "/r/s/d/f.txt": .added,
            "/r/s/d": .added,
            "/r/s": .added,
        ])
    }

    /// The explorer's order: any unstaged change, else a new file,
    /// else staged — a directory is blue only when EVERYTHING under it
    /// sits in the index, green when nothing but new files are there.
    @Test func aDirectoryTakesTheStrongestClassBelowIt() {
        func directory(_ marks: [String: GitChangeClass]) -> GitChangeClass? {
            GitChangeClass.foldedIntoDirectories(marks, below: "/r")["/r/s"]
        }
        #expect(directory(["/r/s/a": .staged]) == .staged)
        #expect(directory(["/r/s/a": .added]) == .added)
        #expect(directory(["/r/s/a": .unstaged]) == .unstaged)
        // A new file beside a staged one: the directory is not fully
        // staged — green outranks blue.
        #expect(directory(["/r/s/a": .staged, "/r/s/b": .added]) == .added)
        // Any unstaged change outranks both.
        #expect(directory(["/r/s/a": .staged, "/r/s/b": .unstaged]) == .unstaged)
        #expect(directory(["/r/s/a": .added, "/r/s/b": .unstaged]) == .unstaged)
        #expect(directory(["/r/s/a": .staged, "/r/s/b": .added, "/r/s/c": .unstaged]) == .unstaged)
        // The same classes on the other files: which file holds which
        // class decides nothing.
        #expect(directory(["/r/s/a": .added, "/r/s/b": .staged]) == .added)
        #expect(directory(["/r/s/a": .unstaged, "/r/s/b": .staged, "/r/s/c": .added]) == .unstaged)
    }

    /// The fold knows its bounds: nothing at or above the root (no row
    /// there), a path outside the root untouched, a sibling sharing a
    /// name prefix another path, a directory git names itself (a
    /// changed submodule) meeting a deeper mark, and the degenerate
    /// shapes that must not trap.
    @Test func theFoldKnowsItsBounds() {
        // A file directly in the root: no directory to mark.
        #expect(GitChangeClass.foldedIntoDirectories(["/r/a.txt": .unstaged], below: "/r")
                == ["/r/a.txt": .unstaged])
        // Outside the root: left as it is, nothing marked.
        #expect(GitChangeClass.foldedIntoDirectories(["/elsewhere/s/a": .added], below: "/r")
                == ["/elsewhere/s/a": .added])
        // A sibling sharing a name prefix is another path.
        let prefixed = GitChangeClass.foldedIntoDirectories(
            ["/r/a.txt": .added, "/r/ab/c.txt": .staged], below: "/r")
        #expect(prefixed["/r/ab"] == .staged)
        #expect(prefixed["/r/a"] == nil)
        #expect(prefixed.count == 3)
        // A directory git names itself: the stronger of its own entry
        // and the marks under it.
        #expect(GitChangeClass.foldedIntoDirectories(
            ["/r/sub": .staged, "/r/sub/x": .added], below: "/r")["/r/sub"] == .added)
        #expect(GitChangeClass.foldedIntoDirectories(
            ["/r/sub": .unstaged, "/r/sub/x": .added], below: "/r")["/r/sub"] == .unstaged)
        // Sibling directories take their own classes.
        let siblings = GitChangeClass.foldedIntoDirectories(
            ["/r/s/a": .added, "/r/t/b": .unstaged], below: "/r")
        #expect(siblings["/r/s"] == .added && siblings["/r/t"] == .unstaged)
        // Degenerate shapes: the empty marks; the root itself with a
        // trailing slash cuts to no components (`remainder`'s empty
        // array) and marks nothing.
        #expect(GitChangeClass.foldedIntoDirectories([:], below: "/r") == [:])
        #expect(GitChangeClass.foldedIntoDirectories(["/r/": .added], below: "/r")
                == ["/r/": .added])
        // The filesystem root as the tree's root; a root with a
        // trailing slash; exotic names as components.
        #expect(GitChangeClass.foldedIntoDirectories(["/a/b/c.txt": .added], below: "/")["/a/b"]
                == .added)
        #expect(GitChangeClass.foldedIntoDirectories(["/r/s/f.txt": .added], below: "/r/")["/r/s"]
                == .added)
        #expect(GitChangeClass.foldedIntoDirectories(
            ["/r/кв/иллица & «имя».txt": .added], below: "/r")["/r/кв"] == .added)
    }
}

import Testing
import Foundation
import SwimCore
@testable import Swim

/// The buffer ENTRY — the one way a user-typed path becomes a buffer
/// (`BufferManager.entryPath` through `open`/`replaceCurrent`): a leading `~`
/// is the SESSION home (injected here — tests never touch the process
/// binding), the tab's identity, its content read and its stamp address the
/// SAME path, and a directory is refused with vim's E502 text instead of
/// becoming a phantom empty tab named after it.
@MainActor
struct BufferEntryTests {

    private func makeFile(_ path: String, _ text: String) {
        _ = FileManager.default.createFile(atPath: path, contents: Data(text.utf8))
    }

    // MARK: - The directory refusal

    @Test func editCommandRefusesADirectory() throws {
        try withTempDirectory("entry") { dir in
            let w = makeTestEditor(lineCount: 3)
            let before = w.tabs.active
            _ = w.executeCommand("e \(dir)")
            #expect(w.lastError == "\"\(dir)\" is a directory")
            #expect(w.tabs.active === before, "the current tab must stay untouched")
            #expect(w.tabs.count == 1)
            #expect(w.filePath == nil)
        }
    }

    @Test func editForceRefusesADirectoryToo() throws {
        try withTempDirectory("entry") { dir in
            let w = makeTestEditor(lineCount: 3)
            _ = w.executeCommand("e! \(dir)")
            #expect(w.lastError == "\"\(dir)\" is a directory")
            #expect(w.tabs.count == 1)
        }
    }

    @Test func modifiedBufferKeepsVimsOrdering() throws {
        // vim reports E37 (no write since last change) BEFORE E502 —
        // the directory refusal surfaces with `!`, which is when it
        // would actually be attempted.
        try withTempDirectory("entry") { dir in
            let w = makeTestEditor(lineCount: 3)
            w.tabs.active.modified = true   // raw insert doesn't flag it; the guard reads the flag
            _ = w.executeCommand("e \(dir)")
            #expect(w.lastError == "No write since last change (add ! to override)")
            #expect(w.tabs.count == 1)
            _ = w.executeCommand("e! \(dir)")
            #expect(w.lastError == "\"\(dir)\" is a directory")
        }
    }

    @Test func symlinkToDirectoryIsRefused() throws {
        try withTempDirectory("entry") { dir in
            try FileManager.default.createDirectory(atPath: dir + "/sub", withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: dir + "/alias", withDestinationPath: dir + "/sub")
            let w = makeTestEditor(lineCount: 1)
            _ = w.executeCommand("e \(dir)/alias")
            #expect(w.lastError == "\"\(dir)/alias\" is a directory")
        }
    }

    @Test func nonexistentPathStillOpensANewBuffer() throws {
        // `:e <new-name>` creates a buffer for a not-yet-existing file —
        // the refusal must not over-reach.
        try withTempDirectory("entry") { dir in
            let missing = dir + "/fresh-notes.txt"
            let w = makeTestEditor(lineCount: 0)
            _ = w.executeCommand("e \(missing)")
            #expect(w.lastError == nil)
            #expect(w.filePath == missing)
            #expect(w.tabs.active.buffer.totalLength == 0)
        }
    }

    @Test func openFileRefusesADirectoryToo() throws {
        try withTempDirectory("entry") { dir in
            let w = makeTestEditor(lineCount: 0)
            #expect(w.openFile(dir) == false)
            #expect(w.lastError == "\"\(dir)\" is a directory")
            #expect(w.tabs.count == 1)
        }
    }

    // MARK: - Identity, read and stamp address the same path

    @Test func aLexicalDetourPastADanglingLinkReadsTheNamedFile() throws {
        // `dang/../x`: the identity collapses to the real sibling. The
        // read must address the IDENTITY — a read of the raw target
        // dies at the dangling component, leaving an empty buffer
        // named after a real file (and `:w` truncating it).
        try withTempDirectory("entry") { dir in
            makeFile(dir + "/x.txt", "REAL SIBLING")
            try FileManager.default.createSymbolicLink(atPath: dir + "/dang", withDestinationPath: dir + "/gone")
            let w = makeTestEditor(lineCount: 0)
            _ = w.executeCommand("e \(dir)/dang/../x.txt")
            #expect(w.filePath == dir + "/x.txt")
            #expect(w.tabs.active.buffer.getAllText() == "REAL SIBLING")
        }
    }

    @Test func aNeverReadTabAsksBeforeOverwritingOnceTheDiskIsStatable() throws {
        // The nil-stamp rule on a fixture every platform treats the same:
        // a dangling link is not stat-able, so the tab opens with NO
        // stamp (nothing was read) and an empty buffer. Once the target
        // appears the disk IS stat-able — and `:w` asks instead of
        // letting that empty buffer overwrite a file the tab never held.
        try withTempDirectory("entry") { dir in
            let target = dir + "/late.txt"
            let link = dir + "/late-link"
            try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
            let w = makeTestEditor(lineCount: 0)
            _ = try w.tabs.open(path: link)
            #expect(w.tabs.active.fileStamp == nil)
            #expect(w.tabs.active.buffer.totalLength == 0)

            makeFile(target, "arrived")
            #expect(FileStamp.of(link) != nil)
            w.write()                    // the write `:w` asks the application for
            #expect(w.lastError?.hasPrefix("Changed on disk") == true, "the pre-write guard must ask")
            #expect(w.mode == .command, "the confirm prompt owns the command line")
        }
    }

    @Test func aReadFileIsStampedSoItsOwnSaveNeverAsks() throws {
        // The counterpart: content that WAS read carries the file's
        // stamp — the ordinary save path stays prompt-free.
        try withTempDirectory("entry") { dir in
            makeFile(dir + "/a.txt", "read me")
            let w = makeTestEditor(lineCount: 0)
            _ = try w.tabs.open(path: dir + "/a.txt")
            #expect(w.tabs.active.fileStamp == FileStamp.of(dir + "/a.txt"))
        }
    }

    @Test func aNewFileSavesPromptFreeAndIsStamped() throws {
        // The ordinary new-file path: nothing on disk, so `:w` writes
        // without a prompt and the save stamps the tab.
        try withTempDirectory("entry") { dir in
            let fresh = dir + "/fresh.txt"
            let w = makeTestEditor(lineCount: 0)
            _ = w.executeCommand("e \(fresh)")
            w.buffer?.insert("hello", at: 0)
            w.write()                    // the write `:w` asks the application for
            #expect(w.lastError == nil, "nothing on disk — no prompt")
            #expect(w.mode == .normal)
            #expect(w.tabs.active.fileStamp == FileStamp.of(fresh))
            let written = try String(contentsOfFile: fresh, encoding: .utf8)
            #expect(written == "hello")
        }
    }

    @Test func aNeverReadTabIsQuietUntilReadableThenReloads() throws {
        // A dangling link is stat-able only once its target appears —
        // deterministic for any user (a mode-000 file would be readable
        // as root). Until then: no stamp, and every sweep is a no-op
        // (no reload loop). Once the file exists: a clean tab reloads.
        try withTempDirectory("entry") { dir in
            let target = dir + "/late.txt"
            let link = dir + "/late-link"
            try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
            let w = makeTestEditor(lineCount: 0)
            _ = try w.tabs.open(path: link)
            #expect(w.tabs.active.fileStamp == nil)
            #expect(w.tabs.reloadChangedOnDisk().isEmpty)
            #expect(w.tabs.reloadChangedOnDisk().isEmpty)

            makeFile(target, "arrived")
            #expect(w.tabs.reloadChangedOnDisk().count == 1)
            #expect(w.tabs.active.buffer.getAllText() == "arrived")
            // …and exactly once: the reload stamped the tab, so the next
            // sweep finds nothing to do.
            #expect(w.tabs.reloadChangedOnDisk().isEmpty)
        }
    }

    @Test func aModifiedNeverReadTabIsLeftAloneBySweepsAndAsksOnWrite() throws {
        // The same never-read tab (a dangling link), edited: the sweeps
        // must not touch a modified tab once the target appears, the
        // stamp stays nil, and `:w` asks.
        try withTempDirectory("entry") { dir in
            let target = dir + "/late.txt"
            let link = dir + "/late-link"
            try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
            let w = makeTestEditor(lineCount: 0)
            _ = try w.tabs.open(path: link)
            w.buffer?.insert("typed", at: 0)
            w.tabs.active.modified = true

            makeFile(target, "arrived")
            #expect(w.tabs.reloadChangedOnDisk().isEmpty)
            #expect(w.tabs.reloadChangedOnDisk().isEmpty)
            #expect(w.tabs.active.fileStamp == nil)
            #expect(w.tabs.active.buffer.getAllText() == "typed")
            w.write()                    // the write `:w` asks the application for
            #expect(w.lastError?.hasPrefix("Changed on disk") == true)
        }
    }

    /// What a failed forced reload is blamed on (the `r` answer of the
    /// changed-on-disk prompt): the one fingerprint the guard itself uses
    /// tells a GONE file from one that is still there and will not read.
    /// Portable — the dangling link plays the part of the vanished file.
    @Test func aFailedReloadIsBlamedOnTheRightThing() throws {
        try withTempDirectory("entry") { dir in
            makeFile(dir + "/a.txt", "x")
            let gone = "File no longer exists on disk — edits kept"
            let unreadable = "Cannot read the file — edits kept"

            // Still on disk: unreadable is the only remaining reason.
            #expect(BufferManager.reloadFailureMessage(for: dir + "/a.txt") == unreadable)
            // A path that became a directory is stat-able too.
            try FileManager.default.createDirectory(atPath: dir + "/now-dir", withIntermediateDirectories: true)
            #expect(BufferManager.reloadFailureMessage(for: dir + "/now-dir") == unreadable)

            // Gone: never existed, or a link whose target vanished.
            #expect(BufferManager.reloadFailureMessage(for: dir + "/never.txt") == gone)
            try FileManager.default.createSymbolicLink(atPath: dir + "/dang", withDestinationPath: dir + "/vanished")
            #expect(BufferManager.reloadFailureMessage(for: dir + "/dang") == gone)
        }
    }

    @Test func aLexicalDetourThroughALiveDirectoryLinkReadsTheNamedFile() throws {
        // The dangerous form of the raw-read bug: `link/../X` with
        // `link` pointing at a LIVE directory — the lexical collapse
        // and the kernel's physical walk can name two different,
        // existing files. Whichever Foundation takes as the identity,
        // the content must be THAT file's (never an empty buffer over
        // a real one).
        //
        // Its power is toolchain-dependent: here `standardizedFileURL`
        // yields the physical identity, so the raw spelling and the
        // identity read the same bytes and a raw-read regression would
        // pass. The DANGLING-link test above is the pin that catches it
        // (there the raw read dies); this one guards the other identity
        // choice should a toolchain make it.
        try withTempDirectory("entry") { dir in
            try FileManager.default.createDirectory(atPath: dir + "/phys/child", withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: dir + "/lex", withIntermediateDirectories: true)
            makeFile(dir + "/phys/X.txt", "PHYSICAL")
            makeFile(dir + "/lex/X.txt", "LEXICAL")
            try FileManager.default.createSymbolicLink(atPath: dir + "/lex/link", withDestinationPath: dir + "/phys/child")

            let w = makeTestEditor(lineCount: 0)
            _ = w.executeCommand("e \(dir)/lex/link/../X.txt")
            let identity = try #require(w.filePath)
            #expect([dir + "/phys/X.txt", dir + "/lex/X.txt"].contains(identity), "one of the two real files")
            #expect(w.tabs.active.buffer.getAllText() == (try String(contentsOfFile: identity, encoding: .utf8)),
                    "the content is the identity's file")
            #expect(w.tabs.active.fileStamp == FileStamp.of(identity))
        }
    }

    @Test func aPathEndingInDotDotOntoADirectoryIsRefused() throws {
        // `<file>/..` is a directory however it is read (the kernel
        // would fail the walk at the file) — refused like any other.
        try withTempDirectory("entry") { dir in
            makeFile(dir + "/file.txt", "x")
            try FileManager.default.createDirectory(atPath: dir + "/sub", withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: dir + "/dirlink", withDestinationPath: dir + "/sub")
            let w = makeTestEditor(lineCount: 0)
            _ = w.executeCommand("e \(dir)/file.txt/..")
            #expect(w.lastError == "\"\(dir)/file.txt/..\" is a directory")
            _ = w.executeCommand("e \(dir)/dirlink/..")
            #expect(w.lastError == "\"\(dir)/dirlink/..\" is a directory")
        }
    }

    // MARK: - One tab per file (the lookup every by-path operation shares)

    @Test func openingTheSameFileTwiceSwitchesToItsTab() throws {
        try withTempDirectory("entry") { dir in
            makeFile(dir + "/a.txt", "content")
            let w = makeTestEditor(lineCount: 0)   // the pristine [No Name]
            let first = try w.tabs.open(path: "~/a.txt", home: dir)
            #expect(first.isNew)
            #expect(w.tabs.count == 1, "the pristine [No Name] is replaced, not piled up")
            #expect(w.tabs.active.filePath == dir + "/a.txt")
            // Every spelling of the same file — the absolute path, a
            // lexical detour — lands on the ONE tab.
            for spelling in [dir + "/a.txt", dir + "/./a.txt", "~/sub/../a.txt"] {
                let again = try w.tabs.open(path: spelling, home: dir)
                #expect(!again.isNew, "\(spelling)")
                #expect(again.buffer === first.buffer, "\(spelling)")
            }
            #expect(w.tabs.count == 1)
        }
    }

    @Test func replaceCurrentSwitchesToAnOpenTabInsteadOfReplacing() throws {
        try withTempDirectory("entry") { dir in
            makeFile(dir + "/a.txt", "aaa")
            makeFile(dir + "/b.txt", "bbb")
            let w = makeTestEditor(lineCount: 0)
            _ = try w.tabs.open(path: dir + "/a.txt")
            _ = try w.tabs.open(path: dir + "/b.txt")
            #expect(w.tabs.count == 2)
            let discarded = try w.tabs.replaceCurrent(path: dir + "/a.txt")
            #expect(discarded == nil, "a switch, not a replacement")
            #expect(w.tabs.count == 2)
            #expect(w.filePath == dir + "/a.txt")
        }
    }

    @Test func replacingANamedTabReportsItClosed() throws {
        // The discarded buffer is handed to the delegate — the caller
        // sends LSP didClose for it.
        try withTempDirectory("entry") { dir in
            makeFile(dir + "/a.txt", "aaa")
            makeFile(dir + "/b.txt", "bbb")
            let stub = StubDelegate()
            let w = makeTestEditor(lineCount: 0)
            w.delegate = stub
            _ = try w.tabs.open(path: dir + "/a.txt")
            let old = w.tabs.active
            _ = w.editFile(dir + "/b.txt")
            #expect(stub.closedBuffers.count == 1)
            #expect(stub.closedBuffers.first === old)
        }
    }

    @Test func relativePathGetsAnAbsoluteIdentity() throws {
        // Relative to the process cwd (the package root under
        // `swift test`): the identity is the normalized absolute form.
        let w = makeTestEditor(lineCount: 0)
        _ = try w.tabs.open(path: "./Package.swift")
        // The identity is the process cwd joined with the relative
        // spelling — the package root under `swift test`.
        #expect(w.filePath == FileManager.default.currentDirectoryPath + "/Package.swift")
    }

    // MARK: - The tilde binding (an injected session home)

    @Test func tildeOpensTheGivenHomesFileAndRecordsItsIdentity() throws {
        // THE binding pin: the identity and the content read come from
        // the same string. If the read fell back to the raw path,
        // corelibs' passwd expansion would open ANOTHER file (or none)
        // under the buffer's stated identity.
        try withTempDirectory("entry") { fake in
            makeFile(fake + "/swim-entry-binding.txt", "real content")
            let w = makeTestEditor(lineCount: 0)
            let (_, isNew) = try w.tabs.open(path: "~/swim-entry-binding.txt", home: fake)
            #expect(isNew)
            #expect(w.tabs.active.filePath == fake + "/swim-entry-binding.txt")
            #expect(w.tabs.active.buffer.getAllText() == "real content")
        }
    }

    @Test func tildeDirectoryRefusesWithTheTypedPath() throws {
        try withTempDirectory("entry") { fake in
            try FileManager.default.createDirectory(atPath: fake + "/adir", withIntermediateDirectories: true)
            let w = makeTestEditor(lineCount: 0)
            do {
                _ = try w.tabs.replaceCurrent(path: "~/adir", home: fake)
                Issue.record("expected a directory refusal")
            } catch let error as BufferManager.OpenError {
                #expect(error == BufferManager.OpenError.isDirectory("~/adir"))
                #expect(error.message == "\"~/adir\" is a directory", "the message names the path AS TYPED")
            }
        }
    }

    @Test func tildeReplacesTheCurrentTabFromTheGivenHome() throws {
        // The `:e` half of the binding: the replacement reads the
        // session home's file and records its identity.
        try withTempDirectory("entry") { fake in
            makeFile(fake + "/b.txt", "from the session home")
            let w = makeTestEditor(lineCount: 0)
            let old = try w.tabs.replaceCurrent(path: "~/b.txt", home: fake)
            #expect(old != nil, "the pristine tab was replaced")
            #expect(w.tabs.count == 1)
            #expect(w.filePath == fake + "/b.txt")
            #expect(w.tabs.active.buffer.getAllText() == "from the session home")
        }
    }

    // MARK: - The untitled sentinel

    @Test func newFileIsANoOpOnAPristineTab() {
        // The startup call: a pristine [No Name] has nothing to reset.
        let w = makeTestEditor(lineCount: 0)
        let before = w.tabs.active
        w.newFile()
        #expect(w.tabs.active === before)
        #expect(w.tabs.count == 1)
    }

    @Test func untitledReplacementResetsAContentfulTab() {
        // The commit window reuses its editor between messages — the
        // fresh [No Name] must replace a contentful tab in place.
        let w = makeTestEditor(lineCount: 3)
        w.newFile()
        #expect(w.filePath == nil)
        #expect(w.tabs.count == 1)
        #expect(w.tabs.active.buffer.totalLength == 0)
    }
}

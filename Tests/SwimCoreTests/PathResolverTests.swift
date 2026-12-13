import Testing
import Foundation
import SwimCore

/// PathResolver — the ONE physical resolution authority behind the
/// "stamp path == read path == write path" invariant. Pins the two
/// behaviors Foundation's `resolvingSymlinksInPath` gets wrong for a
/// rename-based writer (probed): a DANGLING terminal link is left
/// unresolved (a naive writer would replace the link with a file),
/// and a symlinked PARENT is left unresolved when the leaf dangles
/// (the recipe must resolve the parent itself). Everything else —
/// existing chains, dir components, plain paths — is Foundation's
/// own semantics, pinned for regression.
struct PathResolverTests {

    private func writeFile(_ path: String, _ text: String) {
        _ = FileManager.default.createFile(atPath: path, contents: Data(text.utf8))
    }

    @Test func plainPathResolvesToItself() throws {
        try withTempDirectory("presolve") { dir in
            let f = dir + "/plain.txt"
            writeFile(f, "content")
            #expect(PathResolver.real(f) == f)
        }
    }

    @Test func terminalSymlinkResolvesToTarget() throws {
        try withTempDirectory("presolve") { dir in
            let target = dir + "/target.txt"
            writeFile(target, "content")
            let link = dir + "/link"
            try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
            #expect(PathResolver.real(link) == target)
        }
    }

    @Test func symlinkChainResolvesToFinalTarget() throws {
        try withTempDirectory("presolve") { dir in
            let target = dir + "/final.txt"
            writeFile(target, "content")
            try FileManager.default.createSymbolicLink(atPath: dir + "/second", withDestinationPath: target)
            try FileManager.default.createSymbolicLink(atPath: dir + "/first", withDestinationPath: dir + "/second")
            #expect(PathResolver.real(dir + "/first") == target)
        }
    }

    @Test func symlinkedParentResolves() throws {
        try withTempDirectory("presolve") { dir in
            let realDir = dir + "/real"
            try FileManager.default.createDirectory(atPath: realDir, withIntermediateDirectories: true)
            let target = realDir + "/file.txt"
            writeFile(target, "content")
            try FileManager.default.createSymbolicLink(atPath: dir + "/dirlink", withDestinationPath: realDir)
            #expect(PathResolver.real(dir + "/dirlink/file.txt") == target)
        }
    }

    @Test func danglingSymlinkResolvesToItsTarget() throws {
        try withTempDirectory("presolve") { dir in
            // Absolute target, nonexistent — the vim "create the target"
            // semantics a rename-based writer needs.
            let missing = dir + "/missing.conf"
            try FileManager.default.createSymbolicLink(atPath: dir + "/dang", withDestinationPath: missing)
            #expect(PathResolver.real(dir + "/dang") == missing)
        }
    }

    @Test func danglingRelativeTargetJoinsAgainstResolvedParent() throws {
        try withTempDirectory("presolve") { dir in
            // destinationOfSymbolicLink returns the raw relative target —
            // the join must be against the link's parent, not the CWD.
            try FileManager.default.createSymbolicLink(atPath: dir + "/dang", withDestinationPath: "rel.conf")
            #expect(PathResolver.real(dir + "/dang") == dir + "/rel.conf")
        }
    }

    @Test func danglingTargetWithDotDotResolvesToTheCleanSibling() throws {
        try withTempDirectory("presolve") { dir in
            let sub = dir + "/sub"
            try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)
            // "../out.conf" must yield the CLEAN sibling path — the
            // standardized join, not a lexically-dirty "…/sub/../out.conf"
            // (the OS would resolve the dirty form identically; the pin
            // keeps the string clean for temp directories and errors).
            try FileManager.default.createSymbolicLink(atPath: sub + "/dang", withDestinationPath: "../out.conf")
            #expect(PathResolver.real(sub + "/dang") == dir + "/out.conf")
        }
    }

    @Test func danglingUnderSymlinkedParentResolvesFully() throws {
        try withTempDirectory("presolve") { dir in
            let realDir = dir + "/real"
            try FileManager.default.createDirectory(atPath: realDir, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: dir + "/dirlink", withDestinationPath: realDir)
            // Foundation leaves the symlinked parent unresolved when the
            // leaf dangles (probed) — the parent must resolve regardless.
            try FileManager.default.createSymbolicLink(atPath: dir + "/dirlink/dang", withDestinationPath: "rel.conf")
            #expect(PathResolver.real(dir + "/dirlink/dang") == realDir + "/rel.conf")
        }
    }

    @Test func danglingChainFollowsToTheBottom() throws {
        try withTempDirectory("presolve") { dir in
            try FileManager.default.createSymbolicLink(atPath: dir + "/hop2", withDestinationPath: "final.txt")
            try FileManager.default.createSymbolicLink(atPath: dir + "/hop1", withDestinationPath: "hop2")
            #expect(PathResolver.real(dir + "/hop1") == dir + "/final.txt")
        }
    }

    @Test func selfLoopTerminates() throws {
        try withTempDirectory("presolve") { dir in
            // The completion of this test IS the assertion: the resolver
            // is bounded (the kernel's own ELOOP discipline), no spin.
            try FileManager.default.createSymbolicLink(atPath: dir + "/loop", withDestinationPath: dir + "/loop")
            let resolved = PathResolver.real(dir + "/loop")
            #expect(!resolved.isEmpty)
        }
    }

    @Test func missingPlainPathStaysItself() throws {
        try withTempDirectory("presolve") { dir in
            let missing = dir + "/no-such-file"
            #expect(PathResolver.real(missing) == missing)
        }
    }

    @Test func emptyPathDenotesNothingAndIsNeverADirectory() {
        // The untitled sentinel: URL(fileURLWithPath: "") yields the
        // CURRENT DIRECTORY (probed) — a directory! — so `real` must
        // keep the empty path empty, or the [No Name] flow would see a
        // directory where nothing is meant.
        #expect(PathResolver.real("") == "")
        #expect(!PathResolver.isDirectory(""))
    }

    @Test func isDirectoryReadsThePathTheWayAnOpenWould() throws {
        try withTempDirectory("presolve") { dir in
            let file = dir + "/file.txt"
            writeFile(file, "x")
            try FileManager.default.createDirectory(atPath: dir + "/sub", withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: dir + "/link", withDestinationPath: dir + "/sub")
            #expect(PathResolver.isDirectory(dir))
            #expect(PathResolver.isDirectory(dir + "/sub"))
            #expect(PathResolver.isDirectory(dir + "/link"), "a symlink to a directory is a directory")
            #expect(!PathResolver.isDirectory(file))
            #expect(!PathResolver.isDirectory(dir + "/no-such"))
            // Pins that `real` is in the loop: a raw `~/` IS expanded — to
            // the REAL uid's passwd home (probed; a bare `~` is not
            // expanded at all, it becomes `<cwd>/~`). Production callers
            // never rely on either: they expand through the session home
            // FIRST (UserHome.expandTilde), which is why that rule exists.
            #expect(PathResolver.isDirectory("~/"))
        }
    }

    // MARK: - Identity (normalize)

    /// The identity of a new file is the one it keeps once the file
    /// exists. On a Mac Foundation spells an existing file under
    /// `/private/tmp` as `/tmp/…` and leaves the same path before it is
    /// written as is — `normalize` resolves through the nearest existing
    /// ancestor, so the spelling never flips at `:w`. On Linux Foundation
    /// resolves nothing, so the contract reads as plain stability here;
    /// the pty scenarios that failed on a Mac (the boot reveal, the newest
    /// active file, a new file saved) hold it there.
    @Test func identityOfANewFileSurvivesItsCreation() throws {
        try withTempDirectory("pnormalize") { dir in
            try FileManager.default.createDirectory(atPath: dir + "/real", withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: dir + "/link", withDestinationPath: dir + "/real")
            let fresh = dir + "/link/new.txt"
            let before = PathResolver.normalize(fresh)
            writeFile(fresh, "content")
            #expect(PathResolver.normalize(fresh) == before)
        }
    }

    @Test func identityUnderMissingDirectoriesKeepsTheTail() throws {
        try withTempDirectory("pnormalize") { dir in
            #expect(PathResolver.normalize(dir + "/no/such/new.txt") == dir + "/no/such/new.txt")
            #expect(PathResolver.normalize(dir + "/") == PathResolver.normalize(dir))
        }
    }

    @Test func identityOfARelativePathLiesUnderTheWorkingDirectory() {
        let cwd = FileManager.default.currentDirectoryPath
        #expect(PathResolver.normalize("new.txt") == PathResolver.normalize(cwd) + "/new.txt")
        #expect(PathResolver.normalize("") == "")
    }
}

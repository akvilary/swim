import Testing
import Foundation
import SwimCore

/// FileStamp — the ONE fingerprint (the editor tabs, the preview and
/// the search session all stamp through it). The load-bearing pin:
/// a symlink's stamp is its TARGET's stamp — a bare
/// `attributesOfItem` lstats the link itself (probed: the link
/// reports its own size — the destination path's byte length — not
/// the content's), so the pre-filter would compare a different
/// inode's story than the one the editor displays. Plus the shared
/// preview/search nil-policy: unstattable means changed.
struct FileStampTests {

    @Test func symlinkStampsTheTarget() throws {
        try withTempDirectory("fstamp") { dir in
            let target = dir + "/target.conf"
            _ = FileManager.default.createFile(atPath: target, contents: Data("1234567890".utf8))
            try FileManager.default.createSymbolicLink(atPath: dir + "/link", withDestinationPath: target)
            // The link's own lstat size is its destination string's
            // length (~a path), not 10 — the discriminator.
            #expect(FileStamp.of(dir + "/link")?.size == 10)
            #expect(FileStamp.of(dir + "/link") == FileStamp.of(target))
        }
    }

    @Test func missingAndDanglingStampNil() throws {
        try withTempDirectory("fstamp") { dir in
            #expect(FileStamp.of(dir + "/no-such-file") == nil)
            try FileManager.default.createSymbolicLink(atPath: dir + "/dang", withDestinationPath: dir + "/gone")
            #expect(FileStamp.of(dir + "/dang") == nil)
        }
    }

    @Test func unchangedMeansUnchanged() throws {
        try withTempDirectory("fstamp") { dir in
            let f = dir + "/file.txt"
            _ = FileManager.default.createFile(atPath: f, contents: Data("hello".utf8))
            guard let stamp = FileStamp.of(f) else {
                Issue.record("fixture must be stattable")
                return
            }
            #expect(!FileStamp.changed(onDisk: f, since: stamp))
        }
    }

    @Test func rewriteMeansChanged() throws {
        try withTempDirectory("fstamp") { dir in
            let f = dir + "/file.txt"
            _ = FileManager.default.createFile(atPath: f, contents: Data("hello".utf8))
            guard let stamp = FileStamp.of(f) else {
                Issue.record("fixture must be stattable")
                return
            }
            _ = FileManager.default.createFile(atPath: f, contents: Data("hello world, longer".utf8))
            #expect(FileStamp.changed(onDisk: f, since: stamp))
        }
    }

    @Test func deletedMeansChanged() throws {
        try withTempDirectory("fstamp") { dir in
            let f = dir + "/file.txt"
            _ = FileManager.default.createFile(atPath: f, contents: Data("hello".utf8))
            guard let stamp = FileStamp.of(f) else {
                Issue.record("fixture must be stattable")
                return
            }
            try? FileManager.default.removeItem(atPath: f)
            #expect(FileStamp.changed(onDisk: f, since: stamp))
        }
    }
}

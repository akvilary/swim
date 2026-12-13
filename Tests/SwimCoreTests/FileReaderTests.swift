import Testing
import Foundation
import SwimCore
#if canImport(Glibc)
@preconcurrency import Glibc
#else
@preconcurrency import Darwin
#endif

/// FileReader — THE one read of a file by path, and the gate in front
/// of it (`PathResolver.isRegularFile`): a regular file is read, also
/// through a symlink, and nothing else is opened. A FIFO is the case the
/// gate is for: opened, it can park the reader for good.
struct FileReaderTests {

    @Test func readsARegularFileAlsoThroughItsSymlink() throws {
        try withTempDirectory("filereader") { dir in
            let file = dir + "/file.txt"
            try "alpha\nbeta\n".write(toFile: file, atomically: true, encoding: .utf8)
            try FileManager.default.createSymbolicLink(atPath: dir + "/link", withDestinationPath: file)
            #expect(FileReader.text(at: file) == "alpha\nbeta\n")
            #expect(FileReader.text(at: dir + "/link") == "alpha\nbeta\n")
            #expect(FileReader.data(at: file) == Data("alpha\nbeta\n".utf8))
            #expect(PathResolver.isRegularFile(dir + "/link"), "a symlink to a file reads as the file")
        }
    }

    @Test func nothingButARegularFileIsRead() throws {
        try withTempDirectory("filereader") { dir in
            guard mkfifo(dir + "/pipe", 0o600) == 0 else {
                Issue.record("mkfifo failed — cannot pin the FIFO refusal")
                return
            }
            #expect(!PathResolver.isRegularFile(dir))
            #expect(!PathResolver.isRegularFile(dir + "/pipe"))
            #expect(!PathResolver.isRegularFile(dir + "/no-such"))
            #expect(!PathResolver.isRegularFile(""))
            #expect(FileReader.data(at: dir) == nil)
            // The gate is what keeps this from waiting on a writer that never comes.
            #expect(FileReader.text(at: dir + "/pipe") == nil)
            #expect(FileReader.text(at: dir + "/no-such") == nil)
        }
    }
}

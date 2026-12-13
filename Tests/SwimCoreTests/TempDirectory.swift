import Foundation

/// A private directory for one test's body, removed when the body ends —
/// by its return or by a thrown error. Every temporary path a test uses
/// lives inside one: the ordinary end of a run leaves nothing behind,
/// and a new test has no removal to remember. A run killed outright
/// still leaves its directories: nothing runs then.
///
/// This module has no asynchronous tests; `Tests/SwimTests/TestSupport.swift`
/// carries that form too — two test targets, no shared module.
///
/// `files` are written under the directory before the body starts.
func withTempDirectory<T>(_ name: String, files: [String: String] = [:],
                          _ body: (String) throws -> T) throws -> T {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("swim-\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(atPath: dir.path, withIntermediateDirectories: true)
    for (path, text) in files {
        let url = dir.appendingPathComponent(path)
        try FileManager.default.createDirectory(atPath: url.deletingLastPathComponent().path,
                                                withIntermediateDirectories: true)
        try text.write(toFile: url.path, atomically: true, encoding: .utf8)
    }
    defer { try? FileManager.default.removeItem(atPath: dir.path) }
    return try body(dir.path)
}

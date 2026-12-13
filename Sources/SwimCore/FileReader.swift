import Foundation

/// THE one read of a file by path, behind every place the editor opens
/// one: a document, a preview, a search scan's next file, a
/// repository's message file, a project's configuration. The gate comes
/// first — only a regular file is read (`PathResolver.isRegularFile`) —
/// and the bytes are then read the way they always were, memory-mapped
/// when that is safe. `FileWriter` is the other half of the pair.
public enum FileReader {

    /// The bytes of the regular file at `path`; nil for anything else —
    /// missing, unreadable, a directory, a FIFO, a device.
    public static func data(at path: String) -> Data? {
        guard PathResolver.isRegularFile(path) else { return nil }
        return try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
    }

    /// The UTF-8 text of the regular file at `path`; nil as above.
    public static func text(at path: String) -> String? {
        guard PathResolver.isRegularFile(path) else { return nil }
        return try? String(contentsOfFile: path, encoding: .utf8)
    }
}

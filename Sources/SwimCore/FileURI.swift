import Foundation

/// Document URIs for the language servers — the one spelling of an LSP
/// `textDocument.uri` and its mirror back to a path. Pure and
/// side-effect-free; tested in Tests/SwimCoreTests/FileURITests.swift.
/// The buffer layer's identity spelling (`PathResolver.normalize`) is
/// the caller's, before and after; nothing here resolves anything.
///
/// A path is PERCENT-ENCODED on its way out, as a URI must be (RFC
/// 3986): the non-ASCII of a Cyrillic name, the space, `#`, `?` and
/// `%` — `#` and `?` would otherwise cut the path short as a fragment
/// and a query, on swim's side as on the server's. An ASCII path
/// without those comes out byte for byte as before. Probed on three
/// real servers (sourcekit-lsp, pyright, clangd): a raw URI is
/// tolerated, but the server answers under its own, encoded spelling —
/// one document in two spellings — while an encoded one is taken and
/// echoed as sent.
///
/// The way back decodes whichever spelling arrives: percent-encoded
/// from any server, raw from one that echoes what a client sent.
public enum FileURI {

    /// `file://` plus the path, percent-encoded where a URI requires
    /// it; the separators stay, and so does every character a URI
    /// admits as it is.
    public static func encode(_ path: String) -> String {
        "file://" + (path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path)
    }

    /// The path of a `file://` URI, decoded; another scheme's URI and
    /// a bare path come back as they are.
    public static func decode(_ uri: String) -> String {
        guard uri.hasPrefix("file://") else { return uri }
        if let url = URL(string: uri), url.scheme == "file" {
            return url.path
        }
        return String(uri.dropFirst("file://".count))
    }
}

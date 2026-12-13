import Foundation

/// ONE executed project search's parameters — the single value that
/// rides from the query input through the scan, the per-file refresh
/// and the results plate, so those three can never disagree about
/// what was asked: the literal query text, the optional
/// file-extension filter and the case-sensitivity flag.
///
/// A plain search is `SearchSpec(query:)` — no filter, insensitive —
/// exactly the behavior the search window had before the advanced
/// wizard grew these knobs; both plain-input call sites build their
/// spec through that init so "the default search" is defined in one
/// place. Sendable: the scan and refresh closures capture it across
/// threads (the SearchResult precedent).
public struct SearchSpec: Equatable, Sendable {
    /// The literal substring to find (never a regex — a query with
    /// metacharacters stays a query).
    public var query: String
    /// Extension entries WITHOUT the leading dot, lowercased (parse
    /// normalizes whatever the user typed). Empty — no filter: every
    /// file extension matches. Entries compare case-insensitively
    /// against the file's own extension, lowercased the same way.
    public var fileExtensions: [String]
    /// Literal case-sensitive matching (true) vs the historical
    /// case-insensitive default (false).
    public var caseSensitive: Bool

    public init(query: String, fileExtensions: [String] = [], caseSensitive: Bool = false) {
        self.query = query
        self.fileExtensions = fileExtensions
        self.caseSensitive = caseSensitive
    }
}

public extension SearchSpec {
    /// The extension filter from the wizard's Extension phase: split
    /// on commas, trimmed, leading dots stripped (the prompt says
    /// "no dot" — a stray one is dropped, not fatal), lowercased
    /// (extension comparison ignores case), empties dropped,
    /// duplicates collapsed preserving first-seen order. Empty or
    /// separator-only input — an empty list, which `matches` reads
    /// as "no filter" (all extensions).
    static func parseExtensions(_ input: String) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in input.split(separator: ",") {
            var entry = raw.trimmingCharacters(in: .whitespaces).lowercased()
            while entry.hasPrefix(".") { entry.removeFirst() }
            if entry.isEmpty { continue }
            if seen.insert(entry).inserted { result.append(entry) }
        }
        return result
    }
}

/// The pure matcher behind the project search: a spec's query over
/// one file's content → flat `[SearchResult]` — the LITERAL
/// substring, the FIRST match per line (one result per line — the
/// historical semantics; a line with several matches yields its
/// first), case per the spec's flag. Extracted from the window so
/// the scan and the per-file refresh share ONE matching
/// implementation (the case flag cannot drift between the path that
/// found a file's matches and the path that re-reads it). Pure and
/// side-effect-free so it is unit-testable in isolation
/// (Tests/SwimCoreTests/SearchScanTests.swift).
public enum SearchScan {
    public static func matches(content: String, filePath: String, spec: SearchSpec) -> [SearchResult] {
        var results: [SearchResult] = []
        let lines = content.components(separatedBy: "\n")
        for (idx, line) in lines.enumerated() {
            if let range = line.range(of: spec.query, options: spec.caseSensitive ? [] : .caseInsensitive) {
                results.append(SearchResult(
                    filePath: filePath, lineNumber: idx + 1, lineContent: line,
                    matchStart: line.distance(from: line.startIndex, to: range.lowerBound),
                    matchLength: line.distance(from: range.lowerBound, to: range.upperBound)
                ))
            }
        }
        return results
    }

    /// ONE implementation of "read the file, match the spec, fingerprint
    /// the read" — the project scan and the per-file refresh share it, so
    /// the spec's parameters (query, case) cannot drift between the path
    /// that found a file's matches and the path that re-reads it. Nil —
    /// unreadable or deleted; the two callers own what that means (the
    /// scan skips silently, the refresh drops the file's old results and
    /// fingerprint). Pure file work, here rather than on the results
    /// window: it runs on the scan task, never on the main actor.
    public static func readAndMatch(path: String, spec: SearchSpec) -> (matches: [SearchResult], fingerprint: FileStamp)? {
        guard let data = FileReader.data(at: path),
              let content = String(data: data, encoding: .utf8) else { return nil }
        let matches = matches(content: content, filePath: path, spec: spec)
        // Readable but unstattable (deleted between the two calls):
        // a synthetic now-stamp — the next freshness check sees it
        // changed and re-reads; the old code's (data.count, Date())
        // fallback, one shape.
        let stamp = FileStamp.of(path)
            ?? FileStamp(mtime: Date().timeIntervalSince1970, size: data.count)
        return (matches, stamp)
    }
}

import Testing
import SwimCore

/// The pure matcher behind the project search plus the wizard's
/// extension-answer parser (the consumer is SearchResultsWindow: the
/// scan and the per-file refresh share ONE read-and-match helper
/// built on these — the case flag cannot drift between the path that
/// found a file's matches and the path that re-reads it). Pins:
/// literal (never regex) matching, case per the flag, the FIRST
/// match per line (one result per line — the historical semantics),
/// the match span's offsets, and the lenient extension grammar.
struct SearchScanTests {

    private func match(
        _ content: String, query: String, caseSensitive: Bool = false
    ) -> [SearchResult] {
        SearchScan.matches(
            content: content, filePath: "/repo/a.swift",
            spec: SearchSpec(query: query, caseSensitive: caseSensitive))
    }

    // MARK: - Matching

    @Test func insensitiveMatchesEitherCase() {
        let rs = match("Foo foo FOO\nbar\n", query: "foo")
        #expect(rs.count == 1)
        #expect(rs[0].lineNumber == 1)
        #expect(rs[0].matchStart == 0)   // "Foo" — the first case-variant
        #expect(rs[0].matchLength == 3)
        #expect(rs[0].lineContent == "Foo foo FOO")
        #expect(rs[0].filePath == "/repo/a.swift")
    }

    @Test func sensitiveMatchesOnlyExactCase() {
        let rs = match("Foo foo FOO\n", query: "foo", caseSensitive: true)
        #expect(rs.count == 1)
        #expect(rs[0].matchStart == 4)   // the first EXACT occurrence
        #expect(rs[0].matchLength == 3)
    }

    @Test func sensitiveFindsNothingWhenCaseDiffers() {
        #expect(match("FOO\n", query: "foo", caseSensitive: true).isEmpty)
    }

    @Test func firstMatchPerLineOnly() {
        // One result per line — the historical semantics: a line with
        // several matches yields its first.
        let rs = match("foo and foo again\nnothing\nfoo end", query: "foo")
        #expect(rs.map { $0.lineNumber } == [1, 3])
        #expect(rs[0].matchStart == 0)
        #expect(rs[1].matchStart == 0)
    }

    @Test func literalNeverRegex() {
        // range(of:) is literal by default — a query with regex
        // metacharacters stays a query.
        #expect(match("xa[x x\n", query: "a[").count == 1)
        #expect(match("foo bar\n", query: "f.o").isEmpty)
    }

    @Test func emptyQueryMatchesNothing() {
        #expect(match("anything\n", query: "").isEmpty)
    }

    // MARK: - Extension parsing

    @Test func parseExtensionsPlainList() {
        #expect(SearchSpec.parseExtensions("swift,md") == ["swift", "md"])
    }

    @Test func parseExtensionsTrimsStripsDotsLowercases() {
        #expect(SearchSpec.parseExtensions(".Swift , MD,") == ["swift", "md"])
        #expect(SearchSpec.parseExtensions("..rs") == ["rs"])
    }

    @Test func parseExtensionsEmptyMeansNoFilter() {
        #expect(SearchSpec.parseExtensions("") == [])
        #expect(SearchSpec.parseExtensions(" , , ") == [])
    }

    @Test func parseExtensionsCollapsesDuplicatesInOrder() {
        #expect(SearchSpec.parseExtensions("swift,md,swift") == ["swift", "md"])
    }

    // MARK: - The plain-search default

    @Test func defaultSpecIsThePlainSearch() {
        // The single home of "a plain search" — both plain-input call
        // sites build their spec through this init.
        let spec = SearchSpec(query: "foo")
        #expect(spec.fileExtensions == [])
        #expect(!spec.caseSensitive)
        #expect(spec == SearchSpec(query: "foo", fileExtensions: [], caseSensitive: false))
    }
}

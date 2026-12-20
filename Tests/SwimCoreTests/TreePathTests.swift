import Testing
@testable import SwimCore

/// Fixtures for the tree's string path-key conventions — the one home
/// of join/normalize/descendant/remainder/subpath, every one computed
/// by Swift System's `FilePath`. The edge cases here are load-bearing:
/// the `/a` vs `/ab` sibling prefix (purge below a directory must never
/// sweep a same-named sibling), the filesystem root, and the
/// check-vs-cut coherence of `remainder`.
struct TreePathTests {

    /// The join never doubles the slash — at the fs root, on a parent
    /// that already ends with one, or in the ordinary case.
    @Test func joinNeverDoublesSlash() {
        #expect(TreePath.join("/repo", "src") == "/repo/src")
        #expect(TreePath.join("/", "a") == "/a")
        #expect(TreePath.join("/repo/", "src") == "/repo/src")
    }

    /// A chain base: trailing slashes collapse, the fs root survives,
    /// the empty string passes through.
    @Test func normalizedRootTrimsTrailingSlashes() {
        #expect(TreePath.normalizedRoot("/repo/") == "/repo")
        #expect(TreePath.normalizedRoot("/repo//") == "/repo")
        #expect(TreePath.normalizedRoot("/") == "/")
        #expect(TreePath.normalizedRoot("") == "")
        #expect(TreePath.normalizedRoot("/repo") == "/repo")
    }

    /// Strictly below: equality never matches, a sibling sharing a
    /// name prefix never matches, a trailing slash on the parent is
    /// tolerated, and the fs-root edge is correct both ways.
    @Test func descendantIsStrictAndPrefixWise() {
        #expect(TreePath.isDescendant("/repo/a", of: "/repo"))
        #expect(!TreePath.isDescendant("/repo", of: "/repo"))          // equality
        #expect(!TreePath.isDescendant("/repo/ab", of: "/repo/a"))     // sibling name prefix
        #expect(TreePath.isDescendant("/repo/a", of: "/repo/"))        // trailing slash tolerated
        #expect(TreePath.isDescendant("/a/b", of: "/"))                // fs root: strictly below
        #expect(TreePath.isDescendant("/a", of: "/"))
        #expect(!TreePath.isDescendant("/", of: "/"))                   // fs root: not below itself
        #expect(!TreePath.isDescendant("/elsewhere/x", of: "/repo"))
    }

    /// The check, the cut and the split agree — including the fs root
    /// (cut is ONE character there; the old check+dropFirst pair
    /// cancelled itself out into a different branch instead).
    @Test func remainderCutsCoherently() {
        #expect(TreePath.remainder(of: "/repo/Sources/a.swift", under: "/repo") == ["Sources", "a.swift"])
        #expect(TreePath.remainder(of: "/repo/a", under: "/repo/") == ["a"])
        #expect(TreePath.remainder(of: "/a/b/c.swift", under: "/") == ["a", "b", "c.swift"])
        #expect(TreePath.remainder(of: "/repo", under: "/repo") == nil)
        #expect(TreePath.remainder(of: "/elsewhere/x", under: "/repo") == nil)
        // Exotic names survive as components — only "/" splits.
        #expect(TreePath.remainder(of: "/repo/документы/заметки гайд.md", under: "/repo")
                == ["документы", "заметки гайд.md"])
    }

    /// The remainder as a path — what git and the tree hand each other:
    /// an entry's path below the tree's root, a file's below the
    /// repository's. Strictly below, nil outside; relative paths (git's
    /// are) work the same way.
    @Test func subpathIsTheRemainderAsAPath() {
        #expect(TreePath.subpath(of: "/repo/Sources/a.swift", under: "/repo") == "Sources/a.swift")
        #expect(TreePath.subpath(of: "/repo/a", under: "/repo/") == "a")
        #expect(TreePath.subpath(of: "/a/b/c.swift", under: "/") == "a/b/c.swift")
        #expect(TreePath.subpath(of: "/repo", under: "/repo") == nil, "equality is not below")
        #expect(TreePath.subpath(of: "/repo/ab", under: "/repo/a") == nil, "a sibling sharing a name prefix")
        #expect(TreePath.subpath(of: "/elsewhere/x", under: "/repo") == nil)
        #expect(TreePath.subpath(of: "sub/x/a.txt", under: "sub") == "x/a.txt")
        #expect(TreePath.subpath(of: "/repo/документы/заметки гайд.md", under: "/repo") == "документы/заметки гайд.md")
    }

    /// The edges `FilePath` decides, pinned so that they are a choice:
    /// a trailing slash is no descendant of the same path, an empty
    /// parent is nobody's, redundant separators collapse.
    @Test func theEdgesFilePathDecides() {
        #expect(!TreePath.isDescendant("/repo/", of: "/repo"))
        #expect(TreePath.remainder(of: "/repo/", under: "/repo") == nil)
        #expect(!TreePath.isDescendant("/a", of: ""))
        #expect(TreePath.remainder(of: "/a", under: "") == nil)
        #expect(TreePath.join("", "x") == "x")
        #expect(TreePath.isDescendant("/repo//a", of: "/repo/"))
        #expect(TreePath.subpath(of: "/repo//a", under: "/repo/") == "a")
    }

    /// `remainder` is the rule and the other two derive from it. A
    /// longer parent is never a prefix — a naive `zip` would let it
    /// pass — and an absolute path is below no relative parent.
    @Test func remainderIsTheRule() {
        #expect(!TreePath.isDescendant("/repo/a", of: "/repo/a/b/c"))
        #expect(TreePath.remainder(of: "/repo/a", under: "/repo/a/b/c") == nil)
        #expect(TreePath.subpath(of: "/repo/a", under: "/repo/a/b/c") == nil)
        #expect(!TreePath.isDescendant("/sub/x", of: "sub"))
        #expect(TreePath.remainder(of: "/sub/x", under: "sub") == nil)
        #expect(!TreePath.isDescendant("sub/x", of: "/sub"))
    }

    /// Two spellings of one name — `ó` precomposed (NFC) and as `o`
    /// plus the combining acute (NFD) — are one path: the model keys
    /// by `String`, whose equality is canonical, and the tree's rule
    /// is too, though `FilePath` alone would call them different.
    @Test func twoSpellingsOfOneNameAreOnePath() {
        let nfc = "/rep\u{00F3}", nfd = "/repo\u{0301}"
        #expect(TreePath.isDescendant(nfc + "/a", of: nfd))
        #expect(TreePath.remainder(of: nfd + "/s/d/f", under: nfc) == ["s", "d", "f"])
        #expect(TreePath.subpath(of: nfc + "/a", under: nfd) == "a")
        #expect(!TreePath.isDescendant(nfc, of: nfd), "the same path in the other spelling is not below itself")
        #expect(!TreePath.isDescendant(nfc, of: nfd + "/b/c"))
    }
}

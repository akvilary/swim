import Testing
import Foundation
import SwimCore

/// GitOutput — the one reading of git's standard error, shared by every
/// window that reports a failed command.
struct GitOutputTests {

    @Test func theFirstLineWithTextIsTheVerdict() {
        #expect(GitOutput.firstLine(ofStderr:
            "fatal: not a git repository (or any of the parent directories): .git\n")
            == "not a git repository (or any of the parent directories): .git")
        #expect(GitOutput.firstLine(ofStderr: "error: refname refs/heads/-x invalid\nmore\n")
            == "refname refs/heads/-x invalid")
        #expect(GitOutput.firstLine(ofStderr: "  plain text  \nnext") == "plain text")
        // Lines without text are not the verdict.
        #expect(GitOutput.firstLine(ofStderr: "\n\nlater") == "later")
    }

    /// Empty for the caller's own words: it knows which command it asked
    /// for, this reading does not.
    @Test func nothingToReadIsAnEmptyVerdict() {
        #expect(GitOutput.firstLine(ofStderr: "") == "")
        #expect(GitOutput.firstLine(ofStderr: "\n") == "")
        #expect(GitOutput.firstLine(ofStderr: "fatal: \n") == "")
    }
}

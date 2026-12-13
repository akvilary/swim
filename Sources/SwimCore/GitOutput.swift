import Foundation

/// What git says on its standard error, made readable — one reading of
/// it for every window that reports a failed command.
public enum GitOutput {

    /// The first line of a command's standard error, as git's own
    /// verdict: the first line that has text, without the
    /// `fatal: ` / `error: ` decoration git puts in front of it, trimmed.
    /// Empty when nothing is left — the caller supplies its own words
    /// for that case (it knows which command it asked for).
    public static func firstLine(ofStderr stderr: String) -> String {
        guard let line = stderr.split(separator: "\n").first.map(String.init) else { return "" }
        return line
            .replacingOccurrences(of: "fatal: ", with: "")
            .replacingOccurrences(of: "error: ", with: "")
            .trimmingCharacters(in: .whitespaces)
    }
}

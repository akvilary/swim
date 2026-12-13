import Foundation
import Subprocess
import SwimCore

/// One-shot commands: git, `/bin/sh -c`. Everything runs to completion and
/// comes back whole — there is no synchronous form, and none is wanted: a
/// caller awaits (the main actor stays free) or runs inside a window's
/// action or a background task.
enum Shell {
    struct Result: Sendable {
        let stdout: String
        let stderr: String
        let exitCode: Int32
        var combined: String { stdout + stderr }
    }

    /// The most one command's output may hold, per stream. Far above
    /// anything a window shows — the terminal keeps 10 000 lines, a diff
    /// or the status of a large repository is a few MiB — and it keeps a
    /// runaway tool bounded. It has a second job: the process library
    /// reserves the ceiling's worth of address space when it starts
    /// collecting a stream, so every running child holds twice this much
    /// of virtual memory. A boot with a dozen children in flight reserves
    /// 64 MiB each here, against 512 MiB at the former 256 MiB.
    static let maximumOutputBytes = 32 * 1024 * 1024

    /// What a caller reads where a command's output went over `limit` —
    /// the app-wide ceiling, unless the caller named a narrower one.
    static func outputLimitExceeded(_ limit: Int = maximumOutputBytes) -> String {
        limit % 1_048_576 == 0
            ? "output exceeded \(limit / 1_048_576) MiB"
            : "output exceeded \(limit) bytes"
    }

    /// The ceiling's sentence when `error` is the library's "output over
    /// the limit" — nil for every other error.
    static func outputLimitMessage(for error: Error, limit: Int = maximumOutputBytes) -> String? {
        (error as? SubprocessError)?.code == .outputLimitExceeded ? outputLimitExceeded(limit) : nil
    }

    /// Runs a command to completion: its output, and its exit code — or -1
    /// when it could not be launched at all (the executable is missing, the
    /// working directory does not exist) or its output went over its
    /// ceiling (the reason is the standard error then). The ceiling is
    /// `maximumOutputBytes`; `limit` narrows it for a single call — the
    /// tests reach it in kilobytes. The child gets the app's locale
    /// (AppLocale), no input beyond `stdin`, and a process group of its
    /// own.
    @concurrent
    static func run(executable: String, args: [String] = [], workDir: String? = nil,
                    stdin: String? = nil, limit: Int = maximumOutputBytes) async -> Result {
        do {
            let result = try await Subprocess.run(
                .at(executable),
                arguments: Arguments(args),
                environment: .swim(),
                workingDirectory: workDir?.asFilePath,
                platformOptions: .swim,
                // An empty input is a closed pipe — end of input, as no
                // input at all: one call for both shapes.
                input: .array(stdin.map { Array($0.utf8) } ?? []),
                output: .bytes(limit: limit),
                error: .bytes(limit: limit)
            )
            return Result(
                stdout: String(decoding: result.standardOutput, as: UTF8.self),
                stderr: String(decoding: result.standardError, as: UTF8.self),
                exitCode: ChildProcess.exitCode(of: result.terminationStatus)
            )
        } catch {
            // A runaway tool — output over the ceiling: the library keeps
            // nothing of what it collected past it, so there is no output
            // to bring back; the reason stands in its place, said as what
            // it is. Anything else is a launch failure: -1 says so and
            // the standard error stays empty (`ShellTests` pins both).
            if let message = Self.outputLimitMessage(for: error, limit: limit) {
                return Result(stdout: "", stderr: message, exitCode: -1)
            }
            return Result(stdout: "", stderr: "", exitCode: -1)
        }
    }
}

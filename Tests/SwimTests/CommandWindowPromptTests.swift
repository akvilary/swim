import Testing
import Foundation
@testable import Swim

/// A credential prompt that arrives while the user is typing a `:` command
/// in this very window waits behind that command: Enter executes the
/// command (its text is not the prompt's answer) and the prompt takes the
/// line right after; Esc leaves the command and kills nothing. A `/bin/sh`
/// script asks the way the askpass helper does.
@MainActor
@Suite struct CommandWindowPromptTests {
    init() {
        // May write into the credential FIFO (GlibcOrDarwin.ignoreSIGPIPE).
        GlibcOrDarwin.ignoreSIGPIPE()
    }


    private static let asks = "printf 'Password for https://example.invalid: \\n' >&2; "
        + "IFS= read -r ans < \"$SWIM_CRED_FIFO\" || exit 9; printf 'got:%s\\n' \"$ans\""

    private func askingWindow() throws -> (CommandWindow, StubDelegate) {
        try #require(FileManager.default.isExecutableFile(atPath: "/bin/sh"))
        let stub = StubDelegate()
        let window = CommandWindow()
        window.delegate = stub
        window.visible = true
        window.resize(x: 0, y: 0, width: 80, height: 12)   // wide enough for the whole LOGIN / PASSWORD
        window.executable = "/bin/sh"
        window.runCommand("test", args: ["-c", Self.asks])
        return (window, stub)
    }

    /// The window as the user has it when a prompt lands behind their own
    /// command line: typing a command, the run asking for a credential.
    private func typingWithPromptBehind() async throws -> (CommandWindow, StubDelegate) {
        let (window, stub) = try askingWindow()
        window.enterCommandMode()                       // the user starts a `:` command
        await eventually { window.session?.prompt != nil }
        return (window, stub)
    }

    @Test func enterExecutesTheUsersCommandAndThePromptTakesTheLineAfter() async throws {
        let (window, stub) = try await typingWithPromptBehind()
        defer { window.session?.cancel() }
        // Deferred: the command line is still the user's own.
        #expect(window.mode == .command)
        #expect(window.commandModeLabel() == nil, "the prompt took the line from under the typed command")

        _ = window.handleCommandModeKey(.char("q"))
        _ = window.handleCommandModeKey(.enter)

        #expect(stub.editorCommands == [.quit(force: false)], "Enter did not execute the typed command")
        #expect(window.session?.isAwaitingInput == true, "the typed command went out as the credential")
        #expect(window.mode == .command)
        #expect(window.commandModeLabel() == "PASSWORD", "the prompt did not take the line after the command")
    }

    @Test func escapeOnTheUsersCommandKeepsTheRunAndHandsTheLineToThePrompt() async throws {
        let (window, stub) = try await typingWithPromptBehind()
        defer { window.session?.cancel() }

        _ = window.handleCommandModeKey(.escape)

        #expect(stub.editorCommands.isEmpty)
        #expect(window.session?.cancelled == false, "Esc on the user's own command killed the run")
        #expect(window.isRunning)
        #expect(window.mode == .command)
        #expect(window.commandModeLabel() == "PASSWORD", "the prompt did not take the line")
    }

    /// The prompt on the line is the other case, unchanged: Esc there is
    /// the deliberate cancel of the whole operation.
    @Test func escapeOnThePromptItselfCancelsTheRun() async throws {
        let (window, _) = try askingWindow()
        defer { window.session?.cancel() }
        await eventually { window.commandModeLabel() == "PASSWORD" }

        _ = window.handleCommandModeKey(.escape)

        #expect(window.mode != .command)
        await eventually { !window.isRunning }
    }
}

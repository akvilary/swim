import Testing
import Foundation
@testable import Swim

/// `Key.parse` — the byte-level key reader, driven through a pipe: the same
/// code that reads the terminal, with the terminal's fd swapped for one the
/// test writes into. Covers the wire forms the editor relies on, the two
/// time-dependent decisions (a lone Escape; a sequence completed later) and
/// the end of input.
struct KeyParseTests {

    /// Reads ONE key from a fresh pipe carrying `bytes`, with the write end
    /// closed first (the parser then sees end of input) unless
    /// `inputStaysOpen`. Returns the key and how long the read took.
    private func key(from bytes: [UInt8], inputStaysOpen: Bool = false) -> (key: Key?, nanoseconds: UInt64) {
        let pipe = TestPipe()
        pipe.send(bytes)
        if !inputStaysOpen { pipe.closeWrite() }
        let start = DispatchTime.now().uptimeNanoseconds
        let key = Key.parse(from: pipe.read)
        return (key, DispatchTime.now().uptimeNanoseconds - start)
    }

    private func key(from text: String) -> Key? {
        key(from: Array(text.utf8)).key
    }

    @Test func singleBytes() {
        #expect(key(from: "a") == .char("a"))
        #expect(key(from: "\r") == .enter)
        #expect(key(from: "\u{7f}") == .backspace)
        #expect(key(from: "\t") == .tab)
        #expect(key(from: "\u{01}") == .ctrl("a"))
        #expect(key(from: "\u{1a}") == .ctrl("z"))
    }

    /// Keys in one stream come out one after another, none lost.
    @Test func keysInAStreamComeOutOneByOne() {
        let pipe = TestPipe()
        pipe.send("ab\r")
        pipe.closeWrite()
        #expect(Key.parse(from: pipe.read) == .char("a"))
        #expect(Key.parse(from: pipe.read) == .char("b"))
        #expect(Key.parse(from: pipe.read) == .enter)
        #expect(Key.parse(from: pipe.read) == nil, "the stream is exhausted")
    }

    @Test func escapeSequences() {
        #expect(key(from: "\u{1b}[A") == .up)
        #expect(key(from: "\u{1b}[B") == .down)
        #expect(key(from: "\u{1b}[1;5C") == .ctrlRight)
        #expect(key(from: "\u{1b}[1;2D") == .shiftLeft)
        #expect(key(from: "\u{1b}[H") == .home)
        #expect(key(from: "\u{1b}OH") == .home)
        #expect(key(from: "\u{1b}OP") == .f(1))
        #expect(key(from: "\u{1b}[I") == .focusGained)
        #expect(key(from: "\u{1b}[O") == .focusLost)
    }

    /// A sequence the vocabulary does not know comes back whole, as data —
    /// it never fires a key.
    @Test func unknownSequenceIsUnknown() {
        #expect(key(from: "\u{1b}[?1;2c") == .unknown("\u{1b}[?1;2c"))   // a device report
    }

    /// A lone Escape is decided by a short wait for a following byte: with
    /// the input kept open and silent, the parser must return an Escape
    /// once that window closes — not before, and not by hanging.
    @Test func loneEscapeIsDecidedByTheWait() {
        let result = key(from: [0x1b], inputStaysOpen: true)
        #expect(result.key == .escape)
        let elapsed = Double(result.nanoseconds) / 1_000_000
        #expect(elapsed >= 3, "the decision waits for the window")
        #expect(elapsed < 1000, "and does not hang")
    }

    /// The second half of a sequence arriving later: the parser waits for
    /// it rather than reporting a broken key.
    @Test func sequenceCompletedLaterStillReadsAsOneKey() async {
        let pipe = TestPipe()
        pipe.send("\u{1b}[")
        let read = pipe.read
        let writeEnd = pipe.write
        let parsed: Key = await withCheckedContinuation { continuation in
            Thread {
                continuation.resume(returning: Key.parse(from: read) ?? .char("?"))
            }.start()
            Thread {
                Thread.sleep(forTimeInterval: 0.03)
                let tail = Array("C".utf8)
                tail.withUnsafeBufferPointer { _ = GlibcOrDarwin.write(writeEnd, $0.baseAddress, tail.count) }
            }.start()
        }
        #expect(parsed == .right)
    }

    @Test func bracketedPasteIsOneKeyWithNormalizedNewlines() {
        #expect(key(from: "\u{1b}[200~line one\r\nline two\u{1b}[201~") == .paste("line one\nline two"))
    }

    @Test func multiByteCharacters() {
        #expect(key(from: "é") == .char("é"))
        #expect(key(from: "中") == .char("中"))
    }

    /// Nil means the input is over and nothing else: the reader ends the
    /// stream on it and the editor leaves. A byte with no meaning is no
    /// key (`.unknown`, ignored) and must not read as that.
    @Test func nilIsTheEndOfInputAndNothingElse() {
        #expect(key(from: []).key == nil)
        #expect(key(from: [0xFF]).key == .unknown("\u{FF}"), "a byte with no meaning is not a key")
        #expect(key(from: [0x00]).key == .unknown("\u{00}"), "Ctrl+Space is not the end of the input")
        #expect(key(from: [0x1D]).key == .unknown("\u{1D}"), "Ctrl+] neither")
        #expect(key(from: [0xC3, 0x28]).key == .unknown("\u{FFFD}("), "an undecodable pair")
    }
}

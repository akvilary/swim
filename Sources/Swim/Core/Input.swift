import SwimCore

enum Key: Equatable {
    case char(Character)
    case escape
    case enter
    case backspace
    case delete
    case tab
    case up
    case down
    case left
    case right
    case home
    case end
    case pageUp
    case pageDown
    case ctrl(Character)
    case ctrlShift(Character)
    case ctrlUp
    case ctrlDown
    case ctrlLeft
    case ctrlRight
    case shiftLeft
    case shiftRight
    case f(Int)
    case shiftTab
    case insert
    /// Terminal focus events (xterm focus reporting, mode 1004): CSI I /
    /// CSI O arrive asynchronously whenever the OS window's focus changes.
    /// Not keys in the vim-grammar sense — Application intercepts them
    /// before window routing, so pending sequences and status messages
    /// stay untouched.
    case focusGained
    case focusLost
    /// Text delivered as one chunk by bracketed paste mode — the
    /// payload between ESC[200~ and ESC[201~. Newlines are already
    /// normalized to "\n".
    case paste(String)
    case unknown(String)

    /// Reads one key from `input` (the terminal by default). Blocking for
    /// the bytes of a sequence; nil — nothing readable (end of input).
    static func parse(from input: Int32 = TerminalInput.standardInput) -> Key? {
        guard let b = TerminalInput.readByte(input) else { return nil }

        if b == 27 {
            if TerminalInput.availability(input, timeoutMs: TerminalInput.escapeDecisionMs) != .readable {
                return .escape
            }
            guard let b2 = TerminalInput.readByte(input) else { return .escape }

            if b2 == 91 {
                // '[' — CSI sequence: scan parameter bytes (0x30–0x3F) up
                // to a final byte (0x40–0x7E), then dispatch on the
                // (params, final) pair — see csiKey(params:final:).
                var params = ""
                var finalByte: UInt8? = nil
                while let byte = TerminalInput.readByte(input) {
                    if byte >= 0x30 && byte <= 0x3F {
                        params.append(Character(UnicodeScalar(byte)))
                    } else if byte >= 0x20 && byte <= 0x2F {
                        continue // intermediate bytes — ignored
                    } else {
                        finalByte = byte
                        break
                    }
                }
                guard let fin = finalByte else {
                    return .unknown("\u{1b}[" + params)
                }
                if params == "200", fin == 126 {
                    return Self.readBracketedPaste(from: input)
                }
                if let key = Self.csiKey(params: params, final: fin) {
                    return key
                }
                return .unknown("\u{1b}[\(params)\(String(UnicodeScalar(fin)))")
            } else if b2 == 79 {
                guard let b3 = TerminalInput.readByte(input) else { return .unknown("\u{1b}O") }
                switch b3 {
                case 65: return .up
                case 66: return .down
                case 67: return .right
                case 68: return .left
                case 72: return .home
                case 70: return .end
                case 80: return .f(1)
                case 81: return .f(2)
                case 82: return .f(3)
                case 83: return .f(4)
                default: return .unknown("\u{1b}O\(String(UnicodeScalar(b3)))")
                }
            }
            return .unknown("\u{1b}\(String(UnicodeScalar(b2)))")
        }

        if b == 13 { return .enter }
        if b == 127 { return .backspace }
        // 0x08 is Ctrl+H in modern terminals (Backspace sends 127);
        // it falls through to the C0 branch below and becomes .ctrl("h")
        if b == 9 { return .tab }
        if b == 4 { return .ctrl("d") }

        if b >= 1 && b <= 26 {
            return .ctrl(Character(UnicodeScalar(UInt8(b + 96))))
        }

        if b >= 32 && b <= 126 {
            return .char(Character(UnicodeScalar(b)))
        }

        if b >= 194 && b <= 244 {
            var bytes = [b]
            let cont: Int
            if b < 224 { cont = 1 }
            else if b < 240 { cont = 2 }
            else { cont = 3 }
            for _ in 0..<cont {
                if let next = TerminalInput.readByte(input) { bytes.append(next) }
                else { break }
            }
            if let str = String(bytes: bytes, encoding: .utf8), let c = str.first {
                return .char(c)
            }
            // A lead byte whose text does not decode: no key — and
            // not the end of the input either.
            return .unknown(String(decoding: bytes, as: UTF8.self))
        }

        // Every other byte (NUL, Ctrl+\, Ctrl+], C1 controls, an invalid
        // lead): no key. Nil is reserved for the end of the input alone:
        // the reader ends the stream on it, and the editor leaves on that.
        return .unknown(String(UnicodeScalar(b)))
    }

    /// Reads a bracketed-paste payload — everything up to the ESC[201~
    /// end marker — with the incremental marker matching and newline
    /// normalization living in SwimCore.BracketedPaste (tested there).
    private static func readBracketedPaste(from input: Int32) -> Key {
        var scanner = BracketedPaste.Scanner()
        while let b = TerminalInput.readByte(input) {
            if case .done(let text) = scanner.feed(b) {
                return .paste(text)
            }
        }
        // EOF mid-paste (malformed stream): keep what arrived.
        return .paste(scanner.partialText)
    }

    /// Maps a scanned CSI sequence — the parameter string between `ESC [`
    /// and the final byte — to a key. Covers the encodings mainstream
    /// terminals actually send: plain arrows and tilde codes, rxvt-style
    /// and xterm-style modified arrows, and the TWO key-with-modifiers
    /// forms `CSIKey` owns (CSI u — the WezTerm/iTerm2/foot family; the
    /// xterm 27-form — stock xterm under modifyOtherKeys level 2, where
    /// even Shift+Tab arrives as `27;2;9~` and every Ctrl+letter as
    /// `27;5;code~`). The strict `CSIKey` parsers nil out everything
    /// undocumented — kitty's ':' dialects included — so an unknown
    /// sequence never fires a key.
    static func csiKey(params: String, final: UInt8) -> Key? {
        switch final {
        case 65, 66, 67, 68: // A B C D — arrows
            let ctrl = params == "1;5" || params == "5" || params == ";5"
            let shift = params == "1;2" || params == "2" || params == ";2"
            switch final {
            case 65: return ctrl ? .ctrlUp : .up
            case 66: return ctrl ? .ctrlDown : .down
            case 67: return ctrl ? .ctrlRight : (shift ? .shiftRight : .right)
            default: return ctrl ? .ctrlLeft : (shift ? .shiftLeft : .left)
            }
        case 72: return .home
        case 70: return .end
        case 90: return .shiftTab
        case 73: return params.isEmpty ? .focusGained : nil // 'I' — focus in (mode 1004)
        case 79: return params.isEmpty ? .focusLost : nil   // 'O' — focus out
        case 117: // 'u' — CSI u
            if let key = CSIKey(csiU: params) {
                return Self.modifiedKeyMapping(key)
            }
            return nil
        case 126: // '~'
            if let key = CSIKey(modifiedTilde: params) {
                return Self.modifiedKeyMapping(key)
            }
            switch params {
            case "1": return .home
            case "2": return .insert
            case "3": return .delete
            case "4": return .end
            case "5": return .pageUp
            case "6": return .pageDown
            case "20": return .f(9)
            case "21": return .f(10)
            case "23": return .f(11)
            case "24": return .f(12)
            default: return nil
            }
        default:
            return nil
        }
    }

    /// One parsed key-with-modifiers payload (either wire form) to the
    /// Key grammar — the single mapping both CSI forms funnel through,
    /// so the two terminal families cannot drift apart. xterm's level 2
    /// re-encodes EVERY modified key, so the ctrl branch below carries
    /// all the global Ctrl bindings once the protocol is on; the bare
    /// specials are the CSI-u family's quirks (xterm keeps their legacy
    /// bytes at level 2 — level 3, never requested, is what re-encodes
    /// unmodified keys); shift-only variants normalize to their base
    /// keys exactly as legacy encodings do (Shift+Tab keeps its own Key
    /// — legacy CSI Z). Anything outside the app's grammar — alt/meta
    /// combos, non-letters — nil: the key never fires rather than
    /// firing wrong.
    private static func modifiedKeyMapping(_ key: CSIKey) -> Key? {
        if !key.ctrl && !key.alt && !key.shift && !key.meta {
            switch key.codepoint {
            case 9: return .tab
            case 13: return .enter
            case 27: return .escape
            case 127: return .backspace
            default: return nil
            }
        }
        if key.shift && !key.ctrl && !key.alt && !key.meta {
            switch key.codepoint {
            case 9: return .shiftTab
            case 13: return .enter
            case 27: return .escape
            case 127: return .backspace
            default:
                // A re-encoded Shift+printable. WezTerm's level 2 re-encodes
                // every MODIFIED key, but its shift strip is ASCII-only — a
                // Shift+non-ASCII letter keeps the bit and rides the 27-form
                // (Shift+Б arrives as 27;2;1073~, the layout's unshifted key,
                // or 27;2;1041~ where the GUI hands over the shifted text);
                // the kitty dialect never re-encodes text keys at all. Either
                // spelling must insert the capital: uppercase the scalar and
                // let it through — a dead capital in insert mode is worse.
                // Surrogates cannot construct a scalar (nil); C0/DEL/C1
                // controls stay nil (never fire rather than fire wrong); a
                // multi-char uppercase (ß → SS) keeps the base rather than
                // halving it.
                guard let scalar = UnicodeScalar(UInt32(key.codepoint)) else { return nil }
                let v = scalar.value
                guard !(0...31).contains(v), !(127...159).contains(v) else { return nil }
                let upper = String(scalar).uppercased()
                return upper.count == 1 ? .char(Character(upper)) : .char(Character(scalar))
            }
        }
        guard key.ctrl, !key.alt, !key.meta, let letter = key.letter else { return nil }
        return key.shift ? .ctrlShift(letter) : .ctrl(letter)
    }
}

extension Key {
    var insertableChar: Character? {
        if case .char(let c) = self { return c }
        return nil
    }
}

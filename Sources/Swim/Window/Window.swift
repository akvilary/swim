import SwimCore
import Foundation

/// Interaction modes. Each window declares the modes it supports via
/// `availableModes`; the mode determines what `:` does, how Tab behaves
/// and what the status bar shows:
/// - `menu` — the standard behavior of the list windows (git panel,
///   explorer, search results): j/k line navigation, Enter performs the
///   primary action, other action keys are window-specific extras.
/// - `normal`, `insert`, `visual`, `visualLine`, `visualBlock` — editor
///   modes; menu windows reuse `visualLine` for line selection.
/// - `command` — the command line owned by the window that entered it:
///   `:q`/`:q!` close that window, an editor's `:w` saves it.
enum WindowMode {
    case menu
    case normal
    case insert
    case visual
    case visualLine
    case visualBlock
    case command
}

/// A one-line plate drawn at the top of a window (row 0); window content
/// then starts at `contentTop`. Set `window.headerPlate` and call
/// `drawPlate()` from `update()` to use it.
struct HeaderPlate {
    var text: String
    var fg: Color = Theme.fg
    var bg: Color = Theme.bgHighlight
}

@MainActor
class Window {
    weak var delegate: WindowDelegate?
    var x: Int = 0
    var y: Int = 0
    var width: Int = 0
    var height: Int = 0
    var visible: Bool = false
    var focused: Bool = false
    var dirty: Bool = true

    private var cells: [Cell]

    private var _mode: WindowMode = .menu

    /// The window's current mode. Stored on the window itself; editors
    /// override this to keep the mode per tab.
    var mode: WindowMode {
        get { _mode }
        set { _mode = newValue }
    }

    /// Modes this window can be in. Windows that list `.command` own a
    /// command line when focused; windows without it (terminal, passive
    /// panels) never do — `:` is literal text there.
    var availableModes: [WindowMode] { [] }

    /// The command-line buffer while this window owns the command line.
    var commandBuffer: String = ""
    /// Caret position (in Characters) inside `commandBuffer` — rendered
    /// inverted in the status bar; arrows/Home/End/Delete edit around it.
    var commandCursorPos: Int = 0

    /// Optional one-line plate at the top of the window. Windows that
    /// show it draw their content starting at `contentTop`.
    var headerPlate: HeaderPlate?

    /// Row where window content starts — below the header plate when one
    /// is shown.
    var contentTop: Int { headerPlate == nil ? 0 : 1 }

    /// Number of content rows below the plate.
    var contentHeight: Int { max(0, height - contentTop) }

    /// Draws the plate row; call from update() after assigning
    /// headerPlate (it may change per frame).
    func drawPlate() {
        guard let plate = headerPlate else { return }
        drawHeader(plate.text, fg: plate.fg, bg: plate.bg)
    }

    func enterCommandMode(prefill: String = "") {
        commandBuffer = prefill
        commandCursorPos = prefill.count
        mode = .command
        dirty = true
    }

    func exitCommandMode() {
        guard mode == .command else { return }
        mode = availableModes.contains(.menu) ? .menu : .normal
        commandBuffer = ""
        commandCursorPos = 0
        dirty = true
    }

    /// Command-mode key handling shared by every mode-capable window:
    /// the buffer is typed through the status bar with a visible caret
    /// (arrows/Home/End move it, Delete removes forward), Enter executes
    /// the command against this window, Esc cancels.
    func handleCommandModeKey(_ key: Key) -> Bool {
        switch key {
        case .escape:
            exitCommandMode()
        case .enter:
            let cmd = commandBuffer
            // Exit before executing: a command like `:q` closes this very
            // window and must not leave it in command mode.
            exitCommandMode()
            // An empty line does nothing. A command nobody knows is said
            // aloud, as vim does (E492) — never dropped in silence.
            if !cmd.isEmpty, !executeCommand(cmd) {
                delegate?.reportError("Not an editor command: \(cmd)")
            }
        case .left:
            if commandCursorPos > 0 { commandCursorPos -= 1 }
        case .right:
            if commandCursorPos < commandBuffer.count { commandCursorPos += 1 }
        case .home:
            commandCursorPos = 0
        case .end:
            commandCursorPos = commandBuffer.count
        case .backspace:
            if commandCursorPos > 0 {
                let idx = commandBuffer.index(commandBuffer.startIndex, offsetBy: commandCursorPos - 1)
                commandBuffer.remove(at: idx)
                commandCursorPos -= 1
            } else if commandBuffer.isEmpty {
                exitCommandMode()
            }
        case .delete:
            if commandCursorPos < commandBuffer.count {
                let idx = commandBuffer.index(commandBuffer.startIndex, offsetBy: commandCursorPos)
                commandBuffer.remove(at: idx)
            }
        case .char(let c):
            let idx = commandBuffer.index(commandBuffer.startIndex, offsetBy: commandCursorPos)
            commandBuffer.insert(c, at: idx)
            commandCursorPos += 1
        case .paste(let text):
            guard let flat = Self.pasteFlatLine(text) else { return false }
            let idx = commandBuffer.index(commandBuffer.startIndex, offsetBy: commandCursorPos)
            commandBuffer.insert(contentsOf: flat, at: idx)
            commandCursorPos += flat.count
        default:
            return false
        }
        return true
    }

    /// Paste text for a single-line surface (the command line, filters,
    /// prompts): newlines are dropped (vim cmdline parity — a pasted
    /// command must not execute itself), tabs become one space —
    /// "git<TAB>status" stays two words, not glued. No language policy
    /// exists here, so one tab is one space, not an indent step. The CR
    /// check is defense-in-depth: the paste payload is already
    /// newline-normalized at the parse layer.
    static func pasteFlatLine(_ text: String) -> String? {
        var flat = ""
        flat.reserveCapacity(text.count)
        for ch in text {
            switch ch {
            case "\n", "\r": continue
            case "\t": flat.append(" ")
            default: flat.append(ch)
            }
        }
        return flat.isEmpty ? nil : flat
    }

    /// Optional replacement for the status-bar COMMAND label while this
    /// window owns the command line — e.g. the command window collecting
    /// a credential shows LOGIN / PASSWORD instead. Nil — the standard
    /// COMMAND label. A non-nil value also drops the ":" prefix: the
    /// surface is a credential input, not a ":" command.
    func commandModeLabel() -> String? { nil }

    /// What a key did to a single-line typing surface's (text, caret).
    enum LineEditOutcome {
        /// The key owns no editing meaning here — or the surface's
        /// `allowed` gate refused its characters. Indistinguishable by
        /// design: either way the surface did nothing, so callers owe
        /// no re-query and no redraw.
        case notEditing
        /// Only the caret moved — the text is intact, so a surface that
        /// re-queries on edits (the branch filter) owes no re-query.
        case caretOnly
        /// The text mutated.
        case textChanged
    }

    /// The single key→edit mapping for the windows' own single-line
    /// typing surfaces — the branch picker's filter and new-branch
    /// name, the search query, the terminal prompt. One place keeps
    /// the editing semantics, so the surfaces can never drift apart.
    /// Pure: no window state, no side effects; what an edit MEANS
    /// (re-query git, restart a search, scroll to the prompt) stays
    /// with the caller. Backspace and Delete always report
    /// .textChanged even when there was nothing to remove — a no-op
    /// edit is still an edit key. Multi-scalar characters are
    /// rejected: they are not typing input for these surfaces (emoji
    /// have no place in a query or a branch name).
    ///
    /// `allowed` is the optional per-surface input gate, applied at
    /// the only two insertion points (a typed character, a flattened
    /// paste): a character it refuses never enters the text — the
    /// outcome is `.notEditing`, the silent drop. Kept here, not in
    /// the callers, so a gate cannot miss an insertion path; kept a
    /// closure, not a policy enum, so the editor stays ignorant of
    /// any surface's domain (git ref names, file names — the rule
    /// arrives with the caller, see BranchList.isForbiddenRefNameChar).
    /// Nil (the default) accepts every character — the contract of
    /// every existing surface except the picker's create phase.
    ///
    /// The command line (`handleCommandModeKey`) deliberately keeps
    /// its own arm: its contract differs — every character inserts
    /// (no single-scalar guard), backspace on an empty buffer EXITS
    /// the mode, and Enter/Esc are intercepted before any editing.
    static func applyLineEdit(
        _ key: Key,
        text: inout String,
        cursor: inout Int,
        allowed: ((Character) -> Bool)? = nil
    ) -> LineEditOutcome {
        switch key {
        case .backspace:
            if cursor > 0 {
                let idx = text.index(text.startIndex, offsetBy: cursor - 1)
                text.remove(at: idx)
                cursor -= 1
            }
            return .textChanged
        case .delete:
            if cursor < text.count {
                let idx = text.index(text.startIndex, offsetBy: cursor)
                text.remove(at: idx)
            }
            return .textChanged
        case .left:
            if cursor > 0 { cursor -= 1 }
            return .caretOnly
        case .right:
            if cursor < text.count { cursor += 1 }
            return .caretOnly
        case .home:
            cursor = 0
            return .caretOnly
        case .end:
            cursor = text.count
            return .caretOnly
        case .char(let c) where c.unicodeScalars.count == 1:
            if let allowed, !allowed(c) { return .notEditing }
            let idx = text.index(text.startIndex, offsetBy: cursor)
            text.insert(c, at: idx)
            cursor += 1
            return .textChanged
        case .paste(let pasted):
            // Unlike typed chars, paste keeps multi-scalar characters
            // (emoji): it is bulk text from another source, not a
            // keystroke aimed at the surface.
            guard var flat = Self.pasteFlatLine(pasted) else { return .notEditing }
            if let allowed {
                // The gate owns pasted bulk text too — an input policy
                // that covered only keystrokes would leave the buffer
                // one paste away from violating it.
                flat = flat.filter(allowed)
                guard !flat.isEmpty else { return .notEditing }
            }
            let idx = text.index(text.startIndex, offsetBy: cursor)
            text.insert(contentsOf: flat, at: idx)
            cursor += flat.count
            return .textChanged
        default:
            return .notEditing
        }
    }

    /// Whether the command line displays its content masked — one
    /// asterisk per character, the same length, so the caret position
    /// stays exact. The buffer itself keeps the real text (editing and
    /// submit work unchanged); only the status-bar rendering masks.
    func masksCommandLine() -> Bool { false }

    /// Executes a command typed in this window's command line, in the
    /// order every command line goes through:
    ///
    /// 1. the write-and-quit family (`:q`, `:wqa`, …) — every window's,
    ///    parsed once (`WriteQuit.parse`) and executed by the application;
    /// 2. the application's two windows by name (`:terminal`, `:log`);
    /// 3. the rest goes to the editor: a file's commands (`:e`, `:s`,
    ///    `:N`, `/`) act on the editor's tab from whichever window they
    ///    were typed, as in vim.
    ///
    /// False when nobody knows the command — the caller says so (the
    /// base `Enter` handler). A window with commands of its own
    /// (the explorer's `create`, the commit editor's `:w`) tries them
    /// before coming here.
    @discardableResult
    func executeCommand(_ cmd: String) -> Bool {
        if let command = WriteQuit.parse(cmd) {
            delegate?.handleEditorCommand(command)
            return true
        }
        switch cmd {
        case "terminal", "term", "sh":
            delegate?.openTerminal()
        case "log":
            delegate?.openGitLog()
        default:
            return delegate?.executeEditorCommand(cmd) ?? false
        }
        return true
    }

    init(x: Int = 0, y: Int = 0, width: Int = 0, height: Int = 0) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.cells = Array(repeating: .blank, count: width * height)
    }

    func resize(x: Int, y: Int, width: Int, height: Int) {
        // The same rectangle again (a content-only repaint relayouts
        // before it paints): nothing to rebuild, and no window made dirty.
        guard x != self.x || y != self.y || width != self.width || height != self.height else { return }
        self.x = x
        self.y = y
        // Zero is legitimate: a squeezed-out window (the layout gave its
        // rows to the panels) draws nothing — every cell/draw/caret path
        // is bounds-guarded. Never negative.
        self.width = max(0, width)
        self.height = max(0, height)
        self.cells = Array(repeating: .blank, count: self.width * self.height)
        self.dirty = true
    }

    func setCell(_ row: Int, _ col: Int, _ cell: Cell) {
        guard row >= 0 && row < height && col >= 0 && col < width else { return }
        let idx = row * width + col
        if cells[idx] != cell {
            cells[idx] = cell
            dirty = true
        }
    }

    func getCell(_ row: Int, _ col: Int) -> Cell {
        guard row >= 0 && row < height && col >= 0 && col < width else { return .blank }
        return cells[row * width + col]
    }

    func fillRegion(row: Int, col: Int, width w: Int, height h: Int, cell: Cell) {
        let rStart = max(0, row)
        let rEnd = min(row + h, height)
        let cStart = max(0, col)
        let cEnd = min(col + w, width)
        guard rStart < rEnd && cStart < cEnd else { return }

        let fillWidth = cEnd - cStart
        let fillCells = Array(repeating: cell, count: fillWidth)
        for r in rStart..<rEnd {
            let base = r * width + cStart
            cells.replaceSubrange(base..<(base + fillWidth), with: fillCells)
        }
        dirty = true
    }

    func writeString(_ str: String, row: Int, col: Int, fg: Color = .default, bg: Color = .default, bold: Bool = false, reverse: Bool = false) {
        var c = col
        for char in str {
            guard c < width && row >= 0 && row < height else { break }
            if char == "\t" {
                let spaces = 4 - (c % 4)
                for _ in 0..<spaces {
                    guard c < width else { break }
                    setCell(row, c, Cell.colored(" ", fg: fg, bg: bg, bold: bold, reverse: reverse))
                    c += 1
                }
            } else {
                // Wide graphemes (CJK, emoji) occupy two cells: the
                // right one is the continuation the renderer skips
                // (the wide char itself advances the terminal cursor
                // by two). A glyph that would straddle the right edge
                // is dropped whole — no sliced wide char. Zero-width
                // and control characters render as one blank cell,
                // matching the InputLine window math (max(1, width)).
                let w = max(1, char.displayWidth)
                guard c + w <= width else { break }
                setCell(row, c, Cell.colored(char, fg: fg, bg: bg, bold: bold, reverse: reverse))
                if w == 2 {
                    var cont = Cell.colored(" ", fg: fg, bg: bg, bold: bold, reverse: reverse)
                    cont.wideContinuation = true
                    setCell(row, c + 1, cont)
                }
                c += w
            }
        }
    }

    func drawLine(_ text: String, row: Int, col: Int = 0, fg: Color = Theme.fgDark, bg: Color = Theme.bgDark, bold: Bool = false, reverse: Bool = false) {
        guard row >= 0 && row < height else { return }
        writeString(text, row: row, col: col, fg: fg, bg: bg, bold: bold, reverse: reverse)
    }

    /// One plate-style input row — prompt + the shared `InputLine`
    /// window of the text + the tail fill, at row 0 in the plate
    /// colors. THE single implementation of the input row's look:
    /// the branch picker's filter/name prompt, the git log's
    /// message/hash query and the search's query (the plain one and
    /// the advanced wizard's three phases) are the same surface —
    /// three windows grew byte-identical copies before this existed.
    /// The drawing and the caret math below share one `InputLine`
    /// window call, so they can never drift apart; the PROMPT value
    /// stays the caller's `activePrompt` (one computed constant per
    /// phase — the sibling windows' idiom) feeding both call sites.
    /// The terminal's prompt (a moving row, its own colors, no tail
    /// fill) and the status bar's command line (masked, a fixed
    /// right block) are deliberately NOT this surface — different
    /// geometry, different contracts.
    func drawInputRow(prompt: String, text: String, caret: Int) {
        drawLine(prompt, row: 0, col: 0, fg: Theme.fg, bg: Theme.bgHighlight, bold: true)
        let maxInput = max(0, width - prompt.count - 2)
        let win = InputLine.window(text: text, caret: caret, capacity: maxInput)
        let displayText = String(text.dropFirst(win.start).prefix(win.visibleCount))
        drawLine(displayText, row: 0, col: prompt.count, fg: Theme.fg, bg: Theme.bgHighlight)
        // Fill the whole tail — starting one past the text would leave a
        // stray dark cell right after the last character once the cursor
        // moves away from it. Measured in cells (visibleCells),
        // not characters.
        for i in min(width, max(0, prompt.count + win.visibleCells))..<width {
            setCell(0, i, Cell.colored(" ", fg: Theme.fgDark, bg: Theme.bgHighlight))
        }
    }

    /// The insert caret's column for the same input row (nil when
    /// past the window edge) — derived from the SAME `InputLine`
    /// window as `drawInputRow`, so the drawn text and the rendered
    /// caret sit on the same cell by construction. The caller owns
    /// its own guards (visible/focused/mode — e.g. the git log's
    /// `!showDiff`) and adds the window's `x` to the column.
    func inputCaretCol(prompt: String, text: String, caret: Int) -> Int? {
        let maxInput = max(0, width - prompt.count - 2)
        let win = InputLine.window(text: text, caret: caret, capacity: maxInput)
        let col = prompt.count + win.caretOffset
        guard col >= 0, col < width else { return nil }
        return col
    }

    /// A text run as styled cells — the row builders' half of the
    /// shared paint pipeline (`textCells` to assemble, `drawCells` to
    /// paint): every grapheme takes `displayWidth` cells (CharWidth —
    /// the single width authority, the same convention as
    /// `writeString` and the status bar), a wide glyph claiming its
    /// `wideContinuation` cell so the buffer matches the terminal
    /// cursor, and a zero-width/control grapheme rendering as one
    /// blank cell (`max(1, ·)`). CJK/emoji in file names, tab labels
    /// and matched lines otherwise shift the rest of the row by a
    /// cell per glyph. The consumers are the explorer's and the
    /// search results' rows and the tab bar's labels.
    static func textCells(_ text: String, fg: Color, bg: Color, bold: Bool = false, dim: Bool = false, reverse: Bool = false) -> [Cell] {
        var cells: [Cell] = []
        cells.reserveCapacity(text.count)
        for ch in text {
            let w = max(1, ch.displayWidth)
            cells.append(Cell.colored(ch, fg: fg, bg: bg, bold: bold, dim: dim, reverse: reverse))
            if w == 2 {
                var cont = Cell.colored(" ", fg: fg, bg: bg, bold: bold, dim: dim, reverse: reverse)
                cont.wideContinuation = true
                cells.append(cont)
            }
        }
        return cells
    }

    /// A string's width in terminal CELLS — `textCells`' accounting
    /// for scroll bounds: a grapheme takes `displayWidth` columns,
    /// never less than one. A bound counted in Characters would stop
    /// short of a wide row's tail.
    static func cellCount(_ text: String) -> Int {
        text.reduce(0) { $0 + max(1, $1.displayWidth) }
    }

    /// Paints a prebuilt row of cells with the horizontal scroll: a
    /// window `offset` cells into `cells`, clipped at the right edge,
    /// the row tail filled to `width` — the explorer's and the search
    /// results' shared paint step over rows assembled by
    /// `textCells`. A slice may start mid-glyph (the offset lands on a
    /// wide glyph's continuation cell); painting it would leave the
    /// row's first screen cell unrenderable — the renderer skips
    /// continuation cells, only the wide glyph itself paints both
    /// terminal columns — so the slice skips to the next whole cell: a
    /// scrolled view loses one cell rather than showing a stale ghost
    /// (the explorer's wide icons have been able to hit this since
    /// before the pipeline existed). A wide glyph landing exactly on
    /// the last visible cell may be clipped by the edge (the
    /// long-standing row semantics); builders that must not slice drop
    /// the glyph before it reaches the edge (`writeString` does for
    /// direct drawing).
    func drawCells(_ cells: [Cell], row: Int, offset: Int, fillFg: Color, fillBg: Color, reverse: Bool = false) {
        var col = 0
        var i = max(0, offset)
        if i < cells.count, cells[i].wideContinuation { i += 1 }
        while i < cells.count && col < width {
            var cell = cells[i]
            cell.reverse = reverse
            setCell(row, col, cell)
            col += 1
            i += 1
        }
        let fill = Cell.colored(" ", fg: fillFg, bg: fillBg, reverse: reverse)
        while col < width {
            setCell(row, col, fill)
            col += 1
        }
    }

    /// One line-number gutter row in the editor style: the number
    /// right-aligned within the first `lnWidth - 1` cells and one
    /// trailing slot — a plain space, or the caller's mark (the editor's
    /// diagnostic circles). Nil number — the blank gutter. The shared
    /// painting primitive behind the editor gutter and the git-diff
    /// gutter, so both look identical; callers own the width, the row
    /// and the colors (a mark carries its own fg/bg — e.g. the stacked
    /// two-color error+warning cell paints its bottom half through bg).
    func drawLineNumberRow(_ row: Int, number: Int?, lnWidth: Int, fg: Color, bg: Color,
                           mark: (char: Character, fg: Color, bg: Color)? = nil, reverse: Bool = false) {
        guard row >= 0 && row < height else { return }
        if let number {
            let numStr = String(number)
            let padded = String(repeating: " ", count: max(0, lnWidth - numStr.count - 1)) + numStr
            for (i, c) in padded.enumerated() where i < lnWidth - 1 {
                setCell(row, i, Cell.colored(c, fg: fg, bg: bg, reverse: reverse))
            }
        } else {
            for i in 0..<min(lnWidth - 1, width) {
                setCell(row, i, Cell.colored(" ", fg: fg, bg: bg, reverse: reverse))
            }
        }
        guard lnWidth >= 1, lnWidth - 1 < width else { return }
        if let mark {
            setCell(row, lnWidth - 1, Cell.colored(mark.char, fg: mark.fg, bg: mark.bg))
        } else {
            setCell(row, lnWidth - 1, Cell.colored(" ", fg: fg, bg: bg))
        }
    }

    func clear(bg: Color = Theme.bgDark) {
        fillRegion(row: 0, col: 0, width: width, height: height, cell: Cell.colored(" ", fg: Theme.fg, bg: bg))
    }

    func drawHeader(_ text: String, fg: Color, bg: Color = Theme.bgHighlight, bold: Bool = true) {
        drawPlateRow(text, row: 0, fg: fg, bg: bg, bold: bold)
    }

    /// One plate row — text, truncated at the window edge, the tail
    /// filled with the plate background (starting one past the text
    /// would leave a stray dark cell once the cursor moves away from
    /// its end). THE single plate-row painter: `drawHeader` (row 0,
    /// the headerPlate mechanism — the terminal, the git panel, the
    /// commit window) and the search bar's two rows are the same
    /// surface; the search window grew a private row-parameter twin
    /// before this existed, and the duplication was lamented at its
    /// birth ("mirrors the base drawHeader's style, which is
    /// hardwired to row 0").
    func drawPlateRow(_ text: String, row: Int, fg: Color, bg: Color = Theme.bgHighlight, bold: Bool = true) {
        // The header may be longer than the window (e.g. a long diff path) —
        // truncate instead of building an inverted range.
        let visible = text.prefix(width)
        for (i, c) in visible.enumerated() {
            setCell(row, i, Cell.colored(c, fg: fg, bg: bg, bold: bold))
        }
        for i in visible.count..<width {
            setCell(row, i, Cell.colored(" ", fg: Theme.fgDark, bg: bg))
        }
    }

    /// A horizontally centered message at the body's mid-height —
    /// the loading/empty-state text ("⠋ Loading...", "No changes")
    /// every window with a background wait shows. One home for the
    /// centering math eight call sites had grown apart (two of them
    /// already disagreeing: one with the width hardcoded, one
    /// drifting to `drawLine`). `top` is the first body row under
    /// the plate — the message never lands on the plate (a 1-row
    /// window shows the plate alone; before, the message overwrote
    /// it). Tail clips at the window edge.
    func drawCenteredMessage(_ text: String, fg: Color, bold: Bool = true, top: Int = 1) {
        let row = max(top, height / 2)
        let startCol = max(0, (width - text.count - 2) / 2)
        for (i, c) in text.enumerated() where startCol + i < width {
            setCell(row, startCol + i, Cell.colored(c, fg: fg, bg: Theme.bgDark, bold: bold))
        }
    }

    func handleKey(_ key: Key) -> Bool { false }

    // MARK: - Actions (a key's own command)

    /// An action a key asked for, while it runs. Nil — the window is free.
    private var action: Task<Void, Never>?

    /// True while one of this window's actions is in flight. The application
    /// drops the window's keys meanwhile: the action's result must land
    /// before another key acts on what it changed.
    var isActing: Bool { action != nil }

    /// Runs `work` as this window's action. A key handler calls this and
    /// returns at once: git takes time, and the key must not hold the main
    /// actor for it. One action at a time — a second request while one runs
    /// is dropped. When the action is done the window repaints; the keys
    /// pressed meanwhile were dropped (see `isActing`).
    func act(_ work: @escaping @MainActor () async -> Void) {
        guard action == nil else { return }
        action = Task { @MainActor [self] in
            await work()
            action = nil
            dirty = true
            delegate?.requestRender()
        }
    }

    /// The terminal cursor this window wants shown — its typing surface:
    /// the insert-mode caret in an editor, the command-line caret in the
    /// status bar (same bar shape — command mode is an insert surface
    /// there, Enter being the only intercepted key). Nil — no typing
    /// surface; by focus rules at most one visible window returns non-nil.
    func cursorRenderInfo() -> CursorRenderInfo? { nil }

    func update() {}

    /// Clamps the scroll so the selected row is inside the viewport.
    /// A degenerate viewport (visibleCount ≤ 0 — a window not yet laid
    /// out, the boot state) decides NOTHING: every branch below would
    /// "scroll" the view past the end of the content (selectedIndex -
    /// 0 + 1), which is exactly the `swim <file>` boot bug — the tree
    /// appeared shifted past its own end. No viewport, no scrolling.
    /// The law itself is the ONE shared edge clamp (RevealPolicy) —
    /// the editor's ensureCursorVisible runs the same doctrine.
    static func clampedScroll(selectedIndex: Int, scrollOffset: Int, visibleCount: Int) -> Int {
        RevealPolicy.edgeClamp(cursorLine: selectedIndex,
                               scrollY: scrollOffset,
                               contentHeight: visibleCount)
    }
}

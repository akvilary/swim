import Foundation

struct WindowLayout: Equatable {
    let x: Int
    let y: Int
    let width: Int
    let height: Int
}

enum HalfScreenWindow {
    case none
    case explorer
    case git
    case branches
    case log
    case command
    case terminal
    case searchResults
    case preview
}

struct LayoutManager {
    /// The search space's header strip height — the full-width
    /// SearchBarWindow's rows (the input row + hint while typing,
    /// the two-row plate while browsing). Owned HERE, beside the
    /// other layout floors, so the geometry authority stays free of
    /// window types; Application's maximize branch reads it to
    /// reserve the bar's rows under a maximized search window.
    static let searchBarHeight = 2

    static func calculate(
        terminalWidth: Int,
        terminalHeight: Int,
        space: String,
        showExplorer: Bool,
        showEditor: Bool,
        showGit: Bool,
        showBranches: Bool = false,
        showLog: Bool = false,
        showCommand: Bool,
        showTerminal: Bool,
        showTabBar: Bool = false,
        halfScreen: HalfScreenWindow = .none
    ) -> (explorer: WindowLayout, editor: WindowLayout, tabbar: WindowLayout, git: WindowLayout, branches: WindowLayout, log: WindowLayout, searchBar: WindowLayout, searchResults: WindowLayout, preview: WindowLayout, command: WindowLayout, terminal: WindowLayout, status: WindowLayout) {
        let w = max(10, terminalWidth)
        let h = max(5, terminalHeight)
        let statusH = 1
        let zero = WindowLayout(x: 0, y: 0, width: 0, height: 0)

        if space == "search" {
            var resultsW = max(30, min(w / 3, w - 30))
            if halfScreen == .searchResults { resultsW = max(20, w / 2) }
            if halfScreen == .preview { resultsW = min(w - 20, w / 2) }
            // The static search header (ADR 0004): the full-width bar
            // owns rows 0-1 in BOTH input and menu modes — the input
            // line and the phase hint while typing, the two-row plate
            // while browsing; the tree|preview split below it never
            // moves (no relayout on mode transitions).
            let searchBar = WindowLayout(x: 0, y: 0, width: w, height: searchBarHeight)
            let searchResults = WindowLayout(x: 0, y: searchBarHeight, width: resultsW, height: h - searchBarHeight - statusH)
            let preview = WindowLayout(x: resultsW, y: searchBarHeight, width: w - resultsW, height: h - searchBarHeight - statusH)
            let status = WindowLayout(x: 0, y: h - statusH, width: w, height: statusH)
            return (zero, zero, zero, zero, zero, zero, searchBar, searchResults, preview, zero, zero, status)
        }

        var editorX = 0
        var editorW = w
        var explorerW = 0

        if showExplorer {
            if showEditor {
                // Explorer width: w/3.4 of the screen — computed as
                // w*5/17, exact integer math (5/17 == 1/3.4), no
                // Double in the layout — floored at 22: below that a
                // tree cannot fit the row chrome (tree indent, a wide
                // emoji icon, spaces) plus a readable name fragment.
                // The floor yields only when the terminal cannot
                // afford it: the editor keeps its own minimum (10) and
                // the explorer shrinks first — the horizontal twin of
                // the vertical squeeze policy below. Half-screen still
                // means half, but never below the floor.
                let minExplorerW = 22
                let minEditorW = 10
                let desired = halfScreen == .explorer ? max(w / 2, minExplorerW) : max(w * 5 / 17, minExplorerW)
                explorerW = min(desired, max(0, w - minEditorW))
                editorX = explorerW
                editorW = w - explorerW
            } else {
                explorerW = w
            }
        }

        // Single invariant: everything lives strictly above the status
        // bar (its row is untouchable, whatever the window count). The
        // bottom stack keeps its desired heights while they fit and
        // shrinks waterfall-style only on a true overflow — h/2 + h/2
        // alone overflows every terminal <= 50 rows, and stacking
        // top-down used to run the last window past the status row,
        // covering it. The editor/explorer area gets the remainder and
        // may legitimately be zero rows: the panels then start from the
        // very top of the screen instead of leaving a dead sliver.
        let availH = h - statusH
        var gitH = 0
        var branchesH = 0
        var logH = 0
        var cmdH = 0
        var termH = 0
        if showGit { gitH = halfScreen == .git ? h / 2 : min(25, h / 2) }
        if showBranches { branchesH = halfScreen == .branches ? h / 2 : min(25, h / 2) }
        if showLog { logH = halfScreen == .log ? h / 2 : min(25, h / 2) }
        if showCommand { cmdH = halfScreen == .command ? h / 2 : min(25, h / 2) }
        if showTerminal { termH = halfScreen == .terminal ? h / 2 : min(25, h / 2) }
        var heights = [gitH, branchesH, logH, cmdH, termH]
        if heights.reduce(0, +) > availH {
            let shownIdx = heights.indices.filter { heights[$0] > 0 }
            var remaining = availH
            for (pos, idx) in shownIdx.enumerated() {
                // Fair share of what is left among the windows still to
                // size; never below one row, never more than remaining.
                let fair = max(1, remaining / (shownIdx.count - pos))
                heights[idx] = min(heights[idx], fair)
                remaining -= heights[idx]
            }
        }
        gitH = heights[0]
        branchesH = heights[1]
        logH = heights[2]
        cmdH = heights[3]
        termH = heights[4]

        let topH = max(0, availH - gitH - branchesH - logH - cmdH - termH)
        let tabH = showTabBar ? min(1, topH) : 0
        let editorH = max(0, topH - tabH)
        let explorerH = topH

        let explorer = WindowLayout(x: 0, y: 0, width: explorerW, height: explorerH)
        let tabbar = WindowLayout(x: editorX, y: 0, width: editorW, height: tabH)
        let editor = WindowLayout(x: editorX, y: tabH, width: editorW, height: editorH)

        // The bottom stack keeps the git family together (panel,
        // branches, log), then the command window, then the terminal.
        var bottomY = topH
        let git = WindowLayout(x: 0, y: bottomY, width: w, height: gitH)
        bottomY += gitH
        let branches = WindowLayout(x: 0, y: bottomY, width: w, height: branchesH)
        bottomY += branchesH
        let log = WindowLayout(x: 0, y: bottomY, width: w, height: logH)
        bottomY += logH
        let command = WindowLayout(x: 0, y: bottomY, width: w, height: cmdH)
        bottomY += cmdH
        let terminal = WindowLayout(x: 0, y: bottomY, width: w, height: termH)

        let status = WindowLayout(x: 0, y: h - statusH, width: w, height: statusH)

        return (explorer, editor, tabbar, git, branches, log, zero, zero, zero, command, terminal, status)
    }
}

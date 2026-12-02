# Swim

A Vim-like terminal text editor written in pure Swift with zero external dependencies. Works on macOS and Linux.

![Theme: Tokyo Night Storm](https://img.shields.io/badge/theme-Tokyo%20Night%20Storm-blueviolet)

## Features

- **Modal editing** — Normal, Insert, Visual (charwise, linewise and blockwise `Ctrl+V` — a real rectangle in terminal cells that survives short and empty lines), and Command modes with familiar Vim keybindings (`h/j/k/l`, `dd`, `yy`, `p`, `i`, `v`, `:`, `/`, etc.); `:` opens the command line from any window (typed via the status bar)
- **Window stack** — focusing a window raises it to the top of the stack; `:q` / `Ctrl+X` / `Esc` close the focused window (an editor tab or a panel), falling back to the window beneath; closing the last window exits
- **Piece Table** — efficient text data structure (same as VS Code)
- **Syntax highlighting** — three levels:
  - Semantic tokens via LSP (sourcekit-lsp, clangd, basedpyright, gopls, rust-analyzer, OmniSharp, bash-language-server)
  - Built-in tokenizer for Swift, C, C++, Python, Rust, Go, JS/TS
  - Fast JSON highlighting
- **File explorer** (`Ctrl+E`) — sidebar with directory tree; file names colored by git status (new — green, fully staged — blue, unstaged changes — teal); per-type icons — Nerd Font glyphs with brand colors by default, `SWIM_ICONS=emoji` or `SWIM_ICONS=plain` for emoji or font-independent geometric sets
- **Git panel** (`Ctrl+G`) — staged/unstaged files, diff with color highlighting
- **Git log** (`Ctrl+U`, or `:log`) — paged commit history of the current branch; `Enter` opens the commit's read-only diff, `y`/`Y` copy the hash / the full message, `i` live-searches messages (case-insensitive, literal), `f` finds by hash prefix; more pages load as you scroll
- **Branch picker** (`Ctrl+B`) — opens on the branch list; `Enter` switches, `Ctrl+Enter` switches and pulls, `a` creates a new branch (`git switch -c`; characters git forbids in a ref name — space, `~ ^ : ? * [\`, controls — are silently dropped from typing, pasting and the filter seed, the full name is still checked by git on Enter), `m` merges (`side --no-ff` — name plus pass-through args; conflicts offer keep / ours / theirs / abort), `d`/`D` deletes local / local+remote, `i` live-filters — the filter also finds remote branches fetched but not yet checked out (Enter creates the local tracking branch)
- **Git gutter** — editor line numbers colored by line status (added lines/files — green, staged — blue, unstaged — teal); diagnostics show as severity-colored circles after the line number (error + warning stack in one cell)
- **Project search** (`Ctrl+F`) — recursive file search, results as a tree from the working-directory root; **advanced search** (`Ctrl+Shift+F`, or `a` in the search window) asks three questions before running — the query, file extensions (a comma list like `swift,md`, empty = all), case sensitivity (`y` = case-sensitive, plain Enter = insensitive); the query line, hints and the results plate span the full terminal width (the tree/preview split sits below them); `Esc` in the input always backs out to the menu view — never closing the window (a second `Esc` closes). The `Ctrl+Shift+F` hotkey needs a key-modifier terminal (WezTerm, iTerm2, foot, xterm, kitty, Alacritty ≥ 0.13) that doesn't claim the combo itself — Ghostty does, so there it's `Esc` then `a`
- **Built-in terminal** (`Ctrl+T`) — run shell commands inside the editor: the prompt is the last line of the scrollback, arrows scroll the output, `Ctrl+Left/Right` recalls commands, `Tab` completes paths; `cd` and `clear` are handled by the window itself
- **Bracketed paste** — text from the system clipboard lands verbatim in every mode (insert at the cursor, normal like `p`, visual replaces the selection); tabs in pasted text follow the file's indent policy, and the command line / filters accept single-line paste
- **External file changes** — open buffers follow the disk: on returning to swim (terminal focus reporting) or after any command, clean buffers silently reload what an agent, formatter or `sed -i` wrote; unsaved edits always outrank the disk, and `:w` on a file that changed under you asks first (vim's W12). In tmux enable `set -g focus-events on`; macOS Terminal.app sends no focus events — the remaining triggers still cover it
- **Full UTF-8 support** — Cyrillic, CJK, emoji
- **Tokyo Night Storm theme** — RGB everywhere; on terminals without truecolor the palette degrades to the nearest 256/16 colors instead of breaking, and `NO_COLOR` is honored (highlights fall back to reverse video)
- **Status bar** — mode, filename, file type, encoding, cursor position

## Language servers (LSP)

Semantic highlighting, diagnostics and go-to-definition (`gd`) for:

| Language | Server | File extensions |
|---|---|---|
| Swift | sourcekit-lsp | `.swift` |
| C# | OmniSharp | `.cs`, `.csx` |
| Go | gopls | `.go` |
| Rust | rust-analyzer | `.rs` |
| Python | basedpyright | `.py`, `.pyw`, `.pyi` |
| C | clangd | `.c` |
| C++ | clangd | `.h`, `.cpp`, `.cc`, `.cxx`, `.hpp`, `.hxx` |
| Shell | bash-language-server | `.sh`, `.bash` |

Servers are discovered at standard install paths and started lazily on first
use; a missing server degrades silently to the built-in highlighting. For
C/C++, a compile database (`CMAKE_EXPORT_COMPILE_COMMANDS`) wins when
present; without one, clangd falls back per language family (C++ files get
`-std=c++20`).

## Screenshots

**Editor** — syntax highlighting, line numbers, file explorer, tab bar:

![Editor](docs/screenshots/editor.png)

**File explorer** — directory tree with per-type icons and git status coloring:

![File explorer](docs/screenshots/fileexplorer.png)

**Git panel** — staged / unstaged / untracked sections, branch in the header:

![Git panel](docs/screenshots/gitpanel.png)

**Git diff** — the panel's actionable file diff with hunk staging:

![Git diff](docs/screenshots/gitpaneldiff.png)

**Branch picker** — the branch list with the current branch marked, merge / create / delete at a keypress:

![Branch picker](docs/screenshots/branches.png)

**Git log** — paged commit history with the read-only commit diff:

![Git log](docs/screenshots/log.png)

**Project search** — results as a full tree from the working-directory root, with a syntax-highlighted preview pane:

![Project search](docs/screenshots/search.png)

**Built-in terminal** — shell commands without leaving the editor:

![Built-in terminal](docs/screenshots/terminal.png)

## Install

**macOS / Linux (curl):**

```bash
curl -fsSL https://raw.githubusercontent.com/akvilary/swim/main/install.sh | bash
```

Specify a version:

```bash
curl -fsSL https://raw.githubusercontent.com/akvilary/swim/main/install.sh | bash -s v0.0.1
```

Custom install path:

```bash
curl -fsSL https://raw.githubusercontent.com/akvilary/swim/main/install.sh | DESTDIR=~/.local/bin bash
```

The installer also drops **Symbols Nerd Font Mono** (a small icon-glyph font) into your user fonts directory — the file explorer's icons come from it when your terminal's main font lacks them (terminals pick it up through their own font fallback; no terminal settings are touched). Skip with `--no-font`; explorer icons then need `SWIM_ICONS` or a Nerd Font you already have.

**Build from source** — any Swift toolchain **6.0 or newer** builds the project (the floor is `swift-tools-version` in Package.swift, which SwiftPM enforces as "this or later" — 6.2.4 and 6.4.1 are both verified). The repo pins no exact toolchain: [swiftly](https://www.swift.org/install/) simply uses your default inside the repo.

Linux (Ubuntu / Pop!_OS / RHEL / Fedora):

```bash
curl -O https://download.swift.org/swiftly/linux/swiftly-$(uname -m).tar.gz
tar zxf swiftly-$(uname -m).tar.gz
./swiftly init --platform <platform> && swiftly install latest
bash build.sh
```

`<platform>`: `ubuntu22.04`, `ubuntu24.04`, `rhel9`, `ubi9`, `fedora39`, ... — omit the flag on stock distros (auto-detected); Pop!_OS needs it spelled out (`ubuntu22.04`) since swiftly does not recognize `ID=pop`. The resulting binary links only system libraries (`--static-swift-stdlib`) and runs on any glibc-compatible distro.

macOS:

```bash
xcode-select --install   # or install Xcode; swiftly works here too
bash build.sh
```

## Usage

```bash
swim              # Open empty buffer
swim <file>       # Open file
```

### Key bindings

| Key | Mode | Action |
|---|---|---|
| `i` | Normal | Enter Insert mode |
| `Esc` | Any | Return to Normal mode / close focused panel |
| `v` | Normal | Enter Visual mode (in any visual mode `s` prefills `'<,'>s/` — substitution over the selection; `a` selects all of the buffer; `/` toggles line comments over the selected lines) |
| `V` | Normal | Enter Visual-line mode (`/` — comment toggle, like `v`) |
| `Ctrl+V` | Normal | Enter Visual-block mode (rectangular selection in terminal cells; survives short/empty lines; `y` yanks a blockwise register, `d`/`x` delete the block, `p` pastes it as a rectangle; `s` substitutes only inside the rectangle; `/` comments from the rectangle's left edge — short lines padded) |
| `:` | Any (not Insert) | Command line (via status bar) |
| `/` | Normal | Search; in any visual mode — toggle line comments over the selection (the first non-blank line decides: already commented → uncomment all, else → comment all; `V` (and `v` covering full lines) puts the markers in one column — the leftmost non-blank indent; a `v` selection starting mid-line comments only the selected part of the first line (the marker at the selection's start column); `Ctrl+V` comments from the rectangle's left edge) |
| `n` / `N` | Normal | Next / previous search match |
| `gd` | Normal | Go to definition under the cursor (LSP; clangd, sourcekit-lsp, basedpyright, …); jumps open the target in a tab, the target line lands ~1/3 from the top — the signature and docs above it stay visible |
| `gb` | Normal | Jump back to before the last jump — `gd`, a search-result Enter, `:N`, counted `gg`/`G` all record return points (per-window stack, up to 50 hops) |
| `h/j/k/l` | Normal | Navigation (with `[count]`) |
| `Ctrl+J` / `Ctrl+K`, `PageUp` / `PageDown` | Normal, Insert, Visual | Page down / up (a screenful minus two context lines; in visual modes extends the selection) |
| `w` / `b` / `e` | Normal | Word motions (with `[count]`) |
| `dd` / `yy` / `cc` | Normal | Delete / yank / change `[count]` lines (`cc` keeps the indent) |
| `d{motion}` / `y{motion}` / `c{motion}` | Normal | Operator over a motion: `w` `b` `e` `$` `0` `h` `l` `j` `k` `G` `gg` (e.g. `dw`, `d$`, `dG`; counts multiply: `2d3w` = 6) |
| `D` / `C` / `Y` / `S` | Normal | Aliases: `d$` / `c$` / `y$` / `cc` (`Y` yanks to end of line, a deliberate improvement over vim's `yy`) |
| `x` | Normal | Delete `[count]` chars (yanks, like vim) |
| `r{char}` | Normal | Replace `[count]` chars with `{char}` (the cursor on the last replaced; a count past the line end changes nothing; `r<CR>` breaks the line with autoindent — one undo step; no register traffic; deliberately not vim: no `v_r`, `gr`/`gR`, `CTRL-E`/`CTRL-Y`, digraphs) |
| `p` | Normal | Paste (`[count]` times) |
| `Ctrl+E` | Any | File explorer |
| `y` / `p` (explorer) | Menu | Copy: `y` yanks the selected file/directory, `p` pastes it — into the selected directory, or next to the selected file; a taken name dedups (file copy.txt, file copy 2.txt), the register lives until the next `y` (also there: `a` create, `d` delete, `r` rename, `H` show hidden/git-ignored) |
| `Ctrl+G` | Any | Git panel |
| `Ctrl+B` | Any | Branch picker |
| `Ctrl+U` | Any | Git log |
| `Ctrl+F` | Any | Project search |
| `Ctrl+Shift+F` | Any | Advanced project search: query → extensions (comma list, empty = all) → case (y/N); runs after the last answer (`a` in the search window's menu is the terminal-independent entry — the hotkey needs a key-modifier terminal, like `Ctrl+Shift+Y`, and one that doesn't claim the combo itself: Ghostty does) |
| `Ctrl+T` | Any | Built-in terminal |
| `Ctrl+X` | Any | Close focused window (last window exits) |
| `Tab` | Normal | Cycle focus (in window-stack order) |

### Commands

- `:w` — save
- `:q` — close focused window (editor tab or panel; refuses unsaved changes)
- `:wq` — save and close the editor tab
- `:q!` — force close
- `:qa` — quit the app
- `:e <path>` — open file (reveals a hidden editor)
- `:terminal` / `:term` / `:sh` — open the built-in terminal
- `:log` — open the git log window
- `:s/pat/rep/[gic]` — substitute (vim-magic regex: `\(…\)` groups with `\1`–`\9` back references; flags: `g` — every occurrence in a line, `i` — ignore case, `c` — confirm each with `y/n/a/q/l`); the scope: the whole buffer by default, `'<,'>` — the selection (`s` in any visual mode prefills it; a Ctrl+V block restricts matches to the rectangle), or an explicit line range `:N[,M]s/…`, `:.,$s`, `:5,+2s`, `:+3s`

## Project structure

```
Sources/SwimCore/
├── PieceTable.swift        # Text buffer (unit-tested)
├── DiffGutter.swift        # Pure diff gutter parser (unit-tested)
├── SyntaxTokenizer.swift   # Built-in highlighting + LSP token merge (unit-tested)
├── MarkdownTokenizer.swift # Markdown highlighting with viewport cache (unit-tested)
└── SemanticToken.swift     # Shared token/LSP value types (Sendable)
Sources/Swim/
├── main.swift              # Entry point
├── App/
│   ├── Application.swift   # Main event loop, window stack, focus, LSP
│   ├── Spaces.swift        # Window spaces (editor, search)
│   ├── LayoutManager.swift # Window rectangle layout
│   ├── Renderer.swift      # Diff-based terminal rendering
│   └── WindowDelegate.swift # Window → Application events
├── Core/
│   ├── Cell.swift           # Screen cells, colors
│   ├── Theme.swift          # Tokyo Night Storm palette
│   ├── Terminal.swift       # Low-level terminal I/O
│   ├── EditorBuffer.swift   # Buffer state + tab manager
│   ├── Input.swift          # Key parsing
│   ├── Shell.swift          # Subprocess runner (git, which)
│   ├── InteractiveShell.swift # Interactive subprocess (credential prompts)
│   └── BackgroundTask.swift # Background job with thread-safe result
├── Window/
│   ├── EditorWindow.swift       # Editor with modes
│   ├── TabBarWindow.swift       # Tab bar above the editor
│   ├── FileExplorerWindow.swift # File explorer
│   ├── GitPanelWindow.swift     # Git panel
│   ├── SearchResultsWindow.swift # Project search
│   ├── PreviewWindow.swift      # File preview (search space)
│   ├── CommandWindow.swift      # Long git command output (pull/push)
│   ├── TerminalWindow.swift     # Built-in terminal
│   └── StatusBarWindow.swift    # Status bar
└── LSP/
    ├── LSPClient.swift      # Multi-server LSP client (see ARCHITECTURE.md for the server list)
    ├── LSPServerSetup.swift # Per-server post-start behavior beyond launch data
    └── LSPProtocol.swift    # LSP data types
```

## License

MIT

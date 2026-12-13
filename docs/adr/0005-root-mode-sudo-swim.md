# ADR 0005: Root mode — `sudo swim` keeps the invoking user's context

- **Status:** Accepted
- **Date:** 2026-12-03
- **Ships in:** v0.1.36 (RootSession, UserHome, FileWriter, PathResolver, FileStamp, RootContext, RootGitShim, LSPServers, StatusBarWindow, TerminalWindow)

## Context

The request: edit files outside the home directory — `/etc`, root-owned
configuration — by running the whole editor elevated, `sudo swim`. The
user's chosen semantics are strict: **sudo elevates FILE ACCESS only**;
home, git configuration and identity, LSP discovery and the terminal's
`cd` must stay the invoking user's.

The platform reads "home" two incompatible ways (both probed on this
codebase's toolchain, not assumed):

- **In-process Foundation** — `NSHomeDirectory()` and
  `NSString.expandingTildeInPath` resolve the REAL uid's passwd entry
  and are completely deaf to `$HOME` (with `HOME=/home/probeuser`
  injected, `NSHomeDirectory()` still returned the passwd home; the
  same after an in-process `setenv`). Under `sudo` (uid 0) both are
  `/root`, always, whatever the environment says.
- **Child processes** — git, `/bin/sh`, LSP servers — read the
  environment at spawn, and `ProcessInfo.environment` is live (it
  re-reads `environ` after `setenv`), which `AppLocale.childEnvironment`
  — the single env policy every `Process` spawn goes through — hands
  to each child.

Two other pre-existing conditions shape the decision (both probed):

- `String.write(toFile:atomically:)` replaces the inode: a 0640 file
  lands 0664 (umask), symlinks are replaced by regular files, a
  dangling link's target is never created. Every save did this — the
  root-mode goal (editing `/etc`) is built on sand unless the write
  path is fixed first.
- `FileManager.attributesOfItem` lstats the terminal symlink, while
  the content read follows it — the three fingerprint implementations
  (editor tabs, preview, search) all compared a different inode's
  mtime/size than the content they displayed.

## Decision

**One bootstrap, two channels.** `RootSession.bootstrap()` in
main.swift (after the `--version`/`--help` exits, before the first
environment read and `Application` construction) detects elevation
once — `geteuid() == 0` plus `SUDO_UID`/`SUDO_USER` resolved through
passwd — and applies the session adjustments:

- **In-process**: `UserHome.path` — the App-target set-once binding,
  the third member of the seam family `Color.outputSupport` and
  `IconSet.tier` opened (`nonisolated(unsafe) static var`, the
  AppLocale doctrine: a value, immutable for the process lifetime).
  Ten former `NSHomeDirectory()`/tilde sites (eight LSP path
  candidates, the terminal's bare `cd`, its `~` expansion) read it;
  an eleventh was hiding inside Foundation — corelibs expands a
  leading `~` within `URL(fileURLWithPath:)` by the REAL uid's passwd
  entry — and is pre-empted rather than read: the buffer entry
  (`BufferManager.entryPath`) and the CLI argument expand through
  `UserHome.expandTilde` FIRST, so Foundation never sees a `~`.
- **Children**: `setenv("HOME", …)` — git reads the user's
  `~/.gitconfig`, shells `cd` home, LSP servers resolve `~`.
  `setenv("XDG_CACHE_HOME", "/root/.cache")` keeps caches with the
  file owner: XDG-defaulting children (clangd's index, gopls's build
  cache) must not deposit root-owned files in the user's `~/.cache`.
  `setenv("GIT_CONFIG_GLOBAL", …)` — the shim below.

A root run WITHOUT a resolvable sudo record (`su -`, a login shell, a
container exec, a deleted account) degrades to root's own context:
no HOME rewrite, no user-gitconfig include — only the git ownership
bypass and the badge still apply.

**The honest save (both the root mode's and every user's).**
`FileWriter` — the one atomic write, replacing `String.write` at both
call sites (the editor's `performWrite` and the askpass helper).
Resolve through `PathResolver` (symlinks survive; a dangling link's
TARGET is created — vim semantics; Foundation alone replaces the
link), stage a dot-prefixed 0600 temp in the resolved directory, chown
to the original owner (best-effort: a foreign gid a non-root process
cannot set is skipped, not fatal — the inode replacement never
preserved it anyway), chmod to the original mode (chown first — it
clears setuid/setgid — then chmod restores them), raw `rename()`.
New files keep open(2)'s own umask default — Foundation's exact
new-file semantics, no `umask(0)` dance. Non-regular targets (a FIFO,
a device) are refused. The staged temp is never more exposed than
the file it replaces: 0600 until the chmod widens it to exactly the
original's mode.

ONE policy parameterizes the one writer — the owner enum, which
carries the mode where the mode is enforced, so both off-contract
combinations are INEXPRESSIBLE ("our name, but follow the link" and
"our name, but no enforced mode"): `.preserve` for edited files (the
path is resolved — symlinks are written through, a dangling link's
target is created, vim semantics — and the file keeps its
owner/group/mode — as root, exactly; as a user, best-effort; a NEW
file takes open(2)'s own umask default) and `.current(mode:)` for
swim's OWN names in world-writable `/tmp` — the askpass script (0700)
and the git shim (0600). Preserving the owner on a fixed `/tmp` path
would let a pre-planted file hand ownership — and with it root code
execution through `GIT_ASKPASS` — to any local user; and FOLLOWING
the name there would let a pre-planted symlink redirect the write at
an arbitrary root file (Foundation's old write was accidentally
immune to the link — it replaced the entry). `.current` takes the
name: the rename replaces whatever sits at it, never writes through
it, and the file lands with the mode the case carries.

**The git shim.** Under `sudo` the session points HOME at the
invoking user's, so git would read that user's global config and never
root's own. `GIT_CONFIG_GLOBAL` points at a session shim —
`/tmp/swim-root-gitconfig-<pid>-<uuid>`, 0600 root-owned (unguessable
name: no pre-planting; root-owned: no tampering) — whose content is
the EXISTING global-config files in git's own precedence
(`RootGitShim.includePaths`: root's `~/.config/git/config` and
`~/.gitconfig` first, the invoking user's LAST — its single-valued
keys, the identity, win; `GIT_CONFIG_GLOBAL` replaces BOTH of git's
global locations, so the XDG layout must be re-included or an XDG
user would silently lose their config — a non-DEFAULT
`XDG_CONFIG_HOME` layout is still not discovered: sudo strips the
env, only the default location is probed, such a user's config rides
on whatever their `~/.gitconfig` carries) and nothing else. Root's
home comes from `getpwuid(0)`, not a hardcoded `/root`. The user's
real gitconfig stays the source of truth, included by path, never
copied, never written. The env channel reaches git invocations swim
does not own — hooks, any LSP server that shells out to git (gopls
does). `teardown()` unlinks the shim on the normal exit path
(main.swift's `defer`). A failed install (read-only or full /tmp, a
planted directory at the unguessable name) degrades loudly rather
than silently: the one-shot startup message says so.

**The ownership guard is git's own.** A root-run git trusts a
repository owned by root or by the `SUDO_UID` user and refuses every
other ("detected dubious ownership" — the `SUDO_UID` rule is git's
since 2.36.2, and Ubuntu 22.04's 2.34 carries it as a backport). The
shim adds no `safe.directory` entry. An earlier version of it added
`directory = *`, on the reasoning that this only widened the session
to the invoking user's own repositories — which it did, and to
everyone else's too: any local user could run code as root by
planting a `.git` above a directory somebody opens with `sudo swim`
(`/tmp/.git` covers everything under `/tmp`), because the `git
status` the editor runs there executes that repository's own
configuration — `core.fsmonitor`, hooks — as root. A tree root has to
work in but does not own (a service account's checkout) is the
administrator's explicit decision: `git config --global --add
safe.directory <path>` in root's own gitconfig.

**The table carries no home.** `LSPServers.Spec` splits `paths` into
`systemPaths` + `homeSuffixes` and joins them through
`paths(home:)`; the single production call site
(`Application.setupLSP`) passes `UserHome.path`. The old spelling —
`NSHomeDirectory()` inside `static let` arrays — would freeze `/root`
into the table at first touch under sudo and silently drop the
invoking user's binaries; the parameterization also removes the last
process-state read from SwimCore, which stays pure and testable.

**ONE fingerprint, ONE resolver.** The three stamping
implementations (editor `FileStamp`, the preview's tuple, the
search's `Fingerprint`) collapse into SwimCore's `FileStamp.of` —
resolved through `PathResolver`, so the invariant "stamp path ==
read path == write path" holds by construction; the per-site
nil-policies stay at their sites (the editor skips its W12 guard on
an unstattable file — `:w` recreates, vim semantics; preview and
search treat unstattable as changed, the shared
`FileStamp.changed(onDisk:since:)`).

**The UI signal.** A red `root` badge leading the status bar's right
block (warning-grade, the error color family) — set once by
`Application` from the `RootContext` detect, never per-frame. It is
the ONLY identity signal by design: a one-time startup notice was
considered and rejected — the user typed sudo themselves, so a
one-shot message would explain their own action back to them at the
moment of minimum information value (and it would ride, and could
collide with, the error channel); the badge's value is the AMBIENT
reminder, long after the launch moment has passed. The one thing
that DOES surface at startup is a failure: a git shim that could
not be installed reports itself once through the transient error
line (a degraded function is an error report, not identity — the
same channel any startup error would take).

## Accepted trade-offs

- **The user's binaries and hooks run as root** — LSP servers from
  `~/.cargo/bin`, git hooks of the repositories swim operates on.
  The direct price of the chosen model (the same trade `sudo -E nvim`
  makes); a boundary only if someone else can write into the invoking
  user's home.
- **A language server reads the tree's own configuration as root.**
  git refuses a repository root does not own (above), but a server
  started in such a tree still reads what the tree puts in its way —
  a `pyproject.toml`, a compile database. Open a tree of another
  account with language servers you trust, or not at all.
- **Root commits poison user repos** — a commit made in a user-owned
  repository leaves root-owned `.git/index`, refs, `MERGE_MSG`, which
  can break the user's own git afterwards. Not cheaply fixable
  (privilege-dropping the git children or chown-back sweeps are
  fragile); `sudoedit` — for which swim is an ideal citizen: stateless,
  no swap, no backup files — is the documented path for one's own
  repositories.
- **`git config --global` in the embedded terminal writes the shim**
  and evaporates on exit (GIT_CONFIG_GLOBAL is process-wide by
  design, so the terminal's git works). Edit the real config outside
  a root session.
- **A repository root does not own is refused by git** — the guard is
  git's own, unwidened. A root shell with no `SUDO_UID` (`su -`) meets
  the refusal in the user's own repositories too; the explicit
  `safe.directory` in root's gitconfig is the way in.
- **The post-chown/pre-rename window**: between the chown and the
  rename, the temp (still under its dot-name) is writable by the
  original owner — bounded to parties (the file's owner, the invoking
  sudo user) the whole-editor-as-root trust model already spans.
- **Setuid/setgid bits are preserved** on root-written content (the
  chmod after chown restores them) — vim preserves them too.
- **Hard links break** — the atomic rename is a new inode; an
  in-place write would keep them but lose crash atomicity. xattrs and
  ACLs are not copied. A link retargeted to a different file with
  identical size+mtime slips the fingerprint pre-filter (vim catches
  this via dev/inode tracking — future work, pre-existing
  best-effort class).
- **`XDG_DATA_HOME`/`XDG_STATE_HOME` still default to the user's
  home** under the redirected HOME — no server in the current table
  writes there in stdio mode, but a future one might; revisit at the
  LSP table, not in the bootstrap.
- **A crash orphans the shim** in `/tmp` — 0600, root-owned,
  non-secret content: litter, the same class as the askpass helper,
  which is never unlinked by design.
- **`SSH_AUTH_SOCK`**: default `sudo` strips it (credential routing
  falls back to swim's askpass channel over HTTPS); `sudo -E` keeps
  it — root can drive the user's agent, a feature. `sudo -E` also
  keeps `COLORTERM` (default sudo strips it — truecolor degrades to
  the TERM heuristic; `sudo COLORTERM=truecolor swim` restores it
  without `-E`) — and a user-set `TMPDIR`, which moves the
  fixed-name helpers there: safe under the default sticky `/tmp`; a
  deliberately world-writable non-sticky TMPDIR is self-misconfiguration,
  the same trust boundary as a writable home.
- **Root without `SUDO_USER`** (`su -`, containers): no HOME rewrite,
  no user include — root's own context; the badge is still on, and git
  trusts root-owned repositories only.

## Manual verification (the root-mode checklist)

The uid/gid-preservation branch and the git identity flow are the
two behaviors a non-root test suite cannot execute — they are
verified by hand before a release tag:

- `sudo swim` editing a file owned by another account (a
  `www-data`-owned config): `stat -c '%u:%g %a'` identical before
  and after the save — the load-bearing claim of the whole mode (the
  file does not become root-owned, which a plain
  temp-and-rename write would do).
- A user-owned repository: the git panel resolves (no "dubious
  ownership"), a commit carries the invoking user's identity from
  their gitconfig, and `ls /tmp/swim-root-gitconfig-*` is empty
  after `:qa` (the shim teardown).
- A repository owned by a third account — or a `.git` planted under
  `/tmp`, above the directory `sudo swim` opens: the panel says "not
  a git repo", git's own refusal; nothing of that repository ran.
- LSP discovery from the invoking user's home
  (`~/.local/bin/…`, `~/.cargo/bin/…`) and the terminal's bare `cd`
  landing there.

## Non-goals

- The honest open-failure MESSAGE for unreadable files: the buffer
  entry refuses directories and never stamps a failed read (the
  pre-write guard asks before an overwrite — the data-loss shape is
  closed), but an existing file that cannot be read still opens as an
  empty buffer without a word. Not root-specific; under root reads
  cannot fail.
- Per-save privilege escalation (running unprivileged and escalating
  the write through a helper — the `sudo tee` pattern): a different
  model than the one chosen.
- Preserving hard links, xattrs, ACLs; dev/inode fingerprinting.

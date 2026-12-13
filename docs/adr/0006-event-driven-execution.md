# ADR 0006: Event-driven execution — state on the main actor, events instead of polling

- **Status:** Accepted and carried out, in stages — all of them done: the
  main loop, the terminal input, the LSP client, the git loaders, the
  interactive shell, the end of the heartbeat, and every child process
  through `swift-subprocess`
- **Date:** 2026-12-08 (started); 2026-12-10 (complete)
- **Ships in:** after v0.1.36 (InputReader, TerminalInput, PipeWriter,
  Syscall, LSPWire, LSPClient, LSPTransport, Shell, InteractiveShell,
  BackgroundTask, SpinnerWait, Application)

## Context

The editor ran one synchronous pass every 5 ms on the main thread: wait
for input, drain lock-guarded mailboxes that GCD queues had written,
tick the timers. Three things were wrong with that shape:

- every asynchronous result existed twice — in its producer's state and
  in a `Locked` cell — and was found only at the next poll;
- confinement to a GCD queue is a convention the compiler cannot check:
  `LSPClient.alive` was written from four contexts with no
  synchronization, and nothing flagged it;
- an answer that arrived late needed a ticket to prove it was still
  wanted, and a single-slot mailbox could still lose the current answer
  behind a stale one.

The target agreed with the maintainers: event-driven, state on the main
actor, no polling, no locks, commands processed sequentially without
data races, no busy loops — and simple: Swift Concurrency should do the
work, not annotations that opt out of it. One constraint stayed as it
was: key handlers are synchronous. A key is handled to completion before
anything else touches the editor.

Facts probed on the codebase's toolchain, not assumed. The first stage
(Swift 6.4.1, Linux, on the interim transport — corelibs Foundation's
`Process`):

- a function with no isolation, awaited from the main actor, runs off it
  even when it has no suspension point of its own — the actor stays free;
- a non-blocking write into a full pipe returns a partial count and
  leaves `errno` untouched — `errno` is the call's own only after a
  negative result;
- the main actor is not bound to the main thread: after the first
  suspension its jobs run on the concurrency runtime's threads, which
  keep almost every signal blocked. A child spawned from one inherits
  that mask.

The last stage (Swift 6.4.3, Linux, on `swift-subprocess` 1.0.3):

- a child starts with an empty signal mask whatever thread launches it,
  inherits none of the launcher's descriptors, and its exit is always
  taken — none is left as a zombie; a static-stdlib build links the
  library; the launcher's own SIGTERM handler still works; the main actor
  stays free while a run is awaited;
- `Subprocess.run` and its body closure run on the caller's isolation;
  cancelling the task starts the teardown at once, and the run still
  returns what was collected if the body returns normally; a child that
  exits while the body reads has its I/O cancelled;
- the library does not ignore SIGPIPE — it writes with raw `write(2)`
  loops and leaves the signal to the caller;
- `DispatchSource.makeSignalSource` never fires on Linux; a Dispatch read
  source over a self-pipe does;
- corelibs Foundation has no asynchronous `Process` or `FileHandle` on
  Linux, and its `Process` keeps the three races told below.

## Decision

1. **State lives on the main actor.** Everything that acts on the editor
   is `@MainActor`; a handler is synchronous between its events. A
   result's only copy is where its consumer is.
2. **Blocking input runs on a thread of its own and arrives as a
   stream.** `InputReader` reads the terminal's keys — the one thread the
   editor starts itself, so that a signal or a quit is seen even while
   the parser is parked inside a sequence. Children are the library's
   (6). One consumer per stream, in order — never a task per chunk.
3. **Heavy work leaves the actor by `@concurrent`.** `LSPWire`'s decode
   and frame functions, `Shell.run`, every background task's work; the
   state they come back to is re-read after the await. The attribute
   holds in every language mode (without it, under
   `NonisolatedNonsendingByDefault`, they would stay on the caller,
   silently), and a test pins what it promises: a job
   queued on the main actor before the decode must get in before the
   decode returns. The server on the other end is not trusted either —
   the codec refuses, where the wire ends, the lengths and positions
   that once trapped the editor further in.
4. **The editor never blocks on a child's pipe.** `LSPTransport` frames
   each message off the main actor and ONE writer hands the frames to
   library in queue order; a write that fails ends the transport, so a
   half-open server (input closed, output held) does not sit ready
   forever. `Shell` has no synchronous form at all: a caller awaits it
   inside a window action or a background task, and the main actor stays
   free.
5. **An asynchronous answer names its question.** The application keeps
   the id of the `gd` question it waits for and clears it on any key; an
   answer to another question is dropped. No ticket clock, no
   continuation.
6. **Every child starts through `swift-subprocess`.** Git, `/bin/sh`,
   the credential-asking git session, the language servers — one
   library for both platforms, the Swift project's own (1.0.3 pinned in
   `Package.resolved`). It owns the platform code: the spawn with an
   empty signal mask, the pipes, the exit, the teardown.
   `ChildProcess.swift` holds only the editor's policy: a process group
   of the child's own, the session stop (SIGTERM to that group, so what
   the child spawned goes with it, a second's grace, SIGKILL), the app
   locale in the environment, the exit code in the encoding the callers
   read.
7. **`nonisolated` is for stateless descriptor primitives only.** Nothing
   opts out of isolation to reach state. One EINTR rule
   (`Syscall.uninterrupted`) instead of five hand-rolled loops — and one
   whole-buffer write loop over it (`Syscall.writeAll`) behind the
   terminal's output, the credential FIFO and a save's staged file.
8. **One action per window at a time.** A key whose own command takes
   time does not hold the key for it: it starts the window's action
   (`Window.act`) and returns. While it runs the window takes no keys:
   what a key would act on is being changed right now, and the keys
   typed meanwhile are dropped — silently: a short action shows no busy
   sign (the known limits below).
   Kept and replayed, they would land on the rebuilt list with the cursor
   on another row (a double-press of a discard would take two rows), and
   a quit among them would land outside the key loop: both were built,
   both bit, and both went. A landing that opens a new surface checks
   that the window is shown as it was when the key was pressed.
9. **Nothing polls and no timer runs while the editor is idle.** Keys,
   terminal resizes, termination signals and every landed result are
   events, and each ends in one repaint. The only timers in the editor's
   own code are the animated waits (`SpinnerWait`), and they run only
   while something waits. Two tickers outside that code are the
   runtime's, not work: libdispatch's pool monitor (once a second) and
   the process library's one-second sleep per running child — whatever
   the editor is doing, and whether or not something waits.

## Alternatives considered

- **An actor per LSP client with an ordered mailbox** — an `AsyncStream`
  inbox, `nonisolated` senders, a readiness mirror updated by events,
  `gd` through a cancellable continuation. Correct, and all of it
  bridge: nine senders, a second copy of the readiness state, two forms
  of `stop()`, three isolation crossings per frame. The owner reads that
  state synchronously in eleven places, which is the argument for where
  it should live.
- **Protocol state on the main actor, decoding included** — the simplest
  of all, and it moves megabytes of JSON parsing onto the UI actor: a
  regression against the old queue. Offloading it needs either two
  parses of a frame or a Sendable JSON tree; awaiting a pure function
  needs neither.
- **Keeping the GCD serial queue and replacing only the mailboxes** —
  leaves the unverifiable confinement, the class the `alive` race came
  from.
- **Async handlers awaiting the actor directly** — suspension points
  inside the key funnel give up "a key is handled to completion", and
  `Application.init`, where the first server starts, cannot await.
- **`posix_spawn` with signal attributes instead of `Process`** —
  replacing Foundation's process layer on two platforms for one
  attribute. The interim went the other way: the fences went into
  `Process.spawn()`. The final form of the same alternative is next.
- **The editor's own process boundary** — `posix_spawn` with attributes
  and its own `waitpid`, what the interim said the editor should one day
  own. Rejected: `pipe2` and `addchdir_np` are invisible to Swift's
  `Glibc` without `-Xcc -D_GNU_SOURCE`, macOS can be neither compiled nor
  tested where the editor is developed, and the boundary would be the
  editor's to keep correct on two platforms for good. `swift-subprocess`
  is the Swift project's own, 1.0 since August 2026, with its suite run
  on Ubuntu and macOS; it already owns the spawn, the pipes, the exit
  and the teardown.
- **corelibs `Process` made asynchronous by hand** — a thread per run, or
  a continuation over its exit notices. No asynchronous `Process` exists
  on Linux, the main actor would be held for a child's life without one,
  and the three races below would stay.
- **Dispatch signal sources for SIGWINCH and the termination signals** —
  the platform's own shape, no self-pipe. Probed: never fires on Linux.
  The self-pipe stays; what reads it is a Dispatch read source, so a
  signal is an event like any other.
- **Keeping the 5 ms heartbeat for the few remaining polls** — the idle
  cost (3–4.5 % of a core, measured) for a mechanism that can hide a
  missing event: a result nobody polls is found late, and nothing says
  so. Every poll became an event instead; a missing one is now a visible
  bug, not a slow editor.

`ARCHITECTURE.md` once recorded why actors were rejected for the LSP
client: the consumer is synchronous, and a task per chunk does not keep
frame order. Both still hold. The design answers them without an actor:
nothing in a handler awaits, and one task consumes one ordered stream.

## Consequences

- No polling, no lock, no queue and no thread of the editor's own around
  processes. Measured on the real binary: idle CPU went from 3–4.5 % of a
  core (the heartbeat) to 0.00 %; key latency from about 5.5 ms (the
  loop slept in 5 ms steps) to a median of 0.75 ms.
- The late-`gd` hazard is closed — every answer is its own delivery
  naming its own question (the gd matrix's `double-gd-reverse`, red since
  the hazard was found, is green). A `didOpen`'s serialization leaves the
  main actor as well, which the old design never did.
- **A regression of the migration itself was found and closed.** When the
  loop stopped running on the main thread, every child spawned from a
  handler inherited a blocked signal mask: `SIGTERM`, `SIGINT`, `SIGCHLD`
  and the rest. `terminate()` no longer killed such a server. The
  interim restored in `Process.spawn()` what the main thread used to give
  by accident; the library gives it now. The gd matrix's
  `server-signal-mask` pins it on the real binary.
- **The three races in corelibs Foundation's `Process` on Linux** were
  found by the test suite freezing for eight seconds in three of four
  runs. A child inherited the launching thread's blocked signal mask (the
  finding above); two launches overlapping made children inherit one
  another's descriptors, another process's exit notice included; and the
  exit notice itself could be lost on its way to Foundation's manager
  thread, holding every `waitUntilExit()` until some later launch. The
  interim fenced all three at the boundary (`Process.spawn()` launched
  one child at a time with an empty mask and close-on-exec pipes,
  `Process.exitStatus()` took the exit from the kernel). None of that
  code is left: each fact is a property of the library, pinned by a test
  on the real binary (`ShellTests`, `LSPTransportTests`).
- **A stop is a cancellation.** Cancelling the run ends the process the
  polite way — SIGTERM to the child and its process group, a second's
  grace, SIGKILL — and a process that ignores the term still dies. Quitting
  stops every language server and waits until they are gone before the
  terminal is let go.
- **End of input is the stream's end alone.** `Key.parse` answers a byte
  with no key as `.unknown`. Taken for `nil`, a stray byte (Ctrl+Space,
  Ctrl+]) would read as the terminal's end, and the editor would leave
  on it; the reader's first version did, and an independent review of
  the migration caught it.
- **Keys typed during an action are dropped.** The window takes keys
  again only on what the action changed (the git panel's mutating
  actions end on the fresh status list), and the next press acts on
  that.
- **The costs are the library's own.** The toolchain floor moved from
  Swift 6.0 to 6.2 (Xcode 26 on macOS); the Linux release binary is
  built on Amazon Linux 2023, so its baseline is glibc 2.34 (it was
  2.26); and a binary built for macOS 13 reaches Swift 6.2's `Span`
  through `libswiftCompatibilitySpan.dylib`, which macOS 13–15 do not
  carry in the system. That library travels in the release archive next
  to the binary (`scripts/macos-rpath-libs.sh`); without it the binary
  dies at launch there, and a CI runner — which has Xcode — cannot see
  it. macOS itself is verified only in CI: the release workflow runs the
  unit suite and both matrices on a real Mac before publishing.
- **Left as it is, knowingly.** Quitting in the gap between the two
  commands of one action (`D` on a staged rename restores the old path,
  then removes the new one) leaves both on disk: nothing is lost, and the
  next `D` on the row finishes it. The command line has no single owner:
  a credential prompt may arm while another window owns the line. Frames
  are not coalesced — each event repaints once, and the renderer diffs
  cells.
- **One ordering rule across two tasks.** Newest-wins works within a
  `BackgroundTask`, not across two of one window. `BackgroundTask.generation`
  is the one rule: the task that lands compares the other's generation
  with what it captured when it began. It replaced two hand-rolled
  counters (the panel's request clock, the search's freshness epoch) and
  a third that guarded a call with one caller.
- **The suite is the gate on a shared runner, and it was made fit for
  one.** Re-verified under artificial CPU load, after an earlier "10 of
  10" turned out to be a lucky sample: timing tests failed, and one run
  was killed by SIGPIPE. The signal was a real hole. The library writes
  into a child's pipe with raw `write(2)` and relies on the editor's
  process-wide ignore in `main.swift`; the Swift test tools reset the
  disposition at startup, so a test process has it only where a suite
  installs it. Now every suite that may reach such a write does. The
  bounds were the machine's speed dressed as contracts: a stop test's
  server lives a minute on its own and the stop must end the run in
  under fifty seconds, and every wait takes one deadline.
- **No command has a timeout.** A child that never answers keeps its
  wait open — at boot the first frame, in a window its action — until
  it ends or the window is closed; the global hotkeys work throughout.
  Keys typed during a long action are dropped without an indicator.

import Foundation

/// Restartable one-slot background work whose result arrives as an event:
/// `start` runs the work off the main actor and hands the finished result to
/// its owner there — once, or not at all when a newer request superseded it.
///
/// Restart semantics — the newest request wins, and eras never mix:
///
/// - a `start` while work runs replaces the queued request (bursts coalesce
///   into the latest one), and when the running work finishes, its result is
///   dropped in favour of running the queued request. At most one request is
///   in flight, so a late completion of superseded work physically cannot
///   clobber a fresher result.
///
/// This is snapshot semantics — the right shape for refresh-style pipelines
/// (git status, diffs, search, stats). A result nobody delivers is never
/// stored: the slot holds requests, not answers.
///
/// State lives on the main actor, like everything that acts on the editor.
@MainActor
final class BackgroundTask<T: Sendable> {
    private struct Request {
        // `@concurrent`: the work runs on the generic executor whatever
        // the language mode, so a slow closure never parks the actor its
        // result comes back to.
        let work: @concurrent @Sendable () async -> T
        let deliver: @MainActor (T) -> Void
    }

    private var queued: Request?
    private var running = false

    /// How many requests this task has taken. Two tasks of one window
    /// order themselves with it: the one that lands compares the
    /// other's generation with what it captured when it began, and
    /// drops what is no longer current. Newest-wins works within a
    /// task, not across two.
    private(set) var generation = 0

    init() {}

    /// Queues `work` and runs it as soon as nothing else of this task is in
    /// flight; its result goes to `deliver` on the main actor — unless a
    /// newer `start` superseded it meanwhile.
    func start(_ work: @escaping @concurrent @Sendable () async -> T,
               delivering to: @escaping @MainActor (T) -> Void) {
        generation &+= 1
        queued = Request(work: work, deliver: to)
        if !running { run() }
    }

    /// Takes the queued request, or finishes the lineage when nothing is
    /// queued. `running` stays true across a hand-off (a result dropped in
    /// favour of the next request), preserving the one-in-flight invariant.
    private func run() {
        guard let request = queued else {
            running = false
            return
        }
        queued = nil
        running = true
        Task { @MainActor [self] in
            let value = await request.work()
            if queued == nil {
                request.deliver(value)
            }       // superseded meanwhile: dropped, the newer request runs next
            run()
        }
    }
}

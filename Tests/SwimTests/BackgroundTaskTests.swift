import Foundation
import Testing
@testable import Swim

/// Blocks the calling thread for `seconds` — what slow work looks like
/// (git taking its time). `Thread.sleep` is unavailable inside async
/// work; a timed semaphore wait is not.
private func stall(_ seconds: Double) {
    _ = DispatchSemaphore(value: 0).wait(timeout: .now() + seconds)
}

/// Blocks the calling thread until the gate is signalled. A synchronous
/// function like `stall`, for the same reason: macOS refuses a blocking
/// wait written DIRECTLY inside async work ("unavailable from
/// asynchronous contexts") — Linux compiles it, so only a Mac sees it.
private func held(by gate: DispatchSemaphore) {
    gate.wait()
}

/// Contracts of `BackgroundTask`'s restart semantics, now that its result
/// arrives as an event on the main actor. Slow work stands in for git; only
/// the ordering between separate `start` calls is asserted (one request in
/// flight ⇒ a deterministic hand-off).
@MainActor
@Suite struct BackgroundTaskTests {

    /// What the task delivered, in order.
    private final class Landing<T> {
        var values: [T] = []
        func deliver(_ value: T) { values.append(value) }
    }

    @Test func singleRunDeliversExactlyOnce() async {
        let landing = Landing<Int>()
        let task = BackgroundTask<Int>()
        task.start({ 42 }, delivering: { landing.deliver($0) })
        let landed = await eventually { landing.values == [42] }
        #expect(landed)
        // Nothing else arrives later: a result is delivered, never stored.
        try? await Task.sleep(for: .milliseconds(100))
        #expect(landing.values == [42])
    }

    @Test func supersededResultIsDropped() async {
        // Slow old work A, restart with fast B while A runs — only B may be
        // delivered, no matter when A completes.
        let landing = Landing<String>()
        let task = BackgroundTask<String>()
        task.start {
            stall(0.3)
            return "stale-A"
        } delivering: { landing.deliver($0) }
        try? await Task.sleep(for: .milliseconds(50))     // A is provably running
        task.start({ "fresh-B" }, delivering: { landing.deliver($0) })
        let landed = await eventually { landing.values == ["fresh-B"] }
        #expect(landed)
        // And nothing arrives later from A either.
        try? await Task.sleep(for: .milliseconds(400))
        #expect(landing.values == ["fresh-B"])
    }

    @Test func restartBurstCoalescesToLatest() async {
        // A runs; B, C, D queue behind it — only the latest (D) ever executes
        // after A; B and C are dropped before starting.
        let landing = Landing<Int>()
        let task = BackgroundTask<Int>()
        task.start {
            stall(0.3)
            return 0
        } delivering: { landing.deliver($0) }
        try? await Task.sleep(for: .milliseconds(50))
        task.start({ 1 }, delivering: { landing.deliver($0) })
        task.start({ 2 }, delivering: { landing.deliver($0) })
        task.start({ 3 }, delivering: { landing.deliver($0) })
        let landed = await eventually { landing.values == [3] }
        #expect(landed)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(landing.values == [3])
    }

    @Test func freshStartAfterDeliveryRunsImmediately() async {
        // The lineage ends with its delivery: the next start is a new run,
        // delivered on its own.
        let landing = Landing<Int>()
        let task = BackgroundTask<Int>()
        task.start({ 1 }, delivering: { landing.deliver($0) })
        let first = await eventually { landing.values == [1] }
        #expect(first)
        task.start({ 2 }, delivering: { landing.deliver($0) })
        let second = await eventually { landing.values == [1, 2] }
        #expect(second)
    }

    @Test func workLeavesTheMainActorFree() async {
        // The contract the whole event model rests on: slow work parks no
        // main-actor job. The work cannot finish before a job on the main
        // actor releases it — had the work run on the actor, that job could
        // never get in and the result would never land. The LSP wire's
        // `decodingLeavesTheMainActorFree` pins the same premise.
        let gate = DispatchSemaphore(value: 0)
        let landing = Landing<String>()
        let task = BackgroundTask<String>()
        task.start({ held(by: gate); return "released" }, delivering: { landing.deliver($0) })
        _ = Task { @MainActor in gate.signal() }
        let landed = await eventually { landing.values == ["released"] }
        #expect(landed)
    }

    /// Two tasks of one window order themselves with the generation: it
    /// counts every request taken, whatever delivering did with the
    /// superseded ones.
    @Test func generationCountsEveryRequest() async {
        let landing = Landing<Int>()
        let task = BackgroundTask<Int>()
        #expect(task.generation == 0)
        task.start({ stall(0.2); return 0 }, delivering: { landing.deliver($0) })
        task.start({ 1 }, delivering: { landing.deliver($0) })     // superseded, never runs
        task.start({ 2 }, delivering: { landing.deliver($0) })
        #expect(task.generation == 3)
        let landed = await eventually { landing.values == [2] }
        #expect(landed)
        #expect(task.generation == 3)
    }
}

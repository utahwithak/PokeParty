import Testing
@testable import PokeParty

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct CoachingTasksTests {
    @Test func `Stopping cancels every advice kind and prevents publication`() async throws {
        let tasks = CoachingTasks()
        tasks.startSession()
        var published: [Int] = []
        var pending: [(AdviceGate, Task<Void, Never>)] = []
        for kind in CoachingTasks.Kind.allCases {
            let gate = AdviceGate()
            let pendingTask = tasks.submit(kind, operation: {
                let value = await gate.wait()
                await gate.recordCancellation(Task.isCancelled)
                return value
            }, apply: { published.append($0) })
            let task = try #require(pendingTask)
            await gate.waitUntilStarted()
            pending.append((gate, task))
        }
        tasks.stopSession()
        for (gate, task) in pending {
            // This operation ignores cancellation until explicitly released.
            await gate.release(42)
            await task.value
            #expect(await gate.wasCancelled == true)
        }
        #expect(published.isEmpty)
        #expect(tasks.submit(.shield, operation: { 1 }, apply: { published.append($0) }) == nil)
    }

    @Test func `Restarting rejects an old session result after the new result arrives`() async throws {
        let tasks = CoachingTasks()
        tasks.startSession()
        var published: [Int] = []
        let old = AdviceGate()
        let oldPending = tasks.submit(.shield, operation: { await old.wait() },
                                                apply: { published.append($0) })
        let oldTask = try #require(oldPending)
        await old.waitUntilStarted()
        tasks.stopSession()
        tasks.startSession()
        let currentPending = tasks.submit(.shield, operation: { 2 }, apply: { published.append($0) })
        let current = try #require(currentPending)
        await current.value
        await old.release(1)
        await oldTask.value
        #expect(published == [2])
        tasks.stopSession()
    }

    @Test func `A newer request replaces only advice of the same kind`() async throws {
        let tasks = CoachingTasks()
        tasks.startSession()
        var published: [Int] = []
        let old = AdviceGate()
        let independent = AdviceGate()
        let oldPending = tasks.submit(.switchAdvice, operation: { await old.wait() },
                                                apply: { published.append($0) })
        let oldTask = try #require(oldPending)
        let independentPending = tasks.submit(.shield, operation: { await independent.wait() },
                                                        apply: { published.append($0) })
        let independentTask = try #require(independentPending)
        await old.waitUntilStarted()
        await independent.waitUntilStarted()
        let currentPending = tasks.submit(.switchAdvice, operation: { 2 }, apply: { published.append($0) })
        let current = try #require(currentPending)
        await current.value
        await independent.release(3)
        await independentTask.value
        await old.release(1)
        await oldTask.value
        #expect(published == [2, 3])
        tasks.stopSession()
    }

    @Test func `A new battle invalidates work without ending the capture session`() async throws {
        let tasks = CoachingTasks()
        let sessionID = tasks.startSession()
        var published: [Int] = []
        let old = AdviceGate()
        let oldPending = tasks.submit(.endgame, operation: { await old.wait() },
                                                apply: { published.append($0) })
        let oldTask = try #require(oldPending)
        await old.waitUntilStarted()
        tasks.cancelAll()
        #expect(tasks.sessionID == sessionID)
        let currentPending = tasks.submit(.endgame, operation: { 2 }, apply: { published.append($0) })
        let current = try #require(currentPending)
        await current.value
        await old.release(1)
        await oldTask.value
        #expect(published == [2])
        tasks.stopSession()
    }
}

/// A controllable worker that deliberately ignores cancellation until released.
private actor AdviceGate {
    private let started = AsyncStream<Void>.makeStream()
    private var continuation: CheckedContinuation<Int, Never>?
    private(set) var wasCancelled: Bool?

    func wait() async -> Int {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            started.continuation.yield(())
        }
    }

    func waitUntilStarted() async {
        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()
    }

    func release(_ value: Int) {
        continuation?.resume(returning: value)
        continuation = nil
    }

    func recordCancellation(_ cancelled: Bool) {
        wasCancelled = cancelled
    }
}

import Testing
@testable import PokeParty

@Suite(.timeLimit(.minutes(1)))
struct DetachedWorkTests {
    @Test func `Returns the worker result without cancelling it`() async {
        let result = await runDetached {
            (value: 42, cancelled: Task.isCancelled)
        }
        #expect(result.value == 42)
        #expect(!result.cancelled)
    }

    @Test func `Cancelling the caller reaches an in-flight worker`() async {
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let caller = Task {
            await runDetached {
                started.continuation.yield(())
                var iterator = release.stream.makeAsyncIterator()
                _ = await iterator.next()
                return Task.isCancelled
            }
        }
        defer {
            release.continuation.finish()
            started.continuation.finish()
            caller.cancel()
        }

        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()
        caller.cancel()
        // Also release a worker that incorrectly missed cancellation, so the
        // regression produces a failed assertion instead of a hanging test.
        release.continuation.yield(())
        #expect(await caller.value)
    }

    @Test func `An already cancelled caller also cancels its worker`() async {
        let cancelled = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let caller = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await runDetached {
                await withTaskCancellationHandler {
                    var iterator = release.stream.makeAsyncIterator()
                    _ = await iterator.next()
                    return Task.isCancelled
                } onCancel: {
                    cancelled.continuation.yield(())
                }
            }
        }
        defer {
            release.continuation.finish()
            cancelled.continuation.finish()
            caller.cancel()
        }

        // Wait for cancellation itself: the worker can start before the
        // forwarding handler is registered, so a start notification isn't enough.
        var iterator = cancelled.stream.makeAsyncIterator()
        #expect(await iterator.next() != nil)
        release.continuation.yield(())
        #expect(await caller.value)
    }
}

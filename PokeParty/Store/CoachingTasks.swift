import Foundation

/// Owns background advice for one live session. Each kind keeps only its latest request.
@MainActor
final class CoachingTasks {
    enum Kind: CaseIterable, Hashable { case shield, pick, switchAdvice, endgame }

    private struct Entry {
        let id: UUID
        let task: Task<Void, Never>
    }

    private var entries: [Kind: Entry] = [:]
    private(set) var sessionID: UUID?

    @discardableResult
    func startSession() -> UUID {
        cancelAll()
        let id = UUID()
        sessionID = id
        return id
    }

    func stopSession() {
        sessionID = nil
        cancelAll()
    }

    /// Invalidates pending advice without ending the capture session.
    func cancelAll() {
        let pending = entries.values.map(\.task)
        entries.removeAll()
        for task in pending { task.cancel() }
    }

    @discardableResult
    func submit<Result: Sendable>(
        _ kind: Kind,
        operation: @escaping @concurrent @Sendable () async -> Result,
        apply: @escaping @MainActor (Result) -> Void
    ) -> Task<Void, Never>? {
        guard let sessionID else { return nil }
        entries[kind]?.task.cancel()
        let id = UUID()
        let task = Task { [weak self] in
            let result = await runDetached(priority: .userInitiated, operation)
            guard let self, self.sessionID == sessionID, self.entries[kind]?.id == id else { return }
            self.entries[kind] = nil
            guard !Task.isCancelled else { return }
            apply(result)
        }
        entries[kind] = Entry(id: id, task: task)
        return task
    }
}

import Foundation

extension GlassesRuntime {
    private func openHistory() -> Task<SpeechHistory, Error> {
        if let history { return history }
        let directory = historyDirectory
        let task = Task.detached(priority: .utility) { try SpeechHistory.open(directory: directory) }
        history = task
        return task
    }

    public func conversations(kind: Conversation.Kind? = nil) async throws -> [Conversation] {
        await historyWrite?.value
        try Task.checkCancellation()
        do {
            let store = try await openHistory().value
            return try await store.list(kind: kind)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            history = nil
            throw HistoryError.unavailable
        }
    }

    public func deleteConversation(_ id: UUID) async throws {
        await historyWrite?.value
        guard !isLiveConversation(id) else { throw HistoryError.stillActive }
        let store = try await openHistory().value
        if let kind = try await store.delete(id) { historyUpdated(kind) }
    }

    /// Preserve the runtime's event order without making Bluetooth wait for SwiftData.
    func archive(_ kind: Conversation.Kind, _ write: @escaping @Sendable (SpeechHistory) async throws -> Bool) {
        let store = openHistory()
        let preceding = historyWrite
        historyWrite = Task { [weak self] in
            await preceding?.value
            do {
                if try await write(store.value) { await self?.historyUpdated(kind) }
            } catch { await self?.historyFailed() }
        }
    }

    private func historyFailed() {
        history = nil
        report("A conversation couldn’t be saved. Check your iPhone storage.")
    }

    private func historyUpdated(_ kind: Conversation.Kind) {
        state.historyRevision[kind, default: 0] &+= 1
        publish()
    }

    private func isLiveConversation(_ id: UUID) -> Bool {
        // A Life Log entry can still receive final text after releasing its microphone.
        lifeLog?.audio.id == id || AudioFeature.allCases.contains { audio?.current($0)?.id == id }
    }
}

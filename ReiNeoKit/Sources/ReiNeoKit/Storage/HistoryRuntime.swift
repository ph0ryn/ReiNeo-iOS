import Foundation

extension GlassesRuntime {
    private func openHistory() -> Task<SpeechHistory, Error> {
        if let history { return history }
        let directory = historyDirectory
        let task = Task.detached(priority: .utility) { try SpeechHistory.open(directory: directory) }
        history = task
        return task
    }

    public func conversations() async throws -> [Conversation] {
        await historyWrite?.value
        do {
            let store = try await openHistory().value
            return try await store.list()
        } catch {
            history = nil
            throw HistoryError.unavailable
        }
    }

    public func deleteConversation(_ id: UUID) async throws {
        await historyWrite?.value
        guard !isLiveConversation(id) else { throw HistoryError.stillActive }
        let store = try await openHistory().value
        try await store.delete(id)
        historyUpdated()
    }

    /// Preserve the runtime's event order without making Bluetooth wait for SwiftData.
    func archive(_ write: @escaping @Sendable (SpeechHistory) async throws -> Void) {
        let store = openHistory()
        let preceding = historyWrite
        historyWrite = Task { [weak self] in
            await preceding?.value
            do {
                try await write(store.value)
                await self?.historyUpdated()
            } catch { await self?.historyFailed() }
        }
    }

    private func historyFailed() {
        history = nil
        report("A conversation couldn’t be saved. Check your iPhone storage.")
    }

    private func historyUpdated() {
        state.historyRevision &+= 1
        publish()
    }

    private func isLiveConversation(_ id: UUID) -> Bool {
        // A Life Log entry can still receive final text after releasing its microphone.
        lifeLog?.audio.id == id || AudioFeature.allCases.contains { audio?.current($0)?.id == id }
    }
}

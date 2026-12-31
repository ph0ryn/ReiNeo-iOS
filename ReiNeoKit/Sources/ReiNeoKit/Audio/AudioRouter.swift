import Foundation

/// One glasses microphone per connection. All mutations happen within GlassesRuntime.
final class AudioRouter {
    struct Start {
        let session: AudioSession
        let ended: [AudioSession]
        let duplicate: Bool
    }

    private struct Consumer {
        let session: AudioSession
        var listening = true
        var paused = false
        var feed: AudioFeed?
    }

    let connection: UUID
    private let capacity: Int
    private var consumers: [AudioFeature: Consumer] = [:]
    private(set) var owner: AudioSession?

    init(connection: UUID, capacity: Int = 100) {
        self.connection = connection
        self.capacity = capacity
    }

    deinit { for consumer in consumers.values { consumer.feed?.close() } }

    func current(_ feature: AudioFeature) -> AudioSession? { consumers[feature]?.session }

    /// The dependency survives stopListening while the assistant waits for a reply.
    func sharedInput(of feature: AudioFeature) -> AudioSession? {
        guard let consumer = current(feature), consumer != owner else { return nil }
        return owner
    }

    func hasSubscriber(to source: AudioSession) -> Bool {
        source == owner && consumers.values.contains { $0.session != source && $0.feed?.isOpen == true }
    }

    func feed(_ key: AudioSession) -> AudioFeed? {
        guard current(key.feature) == key else { return nil }
        return consumers[key.feature]?.feed
    }

    func allocation(
        for feature: AudioFeature, sharing: AudioFeature? = nil, approved: AudioSession? = nil
    ) throws(AudioConflict) -> AudioPolicy.Allocation {
        let available = owner.map { consumers[$0.feature]?.paused == false } ?? false
        return try AudioPolicy.decide(
            feature, owner: owner, sharing: sharing, available: available, approved: approved)
    }

    func start(
        _ feature: AudioFeature, sharing: AudioFeature? = nil, approved: AudioSession? = nil
    ) throws -> Start {
        if let existing = current(feature), let owner,
            existing == owner && sharing == nil || existing != owner && sharing == owner.feature
        {
            return Start(session: existing, ended: [], duplicate: true)
        }
        let allocation = try allocation(for: feature, sharing: sharing, approved: approved)
        var removed: [AudioSession] = []
        let key = AudioSession(connection: connection, feature: feature)
        switch allocation {
        case .replace:
            if let previous = owner { removed = end(previous) }
            owner = key
        case .acquire: owner = key
        case .share: break
        }
        consumers[feature] = Consumer(session: key, feed: AudioFeed(capacity: capacity))
        return Start(session: key, ended: removed, duplicate: false)
    }

    @discardableResult func end(_ key: AudioSession) -> [AudioSession] {
        guard current(key.feature) == key else { return [] }
        if owner == key {
            let affected = consumers.values.map(\.session)
            close()
            return affected
        }
        consumers.removeValue(forKey: key.feature)?.feed?.close()
        return [key]
    }

    func close() {
        for consumer in consumers.values { consumer.feed?.close() }
        consumers.removeAll()
        owner = nil
    }

    /// The last sample has arrived. Only the sole consumer may keep the queue
    /// open to drain pending samples and wait for a final transcript.
    func releaseInput(_ key: AudioSession) -> Bool {
        guard owner == key, consumers.count == 1, feed(key) != nil else { return false }
        consumers[key.feature] = nil
        owner = nil
        return true
    }

    func pause(_ key: AudioSession) {
        guard current(key.feature) == key else { return }
        consumers[key.feature]?.paused = true
        refresh()
    }

    func resume(_ key: AudioSession) {
        guard current(key.feature) == key else { return }
        consumers[key.feature]?.paused = false
        refresh()
    }

    func stopListening(_ key: AudioSession) {
        guard current(key.feature) == key else { return }
        consumers[key.feature]?.listening = false
        refresh()
    }

    func listen(_ key: AudioSession) {
        guard current(key.feature) == key else { return }
        consumers[key.feature]?.listening = true
        refresh()
    }

    private func refresh() {
        guard let owner else { return }
        let active = consumers[owner.feature]?.paused == false
        for (feature, consumer) in consumers {
            if active && !consumer.paused && consumer.listening {
                if consumer.feed == nil { consumers[feature]?.feed = AudioFeed(capacity: capacity) }
            } else {
                consumer.feed?.close()
                consumers[feature]?.feed = nil
            }
        }
    }

    @discardableResult
    func forward(
        _ data: Data, from source: AudioSession,
        now: ContinuousClock.Instant = .now, activity: VoiceActivity? = nil
    ) -> [AudioSession] {
        guard source == owner, !data.isEmpty else { return [] }
        var failed: [AudioSession] = []
        for (feature, consumer) in consumers {
            guard let feed = consumer.feed else { continue }
            if !feed.send(data, at: now, activity: activity) {
                failed.append(consumer.session)
                consumers[feature]?.feed = nil
                consumers[feature]?.listening = false
            }
        }
        return failed
    }
}

import Foundation

public enum SystemSetup: Sendable, Equatable {
    case unavailable, available, scheduled
    case presenting(Peer)
    case managed, authorizationRequired
    case verificationRequired(Peer)

    public var waitingForPicker: Bool {
        if case .presenting = self { return true }
        return false
    }

    public var requiresSelection: Bool {
        switch self {
        case .authorizationRequired, .verificationRequired: true
        default: false
        }
    }

    var hasAuthorizedAccessory: Bool {
        switch self {
        case .managed, .verificationRequired: true
        default: false
        }
    }
}

extension GlassesRuntime {
    private static let pendingMigration = "accessory.setupRequested"
    private static let systemAccessory = "accessory.managed"
    private static let revokedAccessory = "accessory.revoked"
    private static let accessRemovedMessage =
        "iOS removed access to these glasses. Use Find Nearby Glasses to authorize them again."

    func clearSystemSetup(for id: UUID) {
        for key in [Self.pendingMigration, Self.systemAccessory, Self.revokedAccessory]
        where defaults.string(forKey: key) == id.uuidString {
            defaults.removeObject(forKey: key)
        }
        state.systemSetup = .unavailable
        state.hasClassicIdentifier = nil
    }

    /// Migration has to be presented before this process creates a CBCentralManager.
    /// A Bluetooth restoration launch must never wait for a scene or an onscreen picker.
    func restoreSystemSetup(_ saved: Registration, allowMigration: Bool) {
        state.hasClassicIdentifier = nil
        guard saved.confirmed else {
            state.systemSetup = .unavailable
            return
        }
        if defaults.string(forKey: Self.revokedAccessory) == saved.id.uuidString {
            state.systemSetup = .authorizationRequired
            state.connection = .disconnected(saved.name)
            publish()
        } else if defaults.string(forKey: Self.systemAccessory) == saved.id.uuidString {
            state.systemSetup = .managed
        } else if defaults.string(forKey: Self.pendingMigration) == saved.id.uuidString {
            if allowMigration {
                state.systemSetup = .presenting(.init(id: saved.id, name: saved.name))
                state.connection = .disconnected(saved.name)
                // The initial foreground scene may go away before it becomes active.
                migrationDeadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(8)) } catch { return }
                    await self?.deferAccessoryMigration(id: saved.id)
                }
                publish()
            } else {
                state.systemSetup = .scheduled
            }
        } else {
            state.systemSetup = .available
        }
    }

    public func scheduleAccessoryMigration(_ wanted: Bool) {
        guard active, !state.unlinking, let registeredPeer,
            state.systemSetup == .available || state.systemSetup == .scheduled
        else { return }
        if wanted {
            defaults.set(registeredPeer.uuidString, forKey: Self.pendingMigration)
        } else {
            defaults.removeObject(forKey: Self.pendingMigration)
        }
        state.systemSetup = wanted ? .scheduled : .available
        publish()
    }

    public func beginAccessoryMigration(id: UUID) -> Bool {
        guard !Task.isCancelled, migrationDeadline != nil, case .presenting(let peer) = state.systemSetup,
            peer.id == id else { return false }
        migrationDeadline?.cancel()
        migrationDeadline = nil
        return true
    }

    private func deferAccessoryMigration(id: UUID) {
        guard !Task.isCancelled, migrationDeadline != nil, case .presenting(let peer) = state.systemSetup,
            peer.id == id else { return }
        migrationDeadline = nil
        state.systemSetup = .scheduled
        reconnect()
    }

    public func completeAccessoryMigration(id: UUID, authorized: Bool) {
        guard !Task.isCancelled, case .presenting(let peer) = state.systemSetup, peer.id == id else { return }
        migrationDeadline?.cancel()
        migrationDeadline = nil
        defaults.removeObject(forKey: Self.pendingMigration)
        state.systemSetup = .available
        if authorized { confirmSystemAccessory(id) }
        reconnect()
    }

    public func confirmSystemAccessory(_ id: UUID) {
        guard registeredPeer == id, !state.systemSetup.waitingForPicker else { return }
        defaults.removeObject(forKey: Self.pendingMigration)
        defaults.removeObject(forKey: Self.revokedAccessory)
        defaults.set(id.uuidString, forKey: Self.systemAccessory)
        state.systemSetup = .managed
        publish()
    }

    public func reconcileSystemAccessories(
        _ authorized: Set<UUID>, withClassicIdentifier classic: Set<UUID> = []
    ) {
        if let peer = state.incompletePairing {
            let next: SystemSetup = authorized.contains(peer.id) ? .verificationRequired(peer) : .unavailable
            guard state.systemSetup != next else { return }
            state.systemSetup = next
            publish()
            return
        }
        guard let registeredPeer else { return }
        if state.systemSetup.requiresSelection {
            // iOS can finish its part before the app persists the authorization.
            // Only offer a fresh selection. Never reconnect just because the list changed.
            if authorized.contains(registeredPeer), let name = state.connection.name {
                let next = SystemSetup.verificationRequired(Peer(id: registeredPeer, name: name))
                if state.systemSetup != next {
                    if state.issue == Self.accessRemovedMessage { state.issue = nil }
                    state.systemSetup = next
                    publish()
                }
            } else if case .verificationRequired = state.systemSetup {
                systemAccessoryRemoved(registeredPeer)
            }
            return
        }
        guard state.systemSetup == .managed else { return }
        guard authorized.contains(registeredPeer) else {
            systemAccessoryRemoved(registeredPeer)
            return
        }
        // An iOS bridging identifier says nothing about EASession availability.
        let reported = classic.contains(registeredPeer)
        guard state.hasClassicIdentifier != reported else { return }
        state.hasClassicIdentifier = reported
        publish()
    }

    func requireSystemAuthorization(_ id: UUID) {
        state.hasClassicIdentifier = nil
        defaults.set(id.uuidString, forKey: Self.revokedAccessory)
        defaults.removeObject(forKey: Self.systemAccessory)
        state.systemSetup = .authorizationRequired
    }

    public func systemAccessoryRemoved(_ id: UUID) {
        if state.incompletePairing?.id == id {
            state.systemSetup = .unavailable
            cancelSelection(id)
            log("iOS removed access during incomplete pairing")
            publish()
            return
        }
        guard registeredPeer == id,
            state.systemSetup == .managed || state.systemSetup.requiresSelection
        else { return }
        requireSystemAuthorization(id)
        cancelSelection(id)
        if walk != nil { stopWalk() }
        report(Self.accessRemovedMessage)
    }
}

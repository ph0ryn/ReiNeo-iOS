import AccessorySetupKit
import CoreBluetooth
import ReiNeoKit
import SwiftUI

/// The picker authorizes a specific peripheral. Device ownership is checked in ReiNeoKit.
@MainActor @Observable
final class GlassesSetup {
    private let runtime: GlassesRuntime
    private var session: ASAccessorySession?
    private var setup: Task<Void, Never>?
    private var pendingID: UUID?
    private var migration: Peer?
    private var activationDeadline: Task<Void, Never>?
    private var activated = false
    private(set) var showing = false
    var issue: String?

    init(_ runtime: GlassesRuntime) { self.runtime = runtime }

    var canBrowseAuthorized: Bool { CBManager.authorization == .allowedAlways }

    func observeAccess() {
        if let session, activated {
            reconcileAccess(in: session)
        } else if session == nil {
            activate()
        }
    }

    private func reconcileAccess(in session: ASAccessorySession) {
        let accessories = session.accessories.filter { $0.state == .authorized }
        let authorized = Set(accessories.compactMap(\.bluetoothIdentifier))
        let classic = Set(
            accessories.filter { $0.bluetoothTransportBridgingIdentifier?.isEmpty == false }
                .compactMap(\.bluetoothIdentifier))
        Task { await runtime.reconcileSystemAccessories(authorized, withClassicIdentifier: classic) }
    }

    func activateIfNeeded(_ state: SystemSetup) {
        switch state {
        case .managed, .authorizationRequired, .verificationRequired:
            observeAccess()
        case .presenting(let peer):
            guard migration == nil, !showing else { return }
            migration = peer
            showing = true
            Task { [weak self, runtime] in
                let allowed = await runtime.beginAccessoryMigration(id: peer.id)
                guard let self, self.migration == peer else { return }
                guard allowed else {
                    self.showing = false
                    self.migration = nil
                    return
                }
                self.activationDeadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(12)) } catch { return }
                    guard let self, self.migration == peer else { return }
                    self.issue = "iOS didn’t open accessory setup. You can try again in Connection Details."
                    self.finishMigration(authorized: false)
                }
                self.activate()
            }
        default: break
        }
    }

    func find() {
        guard !showing, setup == nil else { return }
        issue = nil
        showing = true
        activate()
    }

    func removeAccessory(_ id: UUID) async throws {
        guard let session, activated, let item = Self.authorizedAccessory(id, in: session) else {
            throw SetupError.accessChanged
        }
        try await session.removeAccessory(item)
    }

    func resume(_ peer: Peer) {
        guard !showing, setup == nil else { return }
        guard let session, activated, let item = Self.authorizedAccessory(peer.id, in: session) else {
            observeAccess()
            issue = SetupError.accessChanged.localizedDescription
            return
        }
        issue = nil
        verify(item, in: session)
    }

    private func verify(_ item: ASAccessory, in session: ASAccessorySession) {
        guard setup == nil, let id = item.bluetoothIdentifier else { return }
        pendingID = id
        let name = item.displayName
        setup = Task { [weak self, runtime] in
            defer {
                self?.setup = nil
                self?.pendingID = nil
                if let self, self.session === session { self.reconcileAccess(in: session) }
            }
            do {
                _ = try await runtime.setUpAccessory(id: id, name: name) { address in
                    try Task.checkCancellation()
                    if item.state == .awaitingAuthorization {
                        let settings = ASAccessorySettings()
                        settings.bluetoothTransportBridgingIdentifier = address
                        try await session.finishAuthorization(for: item, settings: settings)
                    } else if Self.authorizedAccessory(id, in: session) == nil {
                        throw SetupError.accessChanged
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                self?.issue = await runtime.state.issue ?? error.localizedDescription
                if item.state == .awaitingAuthorization {
                    do { try await session.failAuthorization(for: item) } catch {
                        self?.issue = "iOS couldn’t finish setup. " + error.localizedDescription
                    }
                }
            }
        }
    }

    private enum SetupError: LocalizedError {
        case accessChanged

        var errorDescription: String? { "iOS access changed. Check your glasses and try again." }
    }

    private func activate() {
        if let session {
            if activated && showing { present(session) }
            return
        }
        let current = ASAccessorySession()
        session = current
        current.activate(on: .main) { [weak self, weak current] event in
            MainActor.assumeIsolated {
                guard let self, let current, current === self.session else { return }
                self.handle(event)
            }
        }
    }

    private func present(_ session: ASAccessorySession) {
        if let migration, isAuthorized(migration, in: session) {
            finishMigration(authorized: true)
            return
        }
        let descriptor = ASDiscoveryDescriptor()
        descriptor.bluetoothServiceUUID = CBUUID(string: "B81D")
        descriptor.bluetoothNameSubstring = "RayNeo iO"
        descriptor.supportedOptions = [.bluetoothPairingLE, .bluetoothTransportBridging]
        guard
            let image = UIImage(
                systemName: "eyeglasses",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 128, weight: .regular))
        else {
            showing = false
            issue = "Couldn’t load the glasses symbol."
            finishMigration(authorized: false)
            return
        }
        let icon = image.withTintColor(.systemBlue, renderingMode: .alwaysOriginal)
        let item: ASPickerDisplayItem
        if let migration {
            let existing = ASMigrationDisplayItem(name: migration.name, productImage: icon, descriptor: descriptor)
            existing.peripheralIdentifier = migration.id
            item = existing
        } else {
            item = ASPickerDisplayItem(name: "RayNeo iO", productImage: icon, descriptor: descriptor)
            item.setupOptions = [.confirmAuthorization]
        }
        session.showPicker(for: [item]) { [weak self] error in
            guard let error else { return }
            Task { @MainActor in
                self?.showing = false
                self?.issue = "iOS couldn’t start accessory setup. " + error.localizedDescription
                self?.finishMigration(authorized: false)
            }
        }
    }

    private func isAuthorized(_ peer: Peer, in session: ASAccessorySession) -> Bool {
        Self.authorizedAccessory(peer.id, in: session) != nil
    }

    private static func authorizedAccessory(_ id: UUID, in session: ASAccessorySession) -> ASAccessory? {
        session.accessories.first { $0.bluetoothIdentifier == id && $0.state == .authorized }
    }

    private func finishMigration(authorized: Bool) {
        guard let migration else { return }
        activationDeadline?.cancel()
        activationDeadline = nil
        self.migration = nil
        showing = false
        Task { await runtime.completeAccessoryMigration(id: migration.id, authorized: authorized) }
    }

    private func handle(_ event: ASAccessoryEvent) {
        guard let session else { return }
        switch event.eventType {
        case .activated:
            activated = true
            if showing {
                present(session)
            } else {
                reconcileAccess(in: session)
            }
        case .pickerDidPresent:
            activationDeadline?.cancel()
        case .migrationComplete:
            if let migration, isAuthorized(migration, in: session) { finishMigration(authorized: true) }
        case .accessoryAdded, .accessoryChanged:
            if !showing, event.accessory?.state == .authorized { reconcileAccess(in: session) }
            guard migration == nil, showing, let item = event.accessory,
                item.state == .awaitingAuthorization
                    || (item.state == .authorized && event.eventType == .accessoryAdded)
            else { return }
            verify(item, in: session)
        case .accessoryRemoved:
            if let id = event.accessory?.bluetoothIdentifier {
                if id == pendingID { setup?.cancel() }
                Task { await runtime.systemAccessoryRemoved(id) }
            }
        case .pickerSetupFailed:
            setup?.cancel()
            finishMigration(authorized: false)
            issue =
                event.error?.localizedDescription
                ?? "Accessory setup didn’t finish. Keep your glasses nearby and try again."
        case .pickerDidDismiss:
            if let migration { finishMigration(authorized: isAuthorized(migration, in: session)) }
            showing = false
        case .invalidated:
            setup?.cancel()
            finishMigration(authorized: false)
            showing = false
            activated = false
            self.session = nil
            issue = event.error?.localizedDescription
        default: break
        }
    }
}

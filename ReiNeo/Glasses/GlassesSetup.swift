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
    private var pendingIssue: String?
    private enum SetupPhase: Equatable {
        case idle, verifying(awaiting: Bool), finishing, failing
    }
    private var phase = SetupPhase.idle
    private var migration: Peer?
    private var activationDeadline: Task<Void, Never>?
    private var activated = false
    private(set) var showing = false
    var approvedChoices: [(id: UUID, name: String)] = []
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
        let finishingID = phase == .finishing ? pendingID : nil
        Task {
            await runtime.reconcileSystemAccessories(
                authorized, withClassicIdentifier: classic, finishingAuthorizationFor: finishingID)
        }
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
        default:
            break
        }
    }

    func find() {
        guard !showing, setup == nil else { return }
        issue = nil
        pendingIssue = nil
        showing = true
        activate()
    }

    func removeAccessory(_ id: UUID) async throws {
        guard let session, activated, let item = Self.authorizedAccessory(id, in: session) else {
            throw SetupError.accessChanged
        }
        try await session.removeAccessory(item)
    }

    func resume(_ id: UUID) {
        guard !showing, setup == nil else { return }
        issue = nil
        pendingIssue = nil
        guard let session, activated, let item = Self.authorizedAccessory(id, in: session) else {
            observeAccess()
            issue = SetupError.accessChanged.localizedDescription
            return
        }
        verify(item, in: session)
    }

    private func verify(_ item: ASAccessory, in session: ASAccessorySession) {
        guard setup == nil, let id = item.bluetoothIdentifier else { return }
        pendingID = id
        phase = .verifying(awaiting: item.state == .awaitingAuthorization)
        let name = item.displayName
        setup = Task { [weak self, runtime] in
            defer {
                if let self, self.session === session { self.reconcileAccess(in: session) }
                self?.phase = .idle
                self?.setup = nil
                self?.pendingID = nil
            }
            do {
                _ = try await runtime.setUpAccessory(id: id, name: name) { address in
                    try Task.checkCancellation()
                    if item.state == .awaitingAuthorization {
                        let settings = ASAccessorySettings()
                        settings.bluetoothTransportBridgingIdentifier = address
                        self?.phase = .finishing
                        self?.log("finish setup started")
                        do {
                            try await session.finishAuthorization(for: item, settings: settings)
                            self?.log("finish setup succeeded")
                        } catch {
                            self?.log("finish setup failed", error: error)
                            throw error
                        }
                    } else if Self.authorizedAccessory(id, in: session) == nil {
                        throw SetupError.accessChanged
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard item.state == .awaitingAuthorization else {
                    self?.presentIssue(error.localizedDescription)
                    return
                }
                self?.phase = .failing
                let actionable = (error as? SetupFailure)?.requiresExplanation == true ? error.localizedDescription : nil
                self?.log("fail setup started")
                do {
                    try await session.failAuthorization(for: item)
                    self?.log("fail setup succeeded")
                } catch {
                    self?.log("fail setup failed", error: error)
                    self?.presentIssue(actionable ?? ("iOS couldn’t finish setup. " + error.localizedDescription))
                    return
                }
                if let actionable { self?.presentIssue(actionable) }
            }
        }
    }

    private func presentIssue(_ message: String) {
        if showing { pendingIssue = message } else { issue = message }
    }

    private func log(_ message: String, error: Error? = nil) {
        var text = "ASK \(message)"
        if let error = error as NSError? {
            text += " (\(error.domain) \(error.code))"
        }
        Task { await runtime.recordDiagnostic(text) }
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

    private func logAccessories(_ event: String, in session: ASAccessorySession) {
        let items = session.accessories
        log("\(event) total=\(items.count) approved=\(items.count { $0.state == .authorized }) "
            + "awaiting=\(items.count { $0.state == .awaitingAuthorization }) denied=\(items.count { $0.state == .unauthorized })")
    }

    private func present(_ session: ASAccessorySession) {
        logAccessories("present", in: session)
        if migration == nil {
            // Already approved glasses are omitted from the system picker.
            approvedChoices = session.accessories.compactMap { item in
                guard item.state == .authorized, let id = item.bluetoothIdentifier else { return nil }
                return (id, item.displayName)
            }
            if !approvedChoices.isEmpty {
                showing = false
                return
            }
        }
        if let migration, isAuthorized(migration, in: session) {
            finishMigration(authorized: true)
            return
        }
        showPicker(in: session)
    }

    func findOtherGlasses() {
        guard !showing, setup == nil, let session, activated else { return }
        showing = true
        showPicker(in: session)
    }

    private func showPicker(in session: ASAccessorySession) {
        let descriptor = ASDiscoveryDescriptor()
        descriptor.bluetoothServiceUUID = CBUUID(string: "B81D")
        descriptor.supportedOptions = [.bluetoothPairingLE]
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

    private func finishMigration(authorized: Bool, pickerStillVisible: Bool = false) {
        guard let migration else { return }
        activationDeadline?.cancel()
        activationDeadline = nil
        self.migration = nil
        showing = pickerStillVisible
        Task { await runtime.completeAccessoryMigration(id: migration.id, authorized: authorized) }
    }

    private func handle(_ event: ASAccessoryEvent) {
        guard let session else { return }
        switch event.eventType {
        case .activated:
            logAccessories("activated", in: session)
            activated = true
            if showing {
                present(session)
            } else {
                reconcileAccess(in: session)
            }
        case .pickerDidPresent:
            log("pickerDidPresent")
            activationDeadline?.cancel()
        case .pickerSetupPairing:
            log("pickerSetupPairing")
        case .pickerSetupBridging:
            log("pickerSetupBridging")
        case .migrationComplete:
            log("migrationComplete")
            if let migration, isAuthorized(migration, in: session) { finishMigration(authorized: true) }
        case .accessoryAdded, .accessoryChanged:
            let name = event.eventType == .accessoryAdded ? "accessoryAdded" : "accessoryChanged"
            let state: String = switch event.accessory?.state {
            case .authorized: "approved"
            case .awaitingAuthorization: "awaiting"
            case .unauthorized: "denied"
            default: "unknown"
            }
            log("\(name) state=\(state) hasBluetoothID=\(event.accessory?.bluetoothIdentifier != nil)")
            if event.accessory?.state == .authorized, !showing || event.eventType == .accessoryChanged {
                reconcileAccess(in: session)
            }
            guard migration == nil, showing, let item = event.accessory,
                item.state == .awaitingAuthorization
                    || (item.state == .authorized && event.eventType == .accessoryAdded)
            else { return }
            verify(item, in: session)
        case .accessoryRemoved:
            log("accessoryRemoved")
            if let id = event.accessory?.bluetoothIdentifier {
                if id == pendingID { setup?.cancel() }
                Task { await runtime.systemAccessoryRemoved(id) }
            }
        case .pickerSetupFailed:
            log("picker failed", error: event.error)
            if migration != nil {
                finishMigration(authorized: false, pickerStillVisible: showing)
                presentIssue(event.error?.localizedDescription
                    ?? "Accessory setup didn’t finish. Keep your glasses nearby and try again.")
            } else if phase == .verifying(awaiting: true) {
                setup?.cancel()
            }
        case .pickerDidDismiss:
            log("pickerDidDismiss")
            if let migration { finishMigration(authorized: isAuthorized(migration, in: session)) }
            if phase == .verifying(awaiting: true) { setup?.cancel() }
            showing = false
            if let message = pendingIssue {
                pendingIssue = nil
                issue = message
            }
            if setup == nil, migration == nil, session.accessories.isEmpty {
                self.session = nil
                activated = false
                session.invalidate()
            }
        case .invalidated:
            log("invalidated", error: event.error)
            setup?.cancel()
            approvedChoices = []
            finishMigration(authorized: false)
            showing = false
            activated = false
            self.session = nil
            issue = event.error?.localizedDescription
        default: break
        }
    }
}

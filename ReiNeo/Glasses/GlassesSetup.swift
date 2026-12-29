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
    private(set) var showing = false
    var issue: String?

    init(_ runtime: GlassesRuntime) { self.runtime = runtime }

    var canBrowseAuthorized: Bool { CBManager.authorization == .allowedAlways }

    func find() {
        guard !showing, setup == nil else { return }
        issue = nil
        showing = true
        if let session {
            present(session)
            return
        }
        let current = ASAccessorySession()
        session = current
        current.activate(on: .main) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
    }

    private func present(_ session: ASAccessorySession) {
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
            return
        }
        let item = ASPickerDisplayItem(
            name: "RayNeo iO", productImage: image.withTintColor(.systemBlue, renderingMode: .alwaysOriginal),
            descriptor: descriptor)
        item.setupOptions = [.confirmAuthorization]
        session.showPicker(for: [item]) { [weak self] error in
            guard let error else { return }
            Task { @MainActor in
                self?.showing = false
                self?.issue = "iOS couldn’t start accessory setup. " + error.localizedDescription
            }
        }
    }

    private func handle(_ event: ASAccessoryEvent) {
        guard let session else { return }
        switch event.eventType {
        case .activated:
            if showing { present(session) }
        case .accessoryAdded, .accessoryChanged:
            guard showing, setup == nil, let item = event.accessory,
                item.state == .awaitingAuthorization
                    || (item.state == .authorized && event.eventType == .accessoryAdded),
                let id = item.bluetoothIdentifier
            else { return }
            pendingID = id
            let name = item.displayName
            setup = Task { [weak self, runtime] in
                defer {
                    self?.setup = nil
                    self?.pendingID = nil
                }
                do {
                    let address = try await runtime.setUpAccessory(id: id, name: name)
                    try Task.checkCancellation()
                    if item.state == .awaitingAuthorization {
                        let settings = ASAccessorySettings()
                        settings.bluetoothTransportBridgingIdentifier = address
                        try await session.finishAuthorization(for: item, settings: settings)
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
        case .accessoryRemoved:
            if let id = event.accessory?.bluetoothIdentifier, id == pendingID { setup?.cancel() }
        case .pickerSetupFailed:
            setup?.cancel()
            issue =
                event.error?.localizedDescription
                ?? "Accessory setup didn’t finish. Keep your glasses nearby and try again."
        case .pickerDidDismiss:
            showing = false
        case .invalidated:
            setup?.cancel()
            showing = false
            self.session = nil
            issue = event.error?.localizedDescription
        default: break
        }
    }
}

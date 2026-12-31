import Foundation

struct AccessoryDescriptor {
    let name: String
    let serial: String
    let protocols: [String]

    enum Match: Equatable {
        case absent, authenticating, ambiguous, unsupported
        case selected(Int, String)
    }

    static func resolve(_ connected: [Self], name: String, serial: String?, supported: [String]) -> Match {
        // The BLE and MFi serials can differ. Only use the full advertised name if it is unique.
        let exact = connected.indices.filter { !connected[$0].serial.isEmpty && connected[$0].serial == serial }
        let matches =
            exact.isEmpty ? connected.indices.filter { !name.isEmpty && connected[$0].name == name } : exact
        guard let index = matches.first else { return .absent }
        guard matches.count == 1 else { return .ambiguous }
        let protocols = connected[index].protocols
        guard !protocols.isEmpty else { return .authenticating }
        guard let selected = supported.first(where: protocols.contains) else { return .unsupported }
        return .selected(index, selected)
    }
}

#if os(iOS)
import ExternalAccessory

@MainActor
final class AccessoryLink: NSObject {
    private let manager = EAAccessoryManager.shared()
    private let events: AsyncStream<LinkEvent>.Continuation
    private var watched: Peer?
    private var target: (id: UUID, peer: Peer, serial: String?)?
    private var session: EASession?
    private var streams: AccessoryStreams?
    private var retry: Task<Void, Never>?
    private var attempts = 0
    private var picking = false

    init(events: AsyncStream<LinkEvent>.Continuation) {
        self.events = events
        super.init()
        let center = NotificationCenter.default
        for notification in [Notification.Name.EAAccessoryDidConnect, .EAAccessoryDidDisconnect] {
            center.addObserver(self, selector: #selector(changed), name: notification, object: nil)
        }
        manager.registerForLocalNotifications()
    }

    func watch(_ peer: Peer) {
        if watched?.id != peer.id { stop() }
        watched = peer
    }

    func stopWatching(_ peer: UUID) {
        guard watched?.id == peer else { return }
        watched = nil
        stop()
    }

    func monitor(_ id: UUID, peer: Peer, serial: String?) {
        if target?.id != id { stop() }
        target = (id, peer, serial)
        changed()
    }

    func stop(_ id: UUID? = nil) {
        guard id == nil || target?.id == id else { return }
        target = nil
        attempts = 0
        close()
    }

    func pick(for peer: UUID) {
        guard watched?.id == peer, !picking, session == nil else { return }
        let connection = target?.id
        picking = true
        let name = NSPredicate(format: "SELF BEGINSWITH[c] %@", "RayNeo")
        manager.showBluetoothAccessoryPicker(withNameFilter: name) { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.picking = false
                guard self.watched?.id == peer else { return }
                let message = error.flatMap(Self.message)
                // The picker can outlive the BLE link. Only monitor() provides a session target.
                if self.target == nil, let message {
                    self.events.yield(.accessoryPickerFailed(peer, message))
                }
                self.reconcile(pickerMessage: self.target?.id == connection ? message : nil)
            }
        }
    }

    private static func message(_ error: Error) -> String? {
        switch (error as? EABluetoothAccessoryPickerError)?.code {
        case .alreadyConnected: "Bluetooth is connected. No compatible MFi session is available yet."
        case .resultNotFound: "No MFi accessory found. Open the temples and keep your glasses nearby."
        case .resultCancelled: nil
        default: "iOS couldn’t pair the MFi accessory. Try again when your glasses are nearby."
        }
    }

    @objc private func changed() {
        reconcile(pickerMessage: nil)
    }

    private func reconcile(pickerMessage: String?) {
        guard let target else {
            if let watched,
                manager.connectedAccessories.contains(where: { $0.isConnected && $0.name == watched.name })
            {
                events.yield(.connectionOpportunity(watched.id))
            }
            return
        }
        guard
            let supported = Bundle.main.object(forInfoDictionaryKey: "UISupportedExternalAccessoryProtocols")
                as? [String], !supported.isEmpty
        else {
            close()
            events.yield(.accessory(target.id, .unavailable("No accessory protocols configured.")))
            return
        }

        let devices = manager.connectedAccessories.filter(\.isConnected)
        let descriptors = devices.map { device in
            AccessoryDescriptor(
                name: device.name, serial: device.serialNumber, protocols: device.protocolStrings)
        }
        switch AccessoryDescriptor.resolve(
            descriptors, name: target.peer.name, serial: target.serial, supported: supported)
        {
        case .absent:
            close()
            attempts = 0
            events.yield(.accessory(target.id, pickerMessage.map(AccessoryState.unavailable) ?? .notFound))
        case .ambiguous:
            close()
            events.yield(.accessory(target.id, .unavailable("Disconnect other accessories with the same name.")))
        case .unsupported:
            close()
            events.yield(
                .accessory(target.id, .unavailable("Your glasses haven’t offered a supported MFi protocol.")))
        case .authenticating:
            close()
            if attempts < 4 {
                events.yield(.accessory(target.id, .authenticating))
                scheduleRetry()
            } else {
                events.yield(
                    .accessory(
                        target.id,
                        .unavailable("iOS hasn’t finished authenticating your glasses. Refresh to check again.")))
            }
        case .selected(let index, let proto):
            open(devices[index], using: proto, id: target.id)
        }
    }

    private func open(_ accessory: EAAccessory, using proto: String, id: UUID) {
        if let current = session?.accessory, current.isConnected,
            current.connectionID == accessory.connectionID, session?.protocolString == proto
        {
            return
        }
        close()
        guard let streamSession = EASession(accessory: accessory, forProtocol: proto),
            let input = streamSession.inputStream, let output = streamSession.outputStream
        else {
            failed("Unable to open the MFi session.")
            return
        }
        session = streamSession
        events.yield(.accessory(id, .opening(proto)))
        let pair = AccessoryStreams(input: input, output: output) { [weak self] event in
            guard let self, self.target?.id == id else { return }
            switch event {
            case .ready:
                attempts = 0
                retry?.cancel()
                events.yield(.accessory(id, .connected(proto)))
            case .received(let bytes):
                events.yield(.input(id, .bytes(.mfi, bytes)))
            case .written(let bytes, let receipt):
                events.yield(.written(id, .mfi, bytes, receipt: receipt))
            case .failed(let reason):
                failed(reason)
            }
        }
        streams = pair
        retry = Task { [weak self, weak pair] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard let pair, !pair.isOpen, self?.streams === pair else { return }
            self?.failed("MFi session timed out.")
        }
        pair.open()
    }

    private func close() {
        retry?.cancel()
        streams?.close()
        streams = nil
        session = nil
    }

    private func failed(_ reason: String) {
        close()
        guard let target else { return }
        events.yield(.accessory(target.id, .unavailable(reason)))
        scheduleRetry()
    }

    private func scheduleRetry() {
        attempts += 1
        let delay = min(1 << min(attempts, 5), 30)
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.changed()
        }
    }

    func write(_ data: Data, id: UUID, receipt: UInt16?) {
        guard let target, target.id == id else { return }
        guard let streams else {
            events.yield(.diagnostic("MFi disconnected before the write. Data was not queued."))
            return
        }
        streams.write(data, receipt: receipt)
    }

    func remoteWrite(_ data: Data, id: UUID, request: UUID) {
        guard let target, target.id == id else {
            events.yield(.remoteWrite(request, .noGlasses))
            return
        }
        guard let streams else {
            events.yield(.remoteWrite(request, .linkUnavailable))
            return
        }
        switch streams.tryWrite(data) {
        case .queued: events.yield(.remoteWrite(request, .queued))
        case .notOpen: events.yield(.remoteWrite(request, .linkUnavailable))
        case .full: events.yield(.remoteWrite(request, .busy))
        }
    }
}
#endif

import Foundation

struct AccessoryDescriptor {
    let name: String
    let serial: String
    let protocols: [String]

    func select(name expectedName: String, serial expectedSerial: String?, supported: [String]) -> String? {
        // The BLE and MFi serial numbers can be distinct. Never pair by model alone.
        let sameSerial = !serial.isEmpty && serial == expectedSerial
        guard sameSerial || (!name.isEmpty && name == expectedName) else { return nil }
        return supported.first(where: protocols.contains)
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
    private var queue = WriteQueue()
    private var opened: Set<ObjectIdentifier> = []
    private var retry: Task<Void, Never>?
    private var attempts = 0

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

    func pick() {
        guard let target else { return }
        let name = NSPredicate(format: "SELF BEGINSWITH[c] %@", "RayNeo")
        manager.showBluetoothAccessoryPicker(withNameFilter: name) { [weak self] error in
            Task { @MainActor in
                guard let self, self.target?.id == target.id else { return }
                if let error {
                    self.events.yield(.diagnostic("MFi picker closed (\((error as NSError).code))"))
                }
                self.changed()
            }
        }
    }

    @objc private func changed() {
        guard let target else {
            if let watched,
                manager.connectedAccessories.contains(where: { $0.isConnected && $0.name == watched.name })
            {
                events.yield(.connectionOpportunity(watched.id))
            }
            return
        }
        if let accessory = session?.accessory, accessory.isConnected,
            let name = session?.protocolString, accessory.protocolStrings.contains(name)
        {
            return
        }
        close()
        guard
            let supported = Bundle.main.object(forInfoDictionaryKey: "UISupportedExternalAccessoryProtocols")
                as? [String]
        else {
            events.yield(.accessory(target.id, .unavailable("No accessory protocols configured.")))
            return
        }

        let matches = manager.connectedAccessories.compactMap { device -> (EAAccessory, String)? in
            guard device.isConnected else { return nil }
            let info = AccessoryDescriptor(
                name: device.name, serial: device.serialNumber, protocols: device.protocolStrings)
            guard let proto = info.select(name: target.peer.name, serial: target.serial, supported: supported)
            else { return nil }
            return (device, proto)
        }
        guard matches.count == 1, let (accessory, proto) = matches.first else {
            events.yield(.accessory(target.id, .disconnected))
            return
        }
        guard let streamSession = EASession(accessory: accessory, forProtocol: proto),
            let input = streamSession.inputStream, let output = streamSession.outputStream
        else {
            failed("Unable to open the MFi session.")
            return
        }
        session = streamSession
        events.yield(.accessory(target.id, .opening(proto)))
        for stream: Stream in [input, output] {
            stream.delegate = self
            stream.schedule(in: .main, forMode: .common)
            stream.open()
        }
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            if let self, self.opened.count < 2 { self.failed("MFi session timed out.") }
        }
    }

    private func close() {
        retry?.cancel()
        let streams: [Stream?] = [session?.inputStream, session?.outputStream]
        session = nil
        for case let stream? in streams {
            stream.delegate = nil
            stream.remove(from: .main, forMode: .common)
            stream.close()
        }
        queue = WriteQueue()
        opened.removeAll()
    }

    private func failed(_ reason: String) {
        close()
        guard let target else { return }
        events.yield(.accessory(target.id, .unavailable(reason)))
        attempts += 1
        let delay = min(1 << min(attempts, 5), 30)
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.changed()
        }
    }

    func write(_ data: Data, id: UUID) {
        guard let target, target.id == id else { return }
        guard session != nil else {
            events.yield(.diagnostic("MFi disconnected before the write. Data was not queued."))
            return
        }
        do { try queue.append(data) } catch {
            failed("MFi send queue is full.")
            return
        }
        flush()
    }

    private func flush() {
        guard opened.count == 2 else { return }
        guard let output = session?.outputStream, let target else { return }
        while output.hasSpaceAvailable, let bytes = queue.prefix(16_384) {
            let size = bytes.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return output.write(base, maxLength: buffer.count)
            }
            if size < 0 {
                failed("The MFi write failed.")
                break
            }
            if size == 0 { break }
            queue.consume(size)
            events.yield(.written(target.id, .mfi, Data(bytes.prefix(size))))
        }
    }

    private func readAvailable() {
        // The input may become readable before the output has completed opening.
        guard opened.count == 2, let input = session?.inputStream, let target else { return }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while input.hasBytesAvailable {
            let count = input.read(&buffer, maxLength: buffer.count)
            if count < 0 {
                failed("The MFi read failed.")
                return
            }
            if count == 0 { return }
            events.yield(.input(target.id, .bytes(.mfi, Data(buffer.prefix(count)))))
        }
    }
}

extension AccessoryLink: @preconcurrency StreamDelegate {
    func stream(_ stream: Stream, handle event: Stream.Event) {
        guard let session, let target, stream === session.inputStream || stream === session.outputStream else {
            return
        }
        switch event {
        case .openCompleted:
            opened.insert(ObjectIdentifier(stream))
            if opened.count == 2, let proto = session.protocolString {
                attempts = 0
                retry?.cancel()
                events.yield(.accessory(target.id, .connected(proto)))
                flush()
                readAvailable()
            }
        case .hasBytesAvailable:
            readAvailable()
        case .hasSpaceAvailable: flush()
        case .errorOccurred, .endEncountered: failed("The MFi stream closed.")
        default: break
        }
    }
}
#endif

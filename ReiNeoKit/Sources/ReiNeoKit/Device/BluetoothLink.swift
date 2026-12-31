#if os(iOS)
import CoreBluetooth
import Foundation

@MainActor
final class BluetoothLink: NSObject {
    private static let service = CBUUID(string: "B81D")
    private static let send = CBUUID(string: "EA8B70D5-2BD3-49AB-9C31-9C38B2C3C4F9")
    private static let receive = CBUUID(string: "7DB3E235-3608-41F3-A03C-955FCBD2EA4B")
    private static let pairing = CBUUID(string: "EA8B60C5-2BD3-49AB-9C31-9D38B1C5C5F9")

    private let events: AsyncStream<LinkEvent>.Continuation
    private var central: CBCentralManager?
    private var notificationSharing: ANCSConnection?
    private var target: Peer?
    private var reconnect = false
    private var peripheral: CBPeripheral?
    private var characteristics: [CBUUID: CBCharacteristic] = [:]
    private var writes = WriteQueue()
    private var searchTimeout: Task<Void, Never>?
    private var searching = false
    private var needsDiscovery = false
    private var discovered: [UUID: CBPeripheral] = [:]
    private(set) var connection: UUID?

    init(events: AsyncStream<LinkEvent>.Continuation) {
        self.events = events
    }

    func search() {
        if target != nil { stopConnecting() }
        searching = true
        discovered.removeAll()
        activate()
    }

    func stopSearch() {
        searching = false
        searchTimeout?.cancel()
        if central?.isScanning == true { central?.stopScan() }
    }

    func connect(_ peer: Peer, reconnect: Bool) {
        self.reconnect = reconnect
        stopSearch()
        target = peer
        // Core Bluetooth keeps an out-of-range connection pending. Do not cancel
        // it on a timer, since it is also a background restoration opportunity.
        searchTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            guard let self, self.target?.id == peer.id, self.connection == nil else { return }
            self.events.yield(.waiting(peer.id))
        }
        activate()
    }

    private func activate() {
        if central == nil {
            central = CBCentralManager(
                delegate: self, queue: .main,
                options: [
                    CBCentralManagerOptionRestoreIdentifierKey: "dev.ph0ryn.ReiNeo.glasses",
                    CBCentralManagerOptionShowPowerAlertKey: false,
                ])
        } else if let central {
            centralManagerDidUpdateState(central)
        }
    }

    private func resume(_ central: CBCentralManager) {
        if searching {
            for item in central.retrieveConnectedPeripherals(withServices: [Self.service]) {
                found(item, name: item.name)
            }
            central.scanForPeripherals(withServices: [Self.service])
            searchTimeout?.cancel()
            searchTimeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                self?.stopSearch()
                self?.events.yield(.scanEnded)
            }
        } else if let target {
            central.registerForConnectionEvents(options: [.peripheralUUIDs: [target.id]])
            if needsDiscovery {
                needsDiscovery = false
                peripheral?.discoverServices([Self.service])
            }
            if connection != nil { return }
            let existing = discovered[target.id] ?? central.retrievePeripherals(withIdentifiers: [target.id]).first
            if let existing {
                events.yield(.diagnostic("BLE open: cached peripheral"))
                open(existing, central)
            } else {
                events.yield(.diagnostic("BLE open: scanning for peripheral"))
                central.scanForPeripherals(withServices: [Self.service])
            }
        }
    }

    private func open(_ item: CBPeripheral, _ central: CBCentralManager) {
        guard item.identifier == target?.id else { return }
        if central.isScanning { central.stopScan() }
        peripheral = item
        item.delegate = self
        switch item.state {
        case .connected: connected(item)
        case .disconnected:
            central.connect(
                item,
                options: reconnect ? [
                    CBConnectPeripheralOptionEnableTransportBridgingKey: true,
                    CBConnectPeripheralOptionEnableAutoReconnect: true,
                ] : nil)
        case .connecting, .disconnecting: break
        @unknown default: break
        }
    }

    private func connected(_ item: CBPeripheral) {
        guard item === peripheral, let target, connection == nil else { return }
        searchTimeout?.cancel()
        let id = UUID()
        connection = id
        let peer = Peer(id: target.id, name: item.name ?? target.name)
        events.yield(.opened(id, peer))
        item.discoverServices([Self.service])
    }

    private func found(_ item: CBPeripheral, name: String?) {
        if item.identifier == target?.id, let central {
            open(item, central)
            return
        }
        guard searching, let name, name.localizedCaseInsensitiveContains("RayNeo") else { return }
        discovered[item.identifier] = item
        events.yield(.found(Peer(id: item.identifier, name: name)))
    }

    private func clear() {
        notificationSharing?.stop()
        notificationSharing = nil
        peripheral?.delegate = nil
        peripheral = nil
        connection = nil
        needsDiscovery = false
        writes = WriteQueue()
        characteristics.removeAll()
    }

    func cancel(_ id: UUID) {
        guard connection == id else { return }
        stopConnecting()
    }

    func cancelSelection(_ peer: UUID) {
        guard target?.id == peer else { return }
        stopConnecting()
    }

    private func stopConnecting() {
        stopSearch()
        target = nil
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        clear()
    }

    func read(_ id: UUID) {
        guard connection == id, let peripheral, let pairing = characteristics[Self.pairing] else {
            events.yield(.diagnostic("BLE read skipped: missing connection or characteristic"))
            return
        }
        peripheral.readValue(for: pairing)
    }

    func readANCS(_ id: UUID, requestPermission: Bool = false) {
        guard connection == id, let peripheral else { return }
        if notificationSharing == nil {
            notificationSharing = ANCSConnection(connection: id, peer: peripheral.identifier, events: events)
        }
        notificationSharing?.check(requestPermission: requestPermission)
    }

    func bond(_ id: UUID) {
        guard connection == id, let peripheral, let pairing = characteristics[Self.pairing] else {
            events.yield(.diagnostic("BLE bond skipped: missing connection or characteristic"))
            return
        }
        events.yield(.diagnostic("BLE bond write dispatched"))
        peripheral.writeValue(Data([1]), for: pairing, type: .withResponse)
    }

    func subscribe(_ id: UUID) {
        guard connection == id, let peripheral, let input = characteristics[Self.receive] else {
            events.yield(.diagnostic("BLE subscribe skipped: missing connection or characteristic"))
            return
        }
        if input.isNotifying {
            events.yield(.input(id, .subscribed))
        } else {
            events.yield(.diagnostic("BLE subscribe dispatched"))
            peripheral.setNotifyValue(true, for: input)
        }
    }

    func write(_ data: Data, id: UUID) {
        guard connection == id else { return }
        do {
            try writes.append(data)
            flush()
        } catch {
            events.yield(.problem(id, "The Bluetooth send queue is full."))
        }
    }

    func remoteWrite(_ data: Data, id: UUID, request: UUID) {
        guard connection == id, peripheral != nil else {
            events.yield(.remoteWrite(request, .noGlasses))
            return
        }
        guard characteristics[Self.send] != nil else {
            events.yield(.remoteWrite(request, .linkUnavailable))
            return
        }
        do {
            try writes.append(data)
            flush()
            events.yield(.remoteWrite(request, .queued))
        } catch {
            events.yield(.remoteWrite(request, .busy))
        }
    }

    private func flush() {
        guard let peripheral, let id = connection, let output = characteristics[Self.send] else { return }
        let limit = peripheral.maximumWriteValueLength(for: .withoutResponse)
        while peripheral.canSendWriteWithoutResponse, let bytes = writes.prefix(limit) {
            peripheral.writeValue(bytes, for: output, type: .withoutResponse)
            writes.consume(bytes.count)
            events.yield(.written(id, .ble, Data(bytes)))
        }
    }

    private func diagnostic(_ operation: String, error: Error?) {
        if let error = error as NSError? {
            events.yield(.diagnostic("\(operation) failed (\(error.domain) \(error.code))"))
        } else {
            events.yield(.diagnostic("\(operation): success"))
        }
    }

    private func validate(_ item: CBPeripheral, _ error: Error?) -> UUID? {
        guard item === peripheral, let id = connection else { return nil }
        if let error {
            events.yield(.problem(id, "Bluetooth: " + error.localizedDescription))
            return nil
        }
        return id
    }
}

extension BluetoothLink: @preconcurrency CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let problem: BluetoothUnavailable
        switch central.state {
        case .poweredOn:
            events.yield(.diagnostic("Bluetooth state: poweredOn"))
            events.yield(.available)
            resume(central)
            return
        case .poweredOff: problem = .poweredOff
        case .unauthorized: problem = .unauthorized
        case .unsupported: problem = .unsupported
        case .resetting: problem = .resetting
        case .unknown:
            events.yield(.diagnostic("Bluetooth state: unknown"))
            return
        @unknown default: problem = .other("Bluetooth is unavailable.")
        }
        events.yield(.diagnostic("Bluetooth state: \(problem)"))
        clear()
        events.yield(.unavailable(problem))
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        events.yield(.diagnostic("Bluetooth restored \(restored.count) peripheral(s)"))
        for item in restored where item.identifier == target?.id {
            item.delegate = self
            peripheral = item
            discovered[item.identifier] = item
            if item.state == .connected {
                let id = UUID()
                connection = id
                if let target { events.yield(.opened(id, target)) }
                needsDiscovery = true
            }
        }
        if central.state == .poweredOn { resume(central) }
    }

    func centralManager(
        _ central: CBCentralManager, didDiscover item: CBPeripheral,
        advertisementData: [String: Any], rssi RSSI: NSNumber
    ) {
        found(item, name: advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? item.name)
    }

    func centralManager(_ central: CBCentralManager, didConnect item: CBPeripheral) {
        events.yield(.diagnostic("BLE didConnect"))
        connected(item)
    }

    func centralManager(
        _ central: CBCentralManager, connectionEventDidOccur event: CBConnectionEvent, for item: CBPeripheral
    ) {
        guard event == .peerConnected, item.identifier == target?.id, connection == nil else { return }
        events.yield(.connectionOpportunity(item.identifier))
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect item: CBPeripheral, error: Error?) {
        guard item === peripheral, let target else { return }
        clear()
        events.yield(.failed(target, error?.localizedDescription ?? "Unable to connect to your glasses."))
    }

    func centralManager(
        _ central: CBCentralManager, didDisconnectPeripheral item: CBPeripheral,
        timestamp: CFAbsoluteTime, isReconnecting: Bool, error: Error?
    ) {
        diagnostic("BLE didDisconnectPeripheral isReconnecting=\(isReconnecting)", error: error)
        guard item === peripheral else { return }
        let id = connection
        clear()
        if isReconnecting {
            peripheral = item
            item.delegate = self
        }
        if let id {
            events.yield(.closed(id, error?.localizedDescription ?? "Glasses disconnected"))
        } else if error == nil, let target, !isReconnecting {
            connect(target, reconnect: reconnect)
        } else if let target {
            events.yield(.failed(target, "Disconnected while connecting."))
        }
    }

    func centralManager(_ central: CBCentralManager, didUpdateANCSAuthorizationFor peripheral: CBPeripheral) {
        guard notificationSharing != nil, let id = validate(peripheral, nil) else { return }
        readANCS(id)
    }
}

extension BluetoothLink: @preconcurrency CBPeripheralDelegate {
    func peripheral(_ item: CBPeripheral, didDiscoverServices error: Error?) {
        diagnostic("BLE didDiscoverServices", error: error)
        guard let id = validate(item, error) else { return }
        guard let service = item.services?.first(where: { $0.uuid == Self.service }) else {
            events.yield(.problem(id, "The RayNeo Bluetooth service is missing."))
            return
        }
        item.discoverCharacteristics([Self.pairing, Self.receive, Self.send], for: service)
    }

    func peripheral(_ item: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        diagnostic("BLE didDiscoverCharacteristics", error: error)
        guard let id = validate(item, error), service.uuid == Self.service else { return }
        for characteristic in service.characteristics ?? [] {
            characteristics[characteristic.uuid] = characteristic
        }
        guard characteristics[Self.pairing]?.properties.contains([.read, .write]) == true,
            characteristics[Self.receive]?.properties.contains(.notify) == true,
            characteristics[Self.send]?.properties.contains(.writeWithoutResponse) == true
        else {
            events.yield(.problem(id, "These glasses don’t provide the required Bluetooth characteristics."))
            return
        }
        flush()
        read(id)
    }

    func peripheral(
        _ item: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?
    ) {
        diagnostic("BLE didUpdateNotificationStateFor notifying=\(characteristic.isNotifying)", error: error)
        guard let id = validate(item, error), characteristic.uuid == Self.receive else { return }
        guard characteristic.isNotifying else {
            events.yield(.problem(id, "The glasses stopped sending Bluetooth updates."))
            return
        }
        events.yield(.input(id, .subscribed))
    }

    func peripheral(_ item: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let id = validate(item, error) else { return }
        guard let data = characteristic.value else {
            events.yield(.problem(id, "Bluetooth returned an empty value."))
            return
        }
        switch characteristic.uuid {
        case Self.pairing:
            var summary = "EA8B60C5 read: \(data.count) bytes"
            if let flags = data.dropFirst(6).first {
                summary += ", pairState=\(flags & 0x0f), allowNewAccountBind=\(flags >> 4)"
            }
            events.yield(.diagnostic(summary))
            events.yield(.input(id, .status(data)))
        case Self.receive: events.yield(.input(id, .bytes(.ble, data)))
        default: break
        }
    }

    func peripheral(_ item: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        diagnostic("BLE didWriteValueFor bond", error: error)
        guard let id = validate(item, error), characteristic.uuid == Self.pairing else { return }
        events.yield(.input(id, .bonded))
    }

    func peripheralIsReady(toSendWriteWithoutResponse item: CBPeripheral) {
        if item === peripheral { flush() }
    }

    func peripheral(_ item: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard let id = validate(item, nil), invalidatedServices.contains(where: { $0.uuid == Self.service }) else {
            return
        }
        events.yield(.problem(id, "The glasses changed their Bluetooth services. Please reconnect."))
    }
}
#endif

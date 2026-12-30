#if os(iOS)
import CoreBluetooth
import Foundation

/// A restored peripheral can report stale ANCS authorization. Retrieve a fresh
/// one without interrupting the authenticated data connection.
@MainActor
final class ANCSConnection: NSObject, @preconcurrency CBCentralManagerDelegate {
    private let connection: UUID
    private let peer: UUID
    private let events: AsyncStream<LinkEvent>.Continuation
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var timeout: Task<Void, Never>?
    private var requestingPermission = false

    init(connection: UUID, peer: UUID, events: AsyncStream<LinkEvent>.Continuation) {
        self.connection = connection
        self.peer = peer
        self.events = events
    }

    func check(requestPermission: Bool) {
        if let peripheral, peripheral.state == .connected {
            if peripheral.ancsAuthorized || !requestPermission {
                events.yield(.ancs(connection, peripheral.ancsAuthorized))
                return
            }
            stop()
        }
        if requestPermission { requestingPermission = true }
        guard central == nil else { return }
        central = CBCentralManager(
            delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            self?.fail("Timed out connecting to your glasses for notification sharing.")
        }
    }

    func stop() {
        timeout?.cancel()
        requestingPermission = false
        central?.delegate = nil
        if let central, central.state == .poweredOn, let peripheral, peripheral.state != .disconnected {
            central.cancelPeripheralConnection(peripheral)
        }
        peripheral = nil
        central = nil
    }

    private func fail(_ issue: String) {
        stop()
        events.yield(.ancsRequestFailed(connection, issue))
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central else { return }
        // AccessorySetupKit can report poweredOff just before poweredOn at startup.
        switch central.state {
        case .unknown, .resetting, .poweredOff: return
        case .poweredOn: break
        default:
            fail("Bluetooth is unavailable for notification sharing.")
            return
        }
        guard peripheral == nil else { return }
        guard let item = central.retrievePeripherals(withIdentifiers: [peer]).first else {
            fail("Couldn’t reach your glasses to check notification sharing.")
            return
        }
        // Only an explicit Enable can ask for access that hasn't been granted.
        guard requestingPermission || item.ancsAuthorized else {
            stop()
            events.yield(.ancs(connection, false))
            return
        }
        peripheral = item
        central.connect(item, options: [CBConnectPeripheralOptionRequiresANCS: true])
    }

    func centralManager(_ central: CBCentralManager, didConnect item: CBPeripheral) {
        guard item === peripheral else { return }
        timeout?.cancel()
        events.yield(.ancs(connection, item.ancsAuthorized))
    }

    func centralManager(_ central: CBCentralManager, didUpdateANCSAuthorizationFor item: CBPeripheral) {
        guard item === peripheral else { return }
        events.yield(.ancs(connection, item.ancsAuthorized))
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect item: CBPeripheral, error: Error?) {
        guard item === peripheral else { return }
        fail(error?.localizedDescription ?? "Couldn’t request notification sharing for your glasses.")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral item: CBPeripheral, error: Error?) {
        guard item === peripheral else { return }
        stop()
    }
}
#endif

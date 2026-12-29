import Foundation

public struct MaintenanceInfo: Sendable, Equatable {
    public internal(set) var version: String?
    public internal(set) var battery: Int?
    public internal(set) var idle: Bool?
    public internal(set) var checking = false
    public internal(set) var timedOut = false
}

extension GlassesRuntime {
    public func readMaintenanceInfo() {
        guard let device, device.isReady, !state.maintenance.checking else { return }
        let id = device.id
        state.maintenance = MaintenanceInfo(checking: true)
        for type: UInt32 in [1, 2, 11] { send(9, Message(type: type, text: "{}").encoded) }
        maintenanceTimer?.cancel()
        maintenanceTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            await self?.expireMaintenance(id)
        }
        publish()
    }

    private func expireMaintenance(_ id: UUID) {
        guard !Task.isCancelled, device?.id == id, state.maintenance.checking else { return }
        state.maintenance.checking = false
        state.maintenance.timedOut = true
        log("Some firmware details were not reported")
        publish()
    }

    func handleMaintenance(_ message: Message) throws {
        guard state.maintenance.checking else { return }
        switch try FirmwareEvent(message) {
        case .version(let value): state.maintenance.version = value
        case .battery(let level): state.maintenance.battery = level
        case .idle(let idle): state.maintenance.idle = idle
        default: return
        }
        let info = state.maintenance
        if info.version != nil, info.battery != nil, info.idle != nil {
            maintenanceTimer?.cancel()
            state.maintenance.checking = false
            log("Received firmware details")
        }
    }
}

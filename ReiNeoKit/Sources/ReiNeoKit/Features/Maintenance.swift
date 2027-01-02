import Foundation

public struct MaintenanceInfo: Sendable, Equatable {
    public enum Hardware: Sendable, Equatable {
        case idle, querying, unreported
        case reported(HardwareProfile)
    }

    fileprivate enum Field { case version, battery, idle }
    fileprivate var pending: Set<Field> = []
    fileprivate var previousProfile: HardwareProfile?

    public internal(set) var hardware: Hardware = .idle
    public var profile: HardwareProfile? {
        if case .reported(let profile) = hardware { return profile }
        return previousProfile
    }
    public internal(set) var version: String?
    public internal(set) var battery: Int?
    public internal(set) var idle: Bool?
    public var checking: Bool { !pending.isEmpty }
    public var busy: Bool { checking || hardware == .querying }
    public internal(set) var timedOut = false
}

extension GlassesRuntime {
    public func readMaintenanceInfo() {
        guard let device, device.isReady, !state.maintenance.busy, !state.firmwareUpdate.busy else { return }
        let id = device.id
        state.maintenance.pending = [.version, .battery, .idle]
        state.maintenance.timedOut = false
        if state.maintenance.hardware == .unreported { state.maintenance.hardware = .idle }
        for type: UInt32 in [1, 2, 11] { send(9, Message(type: type, text: "{}").encoded) }
        maintenanceTimer?.cancel()
        maintenanceTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            await self?.expireMaintenance(id)
        }
        publish()
    }

    func expireMaintenance(_ id: UUID) {
        guard !Task.isCancelled, device?.id == id, state.maintenance.checking else { return }
        let pending = state.maintenance.pending
        if pending.contains(.version) {
            state.maintenance.version = nil
            state.maintenance.hardware = .idle
        }
        if pending.contains(.battery) { state.maintenance.battery = nil }
        if pending.contains(.idle) { state.maintenance.idle = nil }
        state.maintenance.pending.removeAll()
        state.maintenance.timedOut = true
        log("Some firmware details were not reported")
        publish()
    }

    func handleMaintenance(_ message: Message, on link: Link, receivedAt: ContinuousClock.Instant) throws {
        let event = try FirmwareEvent(message)
        if state.firmwareUpdate.busy {
            receiveFirmware(event, on: link, receivedAt: receivedAt)
            return
        }
        guard state.maintenance.checking else { return }
        switch event {
        case .version(let value, _):
            guard state.maintenance.pending.remove(.version) != nil else { return }
            state.maintenance.version = value
            if HardwareProfile.canQuery(value), let id = device?.id {
                state.maintenance.previousProfile = state.maintenance.profile
                state.maintenance.hardware = .querying
                send(15, HardwareProfile.request.encoded)
                hardwareTimer = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    await self?.expireHardware(id)
                }
            } else {
                state.maintenance.hardware = .idle
            }
        case .battery(let level):
            state.maintenance.pending.remove(.battery)
            state.maintenance.battery = level
        case .idle(let idle):
            state.maintenance.pending.remove(.idle)
            state.maintenance.idle = idle
        default: return
        }
        if !state.maintenance.checking {
            maintenanceTimer?.cancel()
            log("Received firmware details")
        }
    }

    func expireHardware(_ id: UUID) {
        guard !Task.isCancelled, device?.id == id, state.maintenance.hardware == .querying else { return }
        state.maintenance.previousProfile = nil
        state.maintenance.hardware = .unreported
        publish()
    }

    func handleHardware(_ message: Message) throws {
        let profile = try HardwareProfile(message)
        guard state.maintenance.hardware == .querying else { return }
        hardwareTimer?.cancel()
        state.maintenance.previousProfile = nil
        state.maintenance.hardware = .reported(profile)
        log("Received hardware details")
    }
}

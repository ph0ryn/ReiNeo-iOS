import Foundation

public struct MacState: Equatable, Sendable {
    public enum Status: String, Sendable { case off, connecting, online, waiting }
    public internal(set) var address: String?
    public internal(set) var port: UInt16?
    public internal(set) var control = false
    public internal(set) var logs = false
    public internal(set) var status: Status = .off
    public internal(set) var stats = LogStatistics()
    public internal(set) var error: String?
    public internal(set) var missed = 0
    public var enabled: Bool { control || logs }
}

struct RelayPreferences: Codable, Sendable {
    let config: RelayConfig
    var control: Bool
    var logs: Bool

    func continuesLogging(from previous: Self?) -> Bool {
        logs && previous?.logs == true && previous?.config == config
    }
}

enum RelayInput: Sendable {
    case configure(UUID, RelayPreferences?)
    case glasses(UUID?, Bool)
    case diagnostic(Diagnostic)
    case deviceLogs([TraceRecord])
    case bytes(UUID, Link, TraceRecord.Kind, Data, Date)
    case command(RelayCommand)
    case gap(Int)
    case foreground, clear, retry
}

extension GlassesRuntime {
    func startRecorder() {
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        recorder = writer
        let agent = RelayAgent(runtime: self)
        Task { await agent.process(stream) }
        do {
            let vault = Keychain()
            #if DEBUG
            let file = URL.cachesDirectory.appending(path: "mac-link.json")
            if FileManager.default.fileExists(atPath: file.path) {
                try configureMac(try Data(contentsOf: file))
                try FileManager.default.removeItem(at: file)
                return
            }
            #endif
            applyMac(try vault.read(.relay, as: RelayPreferences.self))
        } catch { report("Couldn’t load Mac Link. " + error.localizedDescription) }
    }

    func record(_ item: RelayInput) {
        guard let recorder else { return }
        // Never discard a permission change or connection boundary under load.
        if case .bytes = item {
            guard recorderQueueDepth < 4096 else {
                droppedRecords += 1
                state.mac.missed += 1
                return
            }
            recorderQueueDepth += 1
        }
        if droppedRecords != 0 {
            recorder.yield(.gap(droppedRecords))
            droppedRecords = 0
        }
        recorder.yield(item)
    }

    func consumedRecords(_ count: Int) { recorderQueueDepth -= count }

    public func configureMac(_ data: Data) throws {
        guard data.count <= 4096 else { throw RelayError.invalidPacket }
        let config = try JSONDecoder().decode(RelayConfig.self, from: data)
        try saveMac(.init(config: config, control: false, logs: false))
    }

    public func updateMac(address: String, port: UInt16) throws {
        guard let old = macPreferences else { throw RelayError.invalidKey }
        let config = try RelayConfig(address: address, port: port, key: old.config.key)
        try saveMac(.init(config: config, control: false, logs: false))
    }

    public func allowMac(control: Bool, logs: Bool) throws {
        guard var prefs = macPreferences else { throw RelayError.invalidKey }
        prefs.control = control
        prefs.logs = logs
        try saveMac(prefs)
    }

    public func forgetMac() throws {
        try Keychain().delete(.relay)
        applyMac(nil)
    }

    public func retryMac() { record(.retry) }
    public func clearSentLogs() { record(.clear) }

    private func saveMac(_ prefs: RelayPreferences) throws {
        try Keychain().save(prefs, for: .relay)
        applyMac(prefs)
    }

    @discardableResult func applyMac(_ prefs: RelayPreferences?) -> UUID {
        if prefs?.continuesLogging(from: macPreferences) != true {
            logJob?.revokeForwarding()
        }
        macPreferences = prefs
        macGeneration = UUID()
        state.mac.address = prefs?.config.address
        state.mac.port = prefs?.config.port
        state.mac.control = prefs?.control == true
        state.mac.logs = prefs?.logs == true
        state.mac.error = nil
        state.mac.status = state.mac.enabled ? .connecting : .off
        record(.configure(macGeneration, prefs))
        notifyMac()
        publish()
        return macGeneration
    }

    func notifyMac() {
        let connected: Bool
        if case .connected = state.accessory { connected = true } else { connected = false }
        record(.glasses(state.connection.ready ? device?.id : nil, connected))
    }

    func performRemote(_ command: RelayCommand, generation: UUID) -> CommandResult {
        guard generation == macGeneration else { return .stale }
        guard state.mac.control else { return .disabled }
        let available: Bool
        if case .connected = state.accessory { available = true } else { available = false }
        let result = remoteControl.accept(
            command, active: state.connection.ready ? device?.id : nil, mfi: available)
        if result == .accepted {
            record(.command(command))
            request(.write(command.connection, command.link, command.bytes))
        }
        return result
    }

    func updateMacStatus(_ status: MacState.Status, stats: LogStatistics?, issue: String?, generation: UUID) {
        guard generation == macGeneration else { return }
        let previous = state.mac
        state.mac.status = status
        if let stats { state.mac.stats = stats }
        state.mac.error = issue
        if state.mac != previous { publish() }
    }
}

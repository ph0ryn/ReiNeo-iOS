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

/// Synchronous side of Mac Link, confined to the runtime. The agent drains its stream independently.
final class MacRelay {
    private(set) var preferences: RelayPreferences?
    private(set) var generation = UUID()
    private var control = RelayControl()
    private var recorder: AsyncStream<RelayInput>.Continuation?
    private var dropped = 0
    private var queued = 0

    func attach(_ writer: AsyncStream<RelayInput>.Continuation) {
        recorder?.finish()
        recorder = writer
    }

    deinit { recorder?.finish() }

    func configure(_ prefs: RelayPreferences?, state: inout MacState) {
        preferences = prefs
        generation = UUID()
        state.address = prefs?.config.address
        state.port = prefs?.config.port
        state.control = prefs?.control == true
        state.logs = prefs?.logs == true
        state.error = nil
        state.status = state.enabled ? .connecting : .off
        record(.configure(generation, prefs), state: &state)
    }

    func accept(_ command: RelayCommand, generation: UUID, active: UUID?, mfi: Bool) -> CommandResult {
        guard generation == self.generation else { return .stale }
        guard preferences?.control == true else { return .disabled }
        return control.accept(command, active: active, mfi: mfi)
    }

    func record(_ item: RelayInput, state: inout MacState) {
        guard let recorder else { return }
        // Never discard a permission change or connection boundary under load.
        if case .bytes = item {
            guard queued < 4096 else {
                dropped += 1
                state.missed += 1
                return
            }
            queued += 1
        }
        if dropped != 0 {
            recorder.yield(.gap(dropped))
            dropped = 0
        }
        recorder.yield(item)
    }

    func consumed(_ count: Int) { queued -= count }
}

extension GlassesRuntime {
    func startRecorder() {
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        macRelay.attach(writer)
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

    func record(_ item: RelayInput) { macRelay.record(item, state: &state.mac) }
    func consumedRecords(_ count: Int) { macRelay.consumed(count) }

    public func configureMac(_ data: Data) throws {
        guard data.count <= 4096 else { throw RelayError.invalidPacket }
        let config = try JSONDecoder().decode(RelayConfig.self, from: data)
        try saveMac(.init(config: config, control: false, logs: false))
    }

    public func updateMac(address: String, port: UInt16) throws {
        guard let old = macRelay.preferences else { throw RelayError.invalidKey }
        let config = try RelayConfig(address: address, port: port, key: old.config.key)
        try saveMac(.init(config: config, control: false, logs: false))
    }

    public func allowMac(control: Bool, logs: Bool) throws {
        guard var prefs = macRelay.preferences else { throw RelayError.invalidKey }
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
        if prefs?.continuesLogging(from: macRelay.preferences) != true {
            logJob?.revokeForwarding()
        }
        macRelay.configure(prefs, state: &state.mac)
        notifyMac()
        publish()
        return macRelay.generation
    }

    func notifyMac() {
        let connected: Bool
        if case .connected = state.accessory { connected = true } else { connected = false }
        record(.glasses(state.connection.ready ? device?.id : nil, connected))
    }

    func performRemote(_ command: RelayCommand, generation: UUID) -> CommandResult {
        let available: Bool
        if case .connected = state.accessory { available = true } else { available = false }
        let result = macRelay.accept(
            command, generation: generation, active: state.connection.ready ? device?.id : nil, mfi: available)
        if result == .accepted {
            record(.command(command))
            request(.write(command.connection, command.link, command.bytes))
        }
        return result
    }

    func updateMacStatus(_ status: MacState.Status, stats: LogStatistics?, issue: String?, generation: UUID) {
        guard generation == macRelay.generation else { return }
        let previous = state.mac
        state.mac.status = status
        if let stats { state.mac.stats = stats }
        state.mac.error = issue
        if state.mac != previous { publish() }
    }
}

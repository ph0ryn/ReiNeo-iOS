import Foundation
import Synchronization

struct MacStore: Sendable {
    let read: @Sendable () throws -> RelaySettings?
    let save: @Sendable (RelaySettings) throws -> Void
    let delete: @Sendable () throws -> Void

    static let keychain = Self(
        read: { try Keychain().read(.relay, as: RelaySettings.self) },
        save: { try Keychain().save($0, for: .relay) },
        delete: { try Keychain().delete(.relay) })
}

/// Cancellation and transport enqueue consume the same continuation under one lock.
final class PendingRemoteWrite: Sendable {
    let link: Link
    let deadline = ContinuousClock.now + .seconds(5)
    private let reply: Mutex<CheckedContinuation<RemoteWriteOutcome, Never>?>

    init(link: Link, reply: CheckedContinuation<RemoteWriteOutcome, Never>) {
        self.link = link
        self.reply = Mutex(reply)
    }

    func enqueue(_ write: () -> RemoteWriteOutcome) {
        reply.withLock { pending in
            guard let continuation = pending else { return }
            pending = nil
            continuation.resume(returning: .now < deadline ? write() : .stale)
        }
    }

    func cancel(_ reason: RemoteWriteOutcome) {
        reply.withLock { pending in
            pending?.resume(returning: reason)
            pending = nil
        }
    }
}

public enum MacPermission: Sendable { case control, logs }

public struct MacState: Equatable, Sendable {
    public enum Status: String, Sendable { case off, relaying, unavailable }
    public internal(set) var paired = false
    public internal(set) var resetting = false
    public internal(set) var address: String?
    public internal(set) var port: UInt16 = RelayProtocol.defaultPort
    public internal(set) var control = false
    public internal(set) var logs = false
    public internal(set) var status: Status = .off
    public internal(set) var stats = LogStatistics()
    public internal(set) var serverError: String?
    public internal(set) var logError: String?
    public internal(set) var keyError: String?
    public var enabled: Bool { paired && (control || logs) }
}

struct RelaySettings: Codable, Sendable, Equatable {
    let key: Data
    let port: UInt16
    var control: Bool
    var logs: Bool

    init(key: Data, port: UInt16 = RelayProtocol.defaultPort, control: Bool = false, logs: Bool = false) throws {
        guard key.count == 32 else { throw RelayError.invalidKey }
        guard port == RelayProtocol.defaultPort else { throw RelayError.invalidPort }
        self.key = key
        self.port = port
        self.control = control
        self.logs = logs
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            key: fields.decode(Data.self, forKey: .key),
            port: fields.decode(UInt16.self, forKey: .port),
            control: fields.decode(Bool.self, forKey: .control),
            logs: fields.decode(Bool.self, forKey: .logs))
    }

    var enabled: Bool { control || logs }

    func continuesLogging(from previous: Self?) -> Bool {
        logs && previous?.logs == true && previous?.key == key
    }
}

enum RelayInput: Sendable {
    case configure(UUID, RelaySettings?)
    case glasses(UUID?, Bool)
    case diagnostic(Diagnostic)
    case deviceLogs([TraceRecord])
    case bytes(UUID, Link, TraceRecord.Kind, Data, Date)
    case gap(Int)
    case visibility(Bool)
    case refresh, clearLogs
    case resetLogs(CheckedContinuation<Void, any Error>)
}

/// Synchronous side of Mac Link, confined to GlassesRuntime. RelayService drains its stream independently.
final class MacRelay {
    private(set) var settings: RelaySettings?
    private(set) var generation = UUID()
    private var recorder: AsyncStream<RelayInput>.Continuation?
    private var dropped = 0
    private var queued = 0

    func attach(_ writer: AsyncStream<RelayInput>.Continuation) {
        recorder?.finish()
        recorder = writer
    }

    deinit {
        flushGap()
        recorder?.finish()
    }

    func configure(_ next: RelaySettings?, state: inout MacState) {
        let keyChanged = settings?.key != next?.key
        settings = next
        generation = UUID()
        state.paired = next != nil
        state.port = next?.port ?? RelayProtocol.defaultPort
        state.control = next?.control == true
        state.logs = next?.logs == true
        state.serverError = nil
        if next == nil || keyChanged {
            state.logError = nil
        }
        if !state.enabled { state.status = .off }
        record(.configure(generation, next))
    }

    func record(_ item: RelayInput) {
        guard let recorder else { return }
        // Never discard a permission change or connection boundary under load.
        if case .bytes = item {
            guard queued < 4096 else {
                dropped += 1
                return
            }
            queued += 1
        }
        flushGap()
        recorder.yield(item)
    }

    func resetLogs(_ reply: CheckedContinuation<Void, any Error>) {
        guard let recorder, case .enqueued = recorder.yield(.resetLogs(reply)) else {
            reply.resume(throwing: RelayError.disconnected)
            return
        }
    }

    private func flushGap() {
        guard dropped > 0 else { return }
        recorder?.yield(.gap(dropped))
        dropped = 0
    }

    func consumed(_ count: Int) {
        queued = max(0, queued - count)
        // A saturated burst may end without another event to report its last gap.
        flushGap()
    }
}

extension GlassesRuntime {
    func startRecorder() {
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        macRelay.attach(writer)
        let service = RelayService(runtime: self)
        Task { await service.process(stream) }
        loadMac()
    }

    func canShareLogs(generation: UUID) -> Bool {
        macRelay.generation == generation && macRelay.settings?.logs == true
    }

    func loadMac() {
        do {
            applyMac(try macStore.read())
        } catch {
            applyMac(nil, keyError: "Couldn’t read Mac Link settings. " + error.localizedDescription)
        }
    }

    func record(_ item: RelayInput) { macRelay.record(item) }
    func consumedRecords(_ count: Int) { macRelay.consumed(count) }

    public func createMacPairing() throws {
        guard !state.mac.paired, !state.mac.resetting, state.mac.keyError == nil else { throw RelayError.notConfigured }
        let next = try RelaySettings(key: Handshake.random(count: 32))
        try saveMac(next)
    }

    public func pairingFileData() throws -> Data {
        guard let settings = macRelay.settings else { throw RelayError.notConfigured }
        let address = try TailscaleNetwork.selectedInterface().address
        let pairing = try RelayPairing(address: address, key: settings.key)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(pairing)
    }

    public func allowMac(_ permission: MacPermission, _ enabled: Bool) throws {
        guard !state.mac.resetting, var settings = macRelay.settings else { throw RelayError.notConfigured }
        switch permission {
        case .control: settings.control = enabled
        case .logs: settings.logs = enabled
        }
        try saveMac(settings)
    }

    public func resetMacLink() async throws {
        guard !state.mac.resetting else { throw RelayError.disconnected }
        state.mac.resetting = true
        var disabled = macRelay.settings
        disabled?.control = false
        disabled?.logs = false
        applyMac(disabled, keyError: state.mac.keyError)
        do {
            // Queue behind prior writes and the revocation on the same recorder stream.
            try await withCheckedThrowingContinuation { macRelay.resetLogs($0) }
            try macStore.delete()
        } catch {
            state.mac.resetting = false
            publish()
            throw error
        }
        state.mac.resetting = false
        applyMac(nil)
    }

    public func clearAllLogs() {
        logJob?.revokeForwarding()
        record(.clearLogs)
        publish()
    }

    public func showMacLink(_ visible: Bool) {
        record(.visibility(visible))
        if visible && state.mac.keyError != nil { refreshMacLink() }
    }

    public func refreshMacLink() {
        guard !state.mac.resetting else { return }
        if state.mac.keyError != nil { loadMac() } else { record(.refresh) }
    }

    private func saveMac(_ settings: RelaySettings) throws {
        try macStore.save(settings)
        applyMac(settings)
    }

    func applyMac(_ settings: RelaySettings?, keyError: String? = nil) {
        state.mac.keyError = keyError
        if settings?.continuesLogging(from: macRelay.settings) != true {
            logJob?.revokeForwarding()
        }
        if settings?.control != true || settings?.key != macRelay.settings?.key {
            cancelPendingRemoteWrite(.stale)
        }
        macRelay.configure(settings, state: &state.mac)
        notifyMac()
        publish()
    }

    func notifyMac() {
        let connected: Bool
        if case .connected = state.accessory { connected = true } else { connected = false }
        record(.glasses(state.connection.ready ? device?.id : nil, connected))
    }

    func performRemoteSend(
        id: UUID, link: Link, bytes: Data, expectedGeneration: UUID
    ) async -> RelayResponse {
        guard expectedGeneration == macRelay.generation else {
            return RelayResponse(
                id: id, result: .error(code: .stale, message: "Mac Link settings changed.", resume: nil))
        }
        guard macRelay.settings?.control == true else {
            return RelayResponse(
                id: id,
                result: .error(code: .disabled, message: "Mac control is turned off on this iPhone.", resume: nil))
        }
        guard !bytes.isEmpty, bytes.count <= RelayProtocol.maxSendBytes else {
            return RelayResponse(
                id: id,
                result: .error(
                    code: .invalid,
                    message: "Payload must be between 1 and \(RelayProtocol.maxSendBytes) bytes.",
                    resume: nil))
        }
        guard pendingRemoteWrite == nil else {
            return RelayResponse(
                id: id,
                result: .error(code: .busy, message: "Another remote write is already in progress.", resume: nil))
        }
        guard state.connection.ready, let connection = device?.id else {
            return RelayResponse(
                id: id,
                result: .error(code: .noGlasses, message: "Glasses aren’t connected.", resume: nil))
        }
        if link == .mfi {
            guard case .connected = state.accessory else {
                return RelayResponse(
                    id: id,
                    result: .error(code: .linkUnavailable, message: "MFi link isn’t available.", resume: nil))
            }
        }

        let outcome = await withCheckedContinuation { continuation in
            let pending = PendingRemoteWrite(link: link, reply: continuation)
            pendingRemoteWrite = pending
            remoteWriteTimeout.arm(at: pending.deadline) { pending.cancel(.stale) }
            request(.remoteWrite(pending, connection, bytes))
        }
        remoteWriteTimeout.cancel()
        pendingRemoteWrite = nil

        switch outcome {
        case .queued:
            return RelayResponse(id: id, result: .queued(connection: connection, link: link, bytes: bytes.count))
        case .noGlasses:
            return RelayResponse(
                id: id, result: .error(code: .noGlasses, message: "Glasses disconnected before queueing.", resume: nil))
        case .linkUnavailable:
            return RelayResponse(
                id: id, result: .error(code: .linkUnavailable, message: "\(link.rawValue.uppercased()) link isn’t ready.", resume: nil))
        case .busy:
            return RelayResponse(
                id: id, result: .error(code: .busy, message: "The \(link.rawValue.uppercased()) send queue is full.", resume: nil))
        case .stale:
            return RelayResponse(
                id: id, result: .error(code: .stale, message: "The write was cancelled before queueing.", resume: nil))
        }
    }

    func cancelPendingRemoteWrite(_ outcome: RemoteWriteOutcome, link: Link? = nil) {
        guard let pending = pendingRemoteWrite, link == nil || pending.link == link else { return }
        pending.cancel(outcome)
    }

    func updateMacStatus(
        _ status: MacState.Status,
        address: String?,
        port: UInt16,
        stats: LogStatistics?,
        serverError: String?,
        logError: String?,
        generation: UUID
    ) {
        guard generation == macRelay.generation else { return }
        let previous = state.mac
        state.mac.status = status
        state.mac.address = address
        state.mac.port = port
        if let stats { state.mac.stats = stats }
        state.mac.serverError = serverError
        state.mac.logError = logError
        if state.mac != previous { publish() }
    }
}

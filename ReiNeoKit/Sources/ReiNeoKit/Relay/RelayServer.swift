import Foundation
import Network

package struct RelayEndpointBinding: Sendable {
    package let address: String
    package let port: UInt16
    package let listener: NWListener
}

package struct RelayBindError: LocalizedError, Sendable {
    package let message: String
    package var errorDescription: String? { message }
}

package struct RelayNetworkEnvironment: Sendable {
    package let resolveAddress: @Sendable () -> Result<String, RelayBindError>
    package let bind: @Sendable (_ key: Data, _ port: UInt16, _ interfaces: [NWInterface]) throws -> RelayEndpointBinding
    package let allowRemote: @Sendable (_ endpoint: NWEndpoint) -> Bool
    package let usePathMonitor: Bool

    package static var live: Self {
        Self(
            resolveAddress: {
                switch TailscaleNetwork.resolve() {
                case .found(let iface): return .success(iface.address)
                case .none: return .failure(RelayBindError(message: "Tailscale isn’t connected on this iPhone."))
                case .ambiguous(let list):
                    let ips = list.map(\.address).joined(separator: ", ")
                    return .failure(RelayBindError(message: "Multiple Tailscale interfaces detected (\(ips))."))
                }
            },
            bind: { key, port, availableInterfaces in
                let iface: TailscaleInterface
                switch TailscaleNetwork.resolve() {
                case .found(let found): iface = found
                case .none: throw RelayBindError(message: "Tailscale isn’t connected on this iPhone.")
                case .ambiguous(let list):
                    let ips = list.map(\.address).joined(separator: ", ")
                    throw RelayBindError(message: "Multiple Tailscale interfaces detected (\(ips)).")
                }
                guard let ipv4 = IPv4Address(iface.address), let nwPort = NWEndpoint.Port(rawValue: port) else {
                    throw RelayBindError(message: "Invalid Tailscale bind endpoint \(iface.address):\(port).")
                }
                let matched = availableInterfaces.first { $0.index == Int(iface.index) || $0.name == iface.name }
                let params = RelaySocket.parameters(
                    key: key,
                    localEndpoint: .hostPort(host: .ipv4(ipv4), port: nwPort),
                    interface: matched)
                let listener = try NWListener(using: params)
                return RelayEndpointBinding(address: iface.address, port: port, listener: listener)
            },
            allowRemote: { TailscaleNetwork.isAllowedRemote($0) },
            usePathMonitor: true)
    }

    package static func loopback(allowRemote: @escaping @Sendable (NWEndpoint) -> Bool = { _ in true }) -> Self {
        Self(
            resolveAddress: { .success("127.0.0.1") },
            bind: { key, _, _ in
                let params = RelaySocket.parameters(
                    key: key, localEndpoint: .hostPort(host: .ipv4(.loopback), port: .any))
                let listener = try NWListener(using: params)
                return RelayEndpointBinding(address: "127.0.0.1", port: 0, listener: listener)
            },
            allowRemote: allowRemote,
            usePathMonitor: false)
    }
}

/// Owns the iPhone Mac Link listener and the SQLite trace journal off the Bluetooth/UI event loop.
actor RelayService {
    private struct CaptureKey: Hashable {
        let connection: UUID
        let link: Link
        let direction: TraceRecord.Kind
    }

    private weak var runtime: GlassesRuntime?
    private let file: URL
    private let cleanLegacyDB: Bool
    private let retentionBytes: Int64
    private let environment: RelayNetworkEnvironment
    private let maxConnections = 8
    private let requestTimeout: Duration

    private var journal: TraceJournal?
    private var captures: [CaptureKey: TraceCapture] = [:]
    private var settings: RelaySettings?
    private var initialized = false
    private var generation = UUID()

    private var listener: NWListener?
    private var listenerID: UUID?
    private var listenerReady = false
    private var listenerKey: Data?
    private var listenerAddress: String?
    private var listenerPort: UInt16?
    private var detectedAddress: String?

    private var pathMonitor: NWPathMonitor?
    private var availableInterfaces: [NWInterface] = []

    private var activeSockets: [UUID: RelaySocket] = [:]
    private var serverError: String?
    private var logError: String?

    init(
        runtime: GlassesRuntime,
        file: URL? = nil,
        retentionBytes: Int64 = RelayProtocol.defaultRetentionBytes,
        environment: RelayNetworkEnvironment = .live,
        requestTimeout: Duration = .seconds(10)
    ) {
        self.runtime = runtime
        if let file {
            self.file = file
            self.cleanLegacyDB = false
        } else {
            self.file = LocalStorage.Category.logs.directory.appending(path: "mac-link-v2.sqlite")
            self.cleanLegacyDB = true
        }
        self.retentionBytes = retentionBytes
        self.environment = environment
        self.requestTimeout = requestTimeout
    }

    func process(_ stream: AsyncStream<RelayInput>) async {
        if cleanLegacyDB {
            let legacy = LocalStorage.Category.logs.directory.appending(path: "mac.sqlite")
            try? TraceJournal.destroy(file: legacy)
        }
        startPathMonitor()
        reconcileAddressOnly()
        await reportStatus()

        for await item in stream {
            switch item {
            case .configure(let nextGeneration, let nextSettings):
                await handleConfigure(nextGeneration, nextSettings)
            case .glasses(let active, let mfi):
                handleGlasses(active: active, mfi: mfi)
            case .diagnostic(let entry):
                guard settings?.logs == true else { continue }
                append([
                    TraceRecord(
                        id: entry.id, time: entry.date, connection: entry.connection,
                        kind: .diagnostic, text: entry.message)
                ])
                await reportStatus()
            case .deviceLogs(let records):
                guard settings?.logs == true else { continue }
                append(records)
                await reportStatus()
            case .bytes(let connection, let link, let direction, let data, let time):
                await runtime?.consumedRecords(1)
                guard settings?.logs == true else { continue }
                let key = CaptureKey(connection: connection, link: link, direction: direction)
                var capture = captures[key] ?? TraceCapture(connection: connection, link: link, direction: direction)
                let records = capture.append(data, time: time)
                captures[key] = capture
                append(records)
                if !records.isEmpty { await reportStatus() }
            case .gap(let count):
                guard settings?.logs == true else { continue }
                recordDrop(count)
                await reportStatus()
            case .foreground, .refresh:
                await handleRefresh()
            case .clearLogs:
                await handleClearLogs()
            }
        }
        shutdown()
    }

    var currentPort: UInt16? { listenerReady ? listenerPort : nil }

    private func shutdown() {
        stopPathMonitor()
        stopListener()
        finishCaptures(discard: false)
        journal = nil
    }

    private func startPathMonitor() {
        guard environment.usePathMonitor, pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let interfaces = path.availableInterfaces
            Task { await self?.pathChanged(interfaces) }
        }
        monitor.start(queue: .global(qos: .utility))
        pathMonitor = monitor
    }

    private func stopPathMonitor() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func pathChanged(_ interfaces: [NWInterface]) async {
        availableInterfaces = interfaces
        await handleRefresh()
    }

    private func handleConfigure(_ nextGeneration: UUID, _ nextSettings: RelaySettings?) async {
        let first = !initialized
        initialized = true
        let previous = settings
        generation = nextGeneration
        settings = nextSettings

        let keyChanged = previous?.key != nextSettings?.key
        let loggingContinues = nextSettings?.continuesLogging(from: previous) == true

        if first {
            if nextSettings == nil {
                stopListener()
                finishCaptures(discard: true)
                destroyJournalWithoutRecreating()
            }
        } else if nextSettings == nil {
            stopListener()
            finishCaptures(discard: true)
            destroyJournalWithoutRecreating()
        } else if keyChanged {
            stopListener()
            finishCaptures(discard: true)
            wipeJournal()
        } else if !loggingContinues {
            finishCaptures(discard: true)
        }

        if let nextSettings, nextSettings.enabled {
            let needsRestart =
                listener == nil
                || !listenerReady
                || listenerKey != nextSettings.key
                || listenerPort != nextSettings.port
            if needsRestart {
                startListener(key: nextSettings.key, port: nextSettings.port)
            } else {
                reconcileAddressOnly()
                if detectedAddress != listenerAddress {
                    startListener(key: nextSettings.key, port: nextSettings.port)
                }
            }
        } else {
            stopListener()
            serverError = nil
            reconcileAddressOnly()
        }
        await reportStatus()
    }

    private func handleRefresh() async {
        reconcileAddressOnly()
        guard let settings, settings.enabled else {
            serverError = nil
            await reportStatus()
            return
        }
        if listener == nil || !listenerReady || detectedAddress != listenerAddress {
            startListener(key: settings.key, port: settings.port)
        }
        await reportStatus()
    }

    private func handleClearLogs() async {
        finishCaptures(discard: true)
        wipeJournal()
        await reportStatus()
    }

    private func handleGlasses(active: UUID?, mfi: Bool) {
        let expired = captures.keys.filter { key in
            key.connection != active || (key.link == .mfi && !mfi)
        }
        for key in expired {
            guard var capture = captures.removeValue(forKey: key) else { continue }
            let remaining = capture.finish()
            if settings?.logs == true { append(remaining) }
        }
    }

    private func finishCaptures(discard: Bool) {
        let active = captures
        captures.removeAll()
        guard !discard, settings?.logs == true else { return }
        for (_, var capture) in active {
            append(capture.finish())
        }
    }

    private func reconcileAddressOnly() {
        switch environment.resolveAddress() {
        case .success(let address): detectedAddress = address
        case .failure: detectedAddress = nil
        }
    }

    private func startListener(key: Data, port: UInt16) {
        stopListener()
        do {
            let bound = try environment.bind(key, port, availableInterfaces)
            let token = UUID()
            listener = bound.listener
            listenerID = token
            listenerReady = false
            listenerKey = key
            listenerAddress = bound.address
            listenerPort = bound.port
            detectedAddress = bound.address
            serverError = nil

            bound.listener.stateUpdateHandler = { [weak self] state in
                Task { await self?.listenerStateChanged(state, id: token) }
            }
            bound.listener.newConnectionHandler = { [weak self] connection in
                Task { await self?.accept(connection, listenerID: token) }
            }
            bound.listener.start(queue: .global(qos: .utility))
        } catch {
            listener = nil
            listenerID = nil
            listenerReady = false
            listenerKey = nil
            listenerAddress = nil
            listenerPort = nil
            reconcileAddressOnly()
            serverError = error.localizedDescription
        }
    }

    private func stopListener() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        listenerID = nil
        listenerReady = false
        listenerKey = nil
        listenerAddress = nil
        listenerPort = nil
        for socket in activeSockets.values { socket.cancel() }
        activeSockets.removeAll()
    }

    private func listenerStateChanged(_ state: NWListener.State, id: UUID) async {
        guard id == listenerID, let listener else { return }
        switch state {
        case .ready:
            listenerReady = true
            if let assigned = listener.port?.rawValue { listenerPort = assigned }
            serverError = nil
            await reportStatus()
        case .failed(let error):
            stopListener()
            reconcileAddressOnly()
            serverError = "Mac Link couldn’t listen (\(error.localizedDescription))."
            await reportStatus()
        case .waiting(let error):
            stopListener()
            reconcileAddressOnly()
            serverError = "Mac Link listener isn’t ready (\(error.localizedDescription))."
            await reportStatus()
        case .cancelled:
            if id == listenerID {
                listenerReady = false
                await reportStatus()
            }
        default:
            break
        }
    }

    private func accept(_ connection: NWConnection, listenerID id: UUID) {
        guard id == listenerID, listenerReady, settings?.enabled == true else {
            connection.cancel()
            return
        }
        guard activeSockets.count < maxConnections else {
            connection.cancel()
            return
        }
        guard environment.allowRemote(connection.endpoint) else {
            connection.cancel()
            return
        }
        let socket = RelaySocket(connection)
        let connectionID = UUID()
        let capturedGeneration = generation
        activeSockets[connectionID] = socket
        Task.detached(priority: .utility) { [weak self] in
            await self?.serve(connectionID: connectionID, socket: socket, expectedGeneration: capturedGeneration)
        }
    }

    private nonisolated func serve(connectionID: UUID, socket: RelaySocket, expectedGeneration: UUID) async {
        defer {
            socket.cancel()
            Task { await self.releaseConnection(connectionID) }
        }
        do {
            let timeout = requestTimeout
            let request = try await socket.withTimeout(timeout) {
                try await socket.receive(RelayRequest.self)
            }
            if let local = socket.currentPath?.localEndpoint,
                !(await self.isValidLocalEndpoint(local))
            {
                return
            }
            let response = await self.handle(request: request, expectedGeneration: expectedGeneration)
            try await socket.withTimeout(timeout) {
                try await socket.send(response)
            }
        } catch {
            // Connection closed, timed out, or failed TLS-PSK handshake.
        }
    }

    private func isValidLocalEndpoint(_ endpoint: NWEndpoint) -> Bool {
        guard let expected = listenerAddress,
            let actual = TailscaleNetwork.ipv4String(from: endpoint)
        else { return true }
        return actual == expected
    }

    private func releaseConnection(_ id: UUID) {
        activeSockets.removeValue(forKey: id)
    }

    private func handle(request: RelayRequest, expectedGeneration: UUID) async -> RelayResponse {
        guard request.version == RelayProtocol.version else {
            return RelayResponse(
                id: request.id,
                result: .error(
                    code: .incompatible,
                    message: "Unsupported Mac Link protocol version \(request.version).",
                    resume: nil))
        }
        switch request.op {
        case .send(let link, let bytes):
            guard let runtime else {
                return RelayResponse(
                    id: request.id,
                    result: .error(code: .stale, message: "Runtime is unavailable.", resume: nil))
            }
            return await runtime.performRemoteSend(
                id: request.id, link: link, bytes: bytes, expectedGeneration: expectedGeneration)
        case .logs(let after, let limit):
            return readLogs(id: request.id, after: after, limit: limit, expectedGeneration: expectedGeneration)
        }
    }

    private func readLogs(
        id: UUID, after: LogsAfter, limit: Int?, expectedGeneration: UUID
    ) -> RelayResponse {
        guard expectedGeneration == generation else {
            return RelayResponse(
                id: id,
                result: .error(code: .stale, message: "Mac Link settings changed.", resume: nil))
        }
        guard settings?.logs == true else {
            return RelayResponse(
                id: id,
                result: .error(code: .disabled, message: "Log sharing is turned off on this iPhone.", resume: nil))
        }
        do {
            let store = try openJournal()
            let read = try store.read(after: after, limit: limit ?? RelayProtocol.defaultLogLimit)
            switch read {
            case .page(let page):
                return RelayResponse(id: id, result: .logs(page))
            case .expired(let resume):
                return RelayResponse(
                    id: id,
                    result: .error(
                        code: .cursorExpired,
                        message: "Older logs were evicted before this cursor.",
                        resume: resume))
            case .reset(let resume):
                return RelayResponse(
                    id: id,
                    result: .error(
                        code: .cursorReset,
                        message: "The log store was reset or re-paired.",
                        resume: resume))
            case .invalid(let reason):
                return RelayResponse(
                    id: id,
                    result: .error(code: .invalid, message: reason, resume: nil))
            }
        } catch {
            logError = error.localizedDescription
            return RelayResponse(
                id: id,
                result: .error(code: .storageError, message: error.localizedDescription, resume: nil))
        }
    }

    private func openJournal() throws -> TraceJournal {
        if let journal { return journal }
        let opened = try TraceJournal(file: file, retentionBytes: retentionBytes)
        journal = opened
        return opened
    }

    private func append(_ records: [TraceRecord]) {
        guard !records.isEmpty else { return }
        do {
            try openJournal().append(records)
            logError = nil
        } catch {
            logError = error.localizedDescription
        }
    }

    private func recordDrop(_ count: Int) {
        do {
            try openJournal().recordDropped(count)
            logError = nil
        } catch {
            logError = error.localizedDescription
        }
    }

    private func destroyJournalWithoutRecreating() {
        journal = nil
        do {
            try TraceJournal.destroy(file: file)
            logError = nil
        } catch {
            logError = error.localizedDescription
        }
    }

    private func wipeJournal() {
        if let journal {
            do {
                try journal.reset()
                logError = nil
                return
            } catch {
                self.journal = nil
            }
        }
        do {
            try TraceJournal.destroy(file: file)
            journal = try TraceJournal(file: file, retentionBytes: retentionBytes)
            logError = nil
        } catch {
            journal = nil
            logError = error.localizedDescription
        }
    }

    private func reportStatus() async {
        let stats: LogStatistics?
        if FileManager.default.fileExists(atPath: file.path) || journal != nil {
            do {
                stats = try openJournal().statistics()
                logError = nil
            } catch {
                stats = nil
                logError = error.localizedDescription
            }
        } else {
            stats = LogStatistics()
        }

        let status: MacState.Status
        if settings?.enabled != true {
            status = .off
        } else if listenerReady {
            status = .relaying
        } else {
            status = .unavailable
        }

        let reportedPort = listenerReady ? (listenerPort ?? settings?.port) : settings?.port
        await runtime?.updateMacStatus(
            status,
            address: detectedAddress,
            port: reportedPort ?? RelayProtocol.defaultPort,
            stats: stats,
            serverError: settings?.enabled == true ? serverError : nil,
            logError: logError,
            generation: generation)
    }
}

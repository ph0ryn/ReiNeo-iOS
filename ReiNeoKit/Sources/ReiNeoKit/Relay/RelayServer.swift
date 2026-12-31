import Foundation
import Network

struct RelayNetworkEnvironment: Sendable {
    let resolve: @Sendable () throws -> TailscaleInterface
    let bind: @Sendable (Data, UInt16, TailscaleInterface, [NWInterface]) throws -> NWListener
    let allowRemote: @Sendable (NWEndpoint) -> Bool
    let usePathMonitor: Bool

    static let live = Self(
        resolve: { try TailscaleNetwork.selectedInterface() },
        bind: { key, port, iface, availableInterfaces in
            guard let ipv4 = IPv4Address(iface.address), let nwPort = NWEndpoint.Port(rawValue: port) else {
                throw RelayBindError(message: "Invalid Tailscale bind endpoint \(iface.address):\(port).")
            }
            let matched = availableInterfaces.first { $0.index == Int(iface.index) || $0.name == iface.name }
            let params = RelaySocket.parameters(
                key: key,
                localEndpoint: .hostPort(host: .ipv4(ipv4), port: nwPort),
                interface: matched)
            return try NWListener(using: params)
        },
        allowRemote: { TailscaleNetwork.isAllowedRemote($0) },
        usePathMonitor: true)
}

/// Owns the iPhone Mac Link listener and the SQLite trace journal off the Bluetooth/UI event loop.
actor RelayService {
    private struct CaptureKey: Hashable {
        let connection: UUID
        let link: Link
        let direction: TraceRecord.Kind
    }

    private struct Listener {
        let id = UUID()
        let socket: NWListener
        let interface: TailscaleInterface
        let key: Data
        let port: UInt16
        var ready = false
    }

    private weak var runtime: GlassesRuntime?
    private let file: URL
    private let environment: RelayNetworkEnvironment
    private let maxConnections = 8
    private let isLogsAuthorized: (@Sendable (UUID) async -> Bool)?

    private var journal: TraceJournal?
    private var captures: [CaptureKey: TraceCapture] = [:]
    private var settings: RelaySettings?
    private var generation = UUID()

    private var listener: Listener?
    private var detectedAddress: String?

    private var pathMonitor: NWPathMonitor?
    private var availableInterfaces: [NWInterface] = []

    private var activeSockets: [UUID: RelaySocket] = [:]
    private var serverError: String?
    private var logError: String?

    init(
        runtime: GlassesRuntime,
        file: URL = LocalStorage.Category.logs.directory.appending(path: "mac-link-v2.sqlite"),
        environment: RelayNetworkEnvironment = .live,
        isLogsAuthorized: (@Sendable (UUID) async -> Bool)? = nil
    ) {
        self.runtime = runtime
        self.file = file
        self.environment = environment
        self.isLogsAuthorized = isLogsAuthorized
    }

    func process(_ stream: AsyncStream<RelayInput>) async {
        startPathMonitor()
        await refresh()

        for await item in stream {
            switch item {
            case .configure(let nextGeneration, let nextSettings):
                if nextSettings?.continuesLogging(from: settings) != true { captures.removeAll() }
                generation = nextGeneration
                settings = nextSettings
                await refresh()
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
                // A gap has no link or direction, so every partial frame is suspect.
                finishCaptures(dropped: count)
                await reportStatus()
            case .refresh:
                await refresh()
            case .clearLogs:
                await wipeJournal()
            case .resetLogs(let reply):
                await wipeJournal(reply)
            }
        }
        shutdown()
    }

    private func shutdown() {
        stopPathMonitor()
        stopListener()
        finishCaptures()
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
        await refresh()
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

    private func finishCaptures(dropped: Int = 0) {
        let active = captures
        captures.removeAll()
        guard settings?.logs == true else { return }
        let remaining = active.values.flatMap { capture in
            var capture = capture
            return capture.finish()
        }
        append(remaining, dropped: dropped)
    }

    private func refresh() async {
        detectedAddress = nil
        do {
            let interface = try environment.resolve()
            detectedAddress = interface.address
            try reconcileListener(on: interface)
            serverError = nil
        } catch {
            stopListener()
            serverError = error.localizedDescription
        }
        await reportStatus()
    }

    private func reconcileListener(on interface: TailscaleInterface) throws {
        guard let settings, settings.enabled else {
            stopListener()
            return
        }
        if let listener, listener.interface == interface, listener.key == settings.key, listener.port == settings.port {
            return
        }
        stopListener()
        let socket = try environment.bind(settings.key, settings.port, interface, availableInterfaces)
        let binding = Listener(socket: socket, interface: interface, key: settings.key, port: settings.port)
        let token = binding.id
        listener = binding
        socket.stateUpdateHandler = { [weak self] state in
            Task { await self?.listenerStateChanged(state, id: token) }
        }
        socket.newConnectionHandler = { [weak self] connection in
            Task { await self?.accept(connection, listenerID: token) }
        }
        socket.start(queue: .global(qos: .utility))
    }

    private func stopListener() {
        listener?.socket.stateUpdateHandler = nil
        listener?.socket.newConnectionHandler = nil
        listener?.socket.cancel()
        listener = nil
        for socket in activeSockets.values { socket.cancel() }
        activeSockets.removeAll()
    }

    private func listenerStateChanged(_ state: NWListener.State, id: UUID) async {
        guard id == listener?.id else { return }
        switch state {
        case .ready:
            listener?.ready = true
            serverError = nil
        case .failed(let error):
            stopListener()
            serverError = "Mac Link couldn’t listen (\(error.localizedDescription))."
        case .waiting(let error):
            stopListener()
            serverError = "Mac Link listener isn’t ready (\(error.localizedDescription))."
        case .cancelled:
            stopListener()
        default:
            return
        }
        await reportStatus()
    }

    private func accept(_ connection: NWConnection, listenerID id: UUID) {
        guard id == listener?.id, listener?.ready == true, settings?.enabled == true else {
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
            let timeout = Duration.seconds(10)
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
        guard let expected = listener?.interface.address,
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
            let stale = RelayResponse(
                id: request.id,
                result: .error(code: .stale, message: "Mac Link settings changed.", resume: nil))
            guard expectedGeneration == generation else { return stale }
            guard settings?.logs == true else {
                return RelayResponse(
                    id: request.id,
                    result: .error(code: .disabled, message: "Log sharing is turned off on this iPhone.", resume: nil))
            }
            let response = readLogs(id: request.id, after: after, limit: limit)
            if let isLogsAuthorized {
                guard await isLogsAuthorized(expectedGeneration), expectedGeneration == generation else { return stale }
            }
            return response
        }
    }

    private func readLogs(id: UUID, after: LogsAfter, limit: Int?) -> RelayResponse {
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
        let opened = try TraceJournal(file: file)
        journal = opened
        return opened
    }

    private func append(_ records: [TraceRecord], dropped: Int = 0) {
        guard !records.isEmpty || dropped > 0 else { return }
        do {
            let store = try openJournal()
            try store.recordDropped(dropped)
            try store.append(records)
            logError = nil
        } catch {
            logError = error.localizedDescription
        }
    }

    private func wipeJournal(_ reply: CheckedContinuation<Void, any Error>? = nil) async {
        captures.removeAll()
        do {
            if reply == nil && journal == nil {
                try TraceJournal.destroy(file: file)
            } else {
                try openJournal().reset()
            }
            logError = nil
            await reportStatus()
            reply?.resume()
        } catch {
            logError = error.localizedDescription
            await reportStatus()
            reply?.resume(throwing: error)
        }
    }

    private func reportStatus() async {
        let stats: LogStatistics?
        var statsError: String?
        if FileManager.default.fileExists(atPath: file.path) || journal != nil {
            do {
                stats = try openJournal().statistics()
            } catch {
                stats = nil
                statsError = error.localizedDescription
            }
        } else {
            stats = LogStatistics()
        }

        let status: MacState.Status
        if settings?.enabled != true {
            status = .off
        } else if listener?.ready == true {
            status = .relaying
        } else {
            status = .unavailable
        }

        let reportedPort = listener?.ready == true ? listener?.socket.port?.rawValue : nil
        await runtime?.updateMacStatus(
            status,
            address: detectedAddress,
            port: reportedPort ?? settings?.port ?? RelayProtocol.defaultPort,
            stats: stats,
            serverError: settings?.enabled == true ? serverError : nil,
            logError: logError ?? statsError,
            generation: generation)
    }
}

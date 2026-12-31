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
    private let batchSize = 64
    private let flushInterval: Duration
    private let isLogsAuthorized: @Sendable (UUID) async -> Bool

    private var journal: TraceJournal?
    private var journalEpoch = UUID()
    private var pending: [TraceRecord] = []
    private let flushDeadline = SessionDeadline()
    private let statisticsDeadline = SessionDeadline()
    private var captures: [CaptureKey: TraceCapture] = [:]
    private var settings: RelaySettings?
    private var generation = UUID()

    private var listener: Listener?
    private var detectedAddress: String?

    private var viewVisible = false
    private var pathMonitor: NWPathMonitor?
    private var availableInterfaces: [NWInterface] = []

    private var activeSockets: [UUID: RelaySocket] = [:]
    private var logWaiters: [UUID: Task<Void, Never>] = [:]
    private var serverError: String?
    private var logError: String?

    var waitingLogReaders: Int { logWaiters.count }

    init(
        runtime: GlassesRuntime,
        file: URL = LocalStorage.Category.logs.directory.appending(path: "mac-link-v2.sqlite"),
        environment: RelayNetworkEnvironment = .live,
        flushInterval: Duration = .milliseconds(100),
        isLogsAuthorized: (@Sendable (UUID) async -> Bool)? = nil
    ) {
        self.runtime = runtime
        self.file = file
        self.environment = environment
        self.flushInterval = flushInterval
        self.isLogsAuthorized = isLogsAuthorized ?? { [weak runtime] generation in
            await runtime?.canShareLogs(generation: generation) == true
        }
    }

    func process(_ stream: AsyncStream<RelayInput>) async {
        for await item in stream {
            switch item {
            case .configure(let nextGeneration, let nextSettings):
                flush()
                wakeLogReaders()
                if nextSettings?.continuesLogging(from: settings) != true { captures.removeAll() }
                generation = nextGeneration
                settings = nextSettings
                await refresh()
            case .glasses(let active, let mfi):
                finishCaptures(except: active, mfi: mfi)
            case .diagnostic(let entry):
                guard settings?.logs == true else { continue }
                append([
                    TraceRecord(
                        id: entry.id, time: entry.date, connection: entry.connection,
                        kind: .diagnostic, text: entry.message)
                ])
            case .deviceLogs(let records):
                guard settings?.logs == true else { continue }
                // A completed diagnostic archive is already a batch.
                pending.append(contentsOf: records)
                flush()
            case .bytes(let connection, let link, let direction, let data, let time):
                await runtime?.consumedRecords(1)
                guard settings?.logs == true else { continue }
                let key = CaptureKey(connection: connection, link: link, direction: direction)
                let records = captures[key, default: TraceCapture(connection: connection, link: link, direction: direction)]
                    .append(data, time: time)
                append(records)
            case .gap(let count):
                guard settings?.logs == true else { continue }
                // A gap has no link or direction, so every partial frame is suspect.
                finishCaptures(dropped: count)
                await reportStatus()
            case .visibility(let visible):
                guard visible != viewVisible else { continue }
                viewVisible = visible
                if let settings, !settings.enabled || (visible && listener == nil) { await refresh() }
            case .refresh:
                if needsNetwork { await refresh() }
            case .clearLogs:
                await wipeJournal()
            case .resetLogs(let reply):
                await wipeJournal(reply)
            }
        }
        finishCaptures()
        stopPathMonitor()
        stopListener()
        statisticsDeadline.cancel()
        journal = nil
    }

    private var needsNetwork: Bool {
        guard let settings else { return false }
        return settings.enabled || viewVisible
    }

    private func startPathMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            guard let monitor else { return }
            let interfaces = path.availableInterfaces
            Task { await self?.pathChanged(interfaces, from: monitor) }
        }
        monitor.start(queue: .global(qos: .utility))
        pathMonitor = monitor
    }

    private func stopPathMonitor() {
        pathMonitor?.cancel()
        pathMonitor = nil
        availableInterfaces = []
    }

    private func pathChanged(_ interfaces: [NWInterface], from monitor: NWPathMonitor) async {
        guard monitor === pathMonitor else { return }
        availableInterfaces = interfaces
        await refresh()
    }

    private func finishCaptures(except active: UUID? = nil, mfi: Bool = false, dropped: Int = 0) {
        let expired = captures.keys.filter { key in
            key.connection != active || (key.link == .mfi && !mfi)
        }
        for key in expired {
            guard var capture = captures.removeValue(forKey: key) else { continue }
            pending.append(contentsOf: capture.finish())
        }
        flush(dropped: dropped)
    }

    private func refresh() async {
        detectedAddress = nil
        guard needsNetwork else {
            stopPathMonitor()
            stopListener()
            serverError = nil
            await reportStatus()
            return
        }
        if environment.usePathMonitor && pathMonitor == nil {
            startPathMonitor()
            await reportStatus()
            return
        }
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
        if !logWaiters.isEmpty { flush() }
        for socket in activeSockets.values { socket.cancel() }
        activeSockets.removeAll()
        wakeLogReaders()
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

    private func serve(connectionID: UUID, socket: RelaySocket, expectedGeneration: UUID) async {
        defer { releaseConnection(connectionID) }
        do {
            let timeout = Duration.seconds(10)
            let request = try await socket.withTimeout(timeout) {
                try await socket.receive(RelayRequest.self)
            }
            guard activeSockets[connectionID] != nil else { return }
            if let local = socket.currentPath?.localEndpoint, !isValidLocalEndpoint(local) { return }
            let response = await handle(
                request: request, connectionID: connectionID, expectedGeneration: expectedGeneration)
            guard activeSockets[connectionID] != nil else { return }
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
        activeSockets.removeValue(forKey: id)?.cancel()
        if let timer = logWaiters.removeValue(forKey: id) {
            flush()
            timer.cancel()
        }
    }

    private func wakeLogReaders() {
        for task in logWaiters.values { task.cancel() }
        logWaiters.removeAll()
    }

    private func handle(request: RelayRequest, connectionID: UUID, expectedGeneration: UUID) async -> RelayResponse {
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
        case .logs(let after, let limit, let waitMs):
            let stale = RelayResponse(
                id: request.id,
                result: .error(code: .stale, message: "Mac Link settings changed.", resume: nil))
            guard expectedGeneration == generation else { return stale }
            guard settings?.logs == true else {
                return RelayResponse(
                    id: request.id,
                    result: .error(code: .disabled, message: "Log sharing is turned off on this iPhone.", resume: nil))
            }
            guard (0...RelayProtocol.maxLogWaitMs).contains(waitMs) else {
                return RelayResponse(
                    id: request.id, result: .error(code: .invalid, message: "Invalid log wait duration.", resume: nil))
            }
            var response = readLogs(id: request.id, after: after, limit: limit, flushPending: waitMs == 0)
            if waitMs > 0, case .logs(let page) = response.result, page.records.isEmpty,
                let socket = activeSockets[connectionID]
            {
                let timer = Task<Void, Never> { try? await Task.sleep(for: .milliseconds(waitMs)) }
                logWaiters[connectionID] = timer
                socket.watchForDisconnect { [weak self] in
                    Task { await self?.releaseConnection(connectionID) }
                }
                await timer.value
                logWaiters.removeValue(forKey: connectionID)
                guard activeSockets[connectionID] != nil, expectedGeneration == generation else { return stale }
                response = readLogs(id: request.id, after: .cursor(page.next), limit: limit, flushPending: false)
            }
            let epoch = journalEpoch
            guard await isLogsAuthorized(expectedGeneration), expectedGeneration == generation else { return stale }
            // A clear can rotate the journal while the runtime checks permission.
            if epoch != journalEpoch, case .logs(let page) = response.result {
                return readLogs(id: request.id, after: .cursor(page.next), limit: limit, flushPending: false)
            }
            return response
        }
    }

    private func readLogs(id: UUID, after: LogsAfter, limit: Int?, flushPending: Bool = true) -> RelayResponse {
        if flushPending { flush() }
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
            Task { await reportStatus() }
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

    private func append(_ records: [TraceRecord]) {
        guard !records.isEmpty else { return }
        pending.append(contentsOf: records)
        if pending.count >= batchSize {
            flush()
        } else if flushDeadline.end == nil {
            flushDeadline.arm(after: flushInterval) { [weak self] in
                await self?.flushIfDue()
            }
        }
    }

    private func flushIfDue() {
        guard !Task.isCancelled else { return }
        flush()
    }

    private func flush(dropped: Int = 0) {
        guard !pending.isEmpty || dropped > 0 else { return }
        flushDeadline.cancel()
        let previousError = logError
        do {
            try openJournal().append(pending, dropped: dropped)
            logError = nil
        } catch {
            logError = error.localizedDescription
        }
        pending.removeAll(keepingCapacity: pending.count <= batchSize)
        wakeLogReaders()
        if logError != previousError {
            Task { await reportStatus() }
        } else if statisticsDeadline.end == nil {
            statisticsDeadline.arm(after: .seconds(1)) { [weak self] in
                await self?.reportStatisticsIfDue()
            }
        }
    }

    private func reportStatisticsIfDue() async {
        guard !Task.isCancelled else { return }
        await reportStatus()
    }

    private func wipeJournal(_ reply: CheckedContinuation<Void, any Error>? = nil) async {
        flush()
        captures.removeAll()
        journalEpoch = UUID()
        wakeLogReaders()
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
        statisticsDeadline.cancel()
        let stats: LogStatistics?
        var statsError: String?
        if journal != nil || FileManager.default.fileExists(atPath: file.path) {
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

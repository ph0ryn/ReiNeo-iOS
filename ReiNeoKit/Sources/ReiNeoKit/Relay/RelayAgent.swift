import Foundation

/// Serializes the trace journal independently of network writes and the device runtime.
actor RelayAgent {
    private struct Route: Hashable {
        let link: Link
        let direction: TraceRecord.Kind
    }

    private weak var runtime: GlassesRuntime?
    private var prefs: RelayPreferences?
    private var generation = UUID()
    private var active: UUID?
    private var hasMFi = false
    private var captures: [Route: TraceCapture] = [:]
    private var window = ReplyWindow()
    private let storeURL: URL
    private let makeSocket: @Sendable (RelayConfig) -> RelaySocket
    private var journal: TraceJournal?
    private var storageIssue: String?
    private var lastStats: ContinuousClock.Instant?
    private var statsTask: Task<Void, Never>?
    private var lostRecords = 0

    private var status: MacState.Status = .off
    private var socket: RelaySocket?
    private var output: AsyncStream<RelayMessage>.Continuation?
    private var monitor: Task<Void, Never>?
    private var retryDelay = 1
    private var lastResponse = Date.distantPast
    private var awaiting: Set<UUID> = []
    private var receipts: [UUID] = []
    private var receiptDeadline: Date?

    init(
        runtime: GlassesRuntime, file: URL? = nil,
        makeSocket: @escaping @Sendable (RelayConfig) -> RelaySocket = RelaySocket.init(config:)
    ) {
        self.runtime = runtime
        self.makeSocket = makeSocket
        storeURL = file ?? LocalStorage.Category.logs.directory.appending(path: "trace.sqlite")
    }

    func process(_ stream: AsyncStream<RelayInput>) async {
        var processed = 0
        for await input in stream {
            switch input {
            case .configure(let id, let new):
                disconnect()
                if new?.continuesLogging(from: prefs) != true { finishCapture() }
                generation = id
                prefs = new
                retryDelay = 1
                storageIssue = nil
                if prefs?.logs == true || FileManager.default.fileExists(atPath: storeURL.path) {
                    do { try openStore() } catch { storageIssue = error.localizedDescription }
                }
                connect()
                await update(force: true)
            case .glasses(let connection, let mfi):
                if active != connection {
                    finishCapture()
                    active = connection
                } else if !mfi && hasMFi {
                    finishCapture(link: .mfi)
                }
                hasMFi = mfi
                if status == .online { sendHello() }
            case .command(let request):
                if prefs?.control == true { window.open(request) }
            case .deviceLogs(let records):
                save(records)
                await update(force: true)
            case .diagnostic(let event):
                guard prefs?.logs == true else { continue }
                let safe = !TraceCapture.sensitive(event.message)
                save([
                    TraceRecord(
                        id: event.id, time: event.date, connection: event.connection,
                        kind: safe ? .diagnostic : .omitted,
                        text: safe ? event.message : "Authentication data excluded")
                ])
                await update()
            case .bytes(let id, let link, let direction, let bytes, let time):
                processed += 1
                if processed == 32 {
                    await runtime?.consumedRecords(processed)
                    processed = 0
                }
                guard prefs?.logs == true || (prefs?.control == true && status == .online) else { continue }
                let route = Route(link: link, direction: direction)
                if captures[route]?.connection != id {
                    if let old = captures[route]?.finish() { save(old) }
                    captures[route] = TraceCapture(connection: id, link: link, direction: direction)
                }
                guard let records = captures[route]?.append(bytes, time: time), !records.isEmpty else { continue }
                if prefs?.control == true && status == .online {
                    for reply in window.replies(to: records) { enqueue(reply) }
                }
                save(records)
                await update()
            case .gap(let count):
                finishCapture()
                save([
                    TraceRecord(
                        id: UUID(), time: .now, connection: active, kind: .omitted,
                        text: "Recorder backlog skipped \(count) callbacks")
                ])
            case .clear:
                do { try journal?.clearSent() } catch { storageIssue = error.localizedDescription }
                await update(force: true)
            case .foreground:
                if status == .waiting { connect() } else if status == .online { enqueue(.ping(1)) }
                await update(force: true)
            case .retry:
                disconnect()
                retryDelay = 1
                storageIssue = nil
                if prefs?.logs == true {
                    do { try openStore() } catch { storageIssue = error.localizedDescription }
                }
                connect()
                await update(force: true)
            }
        }
        disconnect()
        finishCapture()
        statsTask?.cancel()
    }

    private func openStore() throws {
        if journal == nil { journal = try TraceJournal(file: storeURL) }
    }

    private func save(_ records: [TraceRecord]) {
        guard prefs?.logs == true, !records.isEmpty else { return }
        do {
            try openStore()
            if lostRecords > 0 {
                let gap = TraceRecord(
                    id: UUID(), time: .now, connection: active, kind: .omitted,
                    text: "Storage error skipped \(lostRecords) records")
                try journal?.append([gap] + records)
                lostRecords = 0
                storageIssue = nil
            } else {
                try journal?.append(records)
            }
            pump()
        } catch {
            lostRecords += records.count
            storageIssue = "A segment couldn’t be recorded. " + error.localizedDescription
        }
    }

    private func finishCapture(link: Link? = nil) {
        window = ReplyWindow()
        for route in Array(captures.keys) where link == nil || route.link == link {
            if let tail = captures[route]?.finish() { save(tail) }
            captures.removeValue(forKey: route)
        }
    }

    private func update(force: Bool = false) async {
        if !force, let next = lastStats?.advanced(by: .seconds(1)), next > .now {
            if statsTask == nil {
                statsTask = Task { [weak self] in
                    do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
                    await self?.flushStats()
                }
            }
            return
        }
        statsTask?.cancel()
        statsTask = nil
        lastStats = .now
        var stats: LogStatistics?
        do { stats = try journal?.statistics() } catch { storageIssue = error.localizedDescription }
        await runtime?.updateMacStatus(status, stats: stats, issue: storageIssue, generation: generation)
    }

    private func flushStats() async {
        guard !Task.isCancelled else { return }
        statsTask = nil
        await update(force: true)
    }

    private func connect() {
        monitor?.cancel()
        guard let prefs, prefs.control || prefs.logs else {
            status = .off
            return
        }
        guard socket == nil else { return }
        let peer = makeSocket(prefs.config)
        socket = peer
        status = .connecting
        let (messages, writer) = AsyncStream<RelayMessage>.makeStream(bufferingPolicy: .bufferingOldest(256))
        output = writer
        Task { [weak self] in
            do {
                for await message in messages { try await peer.send(message) }
            } catch { await self?.failed(peer) }
        }
        Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let message = try await peer.receive()
                    guard let self else {
                        peer.cancel()
                        return
                    }
                    try await self.received(message, from: peer)
                }
            } catch { await self?.failed(peer) }
        }
        lastResponse = .now
        sendHello()
        monitor = Task { [weak self] in
            var tick: UInt64 = 1
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(12)) } catch { return }
                await self?.check(peer, tick: tick)
                tick &+= 1
            }
        }
    }

    private func check(_ peer: RelaySocket, tick: UInt64) async {
        guard peer === socket else { return }
        if status == .connecting || Date.now.timeIntervalSince(lastResponse) > 35
            || (receiptDeadline.map { $0 < .now } ?? false)
        {
            await failed(peer)
        } else {
            enqueue(.ping(tick))
            await update()
        }
    }

    private func disconnect() {
        monitor?.cancel()
        socket?.cancel()
        socket = nil
        output?.finish()
        output = nil
        awaiting.removeAll()
        receipts.removeAll()
        receiptDeadline = nil
        window = ReplyWindow()
        status = .off
    }

    private func failed(_ peer: RelaySocket) async {
        guard peer === socket else { return }
        disconnect()
        status = .waiting
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 60)
        monitor = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            await self?.retry()
        }
        await update(force: true)
    }

    private func retry() async {
        guard !Task.isCancelled, status == .waiting else { return }
        connect()
        await update(force: true)
    }

    private func enqueue(_ message: RelayMessage) {
        guard let output else { return }
        if case .dropped = output.yield(message) { socket?.cancel() }
    }

    private func sendHello() {
        enqueue(
            .hello(
                RelayStatus(
                    version: 1, connection: active, mfi: hasMFi, control: prefs?.control == true,
                    logs: prefs?.logs == true)))
    }

    private func pump() {
        guard status == .online, prefs?.logs == true, awaiting.isEmpty, let journal else { return }
        do {
            let records = try journal.pending(limit: 32)
            guard !records.isEmpty else { return }
            awaiting = Set(records.map(\.id))
            receiptDeadline = Date.now.addingTimeInterval(35)
            for item in records { enqueue(.record(item)) }
        } catch { storageIssue = error.localizedDescription }
    }

    private func received(_ message: RelayMessage, from peer: RelaySocket) async throws {
        guard peer === socket else { return }
        lastResponse = .now
        switch message {
        case .pong(0) where status == .connecting:
            status = .online
            retryDelay = 1
            sendHello()
            pump()
            await update(force: true)
        case .ping(let id): enqueue(.pong(id))
        case .pong: break
        case .write(let command) where status == .online:
            let result = await runtime?.performRemote(command, generation: generation) ?? .disabled
            if peer === socket { enqueue(.result(command.id, result)) }
        case .receipt(let id) where status == .online && prefs?.logs == true:
            guard awaiting.remove(id) != nil else { throw RelayError.invalidPacket }
            receipts.append(id)
            if awaiting.isEmpty {
                receiptDeadline = nil
                do { try journal?.acknowledge(receipts) } catch {
                    storageIssue = error.localizedDescription
                    throw error
                }
                receipts.removeAll(keepingCapacity: true)
                pump()
                await update()
            }
        default: throw RelayError.invalidPacket
        }
    }
}

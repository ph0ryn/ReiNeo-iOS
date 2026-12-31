import Foundation
import Network
import SQLite3
import Synchronization
import Testing

@testable import ReiNeoKit

struct RelayServerTests {
    let key = Data(0..<32)
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    var file: URL { root.appending(path: "mac-link-v2.sqlite") }

    private func waitForRelaying(_ runtime: GlassesRuntime) async throws -> UInt16 {
        for await state in await runtime.updates() {
            if state.mac.status == .relaying, state.mac.port != 0 {
                return state.mac.port
            }
        }
        throw RelayError.disconnected
    }

    private func clientSend(
        port: UInt16, key: Data, request: RelayRequest
    ) async throws -> RelayResponse {
        let nwPort = try #require(NWEndpoint.Port(rawValue: port))
        let socket = RelaySocket(
            NWConnection(host: .ipv4(.loopback), port: nwPort, using: RelaySocket.parameters(key: key)))
        return try await socket.sendAndReceive(request, timeout: .seconds(5))
    }

    private func withLogServer(
        flushInterval: Duration = .milliseconds(100),
        _ body: (GlassesRuntime, RelayService, UInt16) async throws -> Void
    ) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = GlassesRuntime()
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        await runtime.captureRelayInputs(writer)
        let service = RelayService(
            runtime: runtime, file: file, environment: .loopback(), flushInterval: flushInterval)
        async let run: Void = service.process(stream)
        defer { writer.finish() }
        await runtime.applyMac(try RelaySettings(key: key, control: true, logs: true))
        try await body(runtime, service, waitForRelaying(runtime))
        writer.finish()
        await run
    }

    private func waitForReaders(_ count: Int, on service: RelayService) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while await service.waitingLogReaders != count {
            guard .now < deadline else { throw RelayError.timeout }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func tail(port: UInt16) async throws -> LogCursor {
        let response = try await clientSend(
            port: port, key: key, request: RelayRequest(op: .logs(after: .now, limit: nil)))
        guard case .logs(let page) = response.result else { throw RelayError.invalidPacket }
        return page.next
    }

    @Test(.timeLimit(.minutes(1)))
    func longPollWaitsAtTailAndRejectsUnboundedWaits() async throws {
        try await withLogServer { _, service, port in
            let cursor = try await tail(port: port)
            for duration in [-1, RelayProtocol.maxLogWaitMs + 1] {
                let invalid = RelayRequest(op: .logs(after: .cursor(cursor), limit: nil, waitMs: duration))
                let rejected = try await clientSend(port: port, key: key, request: invalid)
                guard case .error(.invalid, _, nil) = rejected.result else {
                    Issue.record("Expected invalid duration")
                    return
                }
            }
            let request = RelayRequest(op: .logs(after: .cursor(cursor), limit: nil, waitMs: 150))
            let start = ContinuousClock.now
            let response = try await clientSend(port: port, key: key, request: request)
            #expect(start.duration(to: .now) >= .milliseconds(150))
            #expect(await service.waitingLogReaders == 0)
            guard case .logs(let page) = response.result else {
                Issue.record("Expected timeout page")
                return
            }
            #expect(page.records.isEmpty)
            #expect(page.next == cursor)
        }
    }

    enum Wake: CaseIterable { case newLog, clear, reset, revoke, replaceKey, close }

    @Test(.timeLimit(.minutes(1)), arguments: Wake.allCases)
    func longPollWakesOnJournalAndPermissionChanges(_ event: Wake) async throws {
        try await withLogServer { runtime, service, port in
            let cursor = try await tail(port: port)
            let request = RelayRequest(op: .logs(after: .cursor(cursor), limit: 1, waitMs: RelayProtocol.maxLogWaitMs))
            async let reply = clientSend(port: port, key: key, request: request)
            try await waitForReaders(1, on: service)
            switch event {
            case .newLog:
                await runtime.recordDiagnostic("incoming")
                guard case .logs(let page) = try await reply.result else {
                    Issue.record("Expected new log")
                    return
                }
                #expect(page.records.compactMap(\.record.text) == ["incoming"])
                #expect(page.next.sequence > cursor.sequence)
            case .clear, .reset:
                if event == .clear {
                    await runtime.clearAllLogs()
                } else {
                    try await withCheckedThrowingContinuation { reply in
                        Task { await runtime.record(.resetLogs(reply)) }
                    }
                }
                guard case .error(.cursorReset, _, let resume) = try await reply.result else {
                    Issue.record("Expected reset cursor")
                    return
                }
                #expect(resume?.sequence == 0)
                #expect(resume?.generation != cursor.generation)
            case .revoke:
                await runtime.applyMac(try RelaySettings(key: key, control: true))
                guard case .error(.stale, _, nil) = try await reply.result else {
                    Issue.record("Expected revoked reader")
                    return
                }
            case .replaceKey, .close:
                await runtime.applyMac(event == .close ? nil : try RelaySettings(key: Data(1...32), logs: true))
                do {
                    _ = try await reply
                    Issue.record("Expected the listener to close the connection")
                } catch RelayError.timeout {
                    Issue.record("Listener left the connection open")
                } catch {
                    #expect(await service.waitingLogReaders == 0)
                }
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func disconnectedReadersReleaseConnectionSlots() async throws {
        try await withLogServer { _, service, port in
            let cursor = try await tail(port: port)
            let nwPort = try #require(NWEndpoint.Port(rawValue: port))
            var readers: [RelaySocket] = []
            defer { for reader in readers { reader.cancel() } }
            for index in 1...8 {
                let reader = RelaySocket(
                    NWConnection(host: .ipv4(.loopback), port: nwPort, using: RelaySocket.parameters(key: key)))
                readers.append(reader)
                try await reader.send(RelayRequest(op: .logs(after: .cursor(cursor), limit: nil, waitMs: 20_000)))
                try await waitForReaders(index, on: service)
            }
            await #expect(throws: (any Error).self) { try await tail(port: port) }
            readers.removeLast().cancel()
            try await waitForReaders(7, on: service)
            #expect(try await tail(port: port) == cursor)
            for reader in readers { reader.cancel() }
            try await waitForReaders(0, on: service)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func statisticsCoalesceAcrossWritesAndClearImmediately() async throws {
        try await withLogServer(flushInterval: .seconds(30)) { runtime, service, port in
            let cursor = try await tail(port: port)
            let request = RelayRequest(op: .logs(after: .cursor(cursor), limit: nil, waitMs: 20_000))
            async let reply = clientSend(port: port, key: key, request: request)
            try await waitForReaders(1, on: service)
            for index in 0..<64 { await runtime.recordDiagnostic(String(index)) }
            guard case .logs(let page) = try await reply.result else {
                Issue.record("Expected log batch")
                return
            }
            #expect(page.records.compactMap(\.record.text) == (0..<64).map(String.init))
            #expect(await runtime.state.mac.stats.count == 0)
            await runtime.recordDiagnostic("read boundary")
            let next = try await tail(port: port)
            #expect(next.sequence == 65)
            #expect(await runtime.state.mac.stats.count == 0)
            for await state in await runtime.updates() where state.mac.stats.count > 0 {
                #expect(state.mac.stats.count == 65)
                break
            }
            await runtime.recordDiagnostic("before clear")
            await runtime.clearAllLogs()
            for await state in await runtime.updates() where state.mac.stats.count == 0 { break }
            #expect(try TraceJournal(file: file).statistics().count == 0)
        }
    }

    @Test func burstIsBufferedUntilDisconnectAndShutdownFlushesTheTail() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = GlassesRuntime()
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        await runtime.captureRelayInputs(writer)
        await runtime.applyMac(try RelaySettings(key: key, logs: true))
        for index in 0..<10 {
            writer.yield(.diagnostic(Diagnostic(id: UUID(), date: .now, connection: nil, message: String(index))))
        }
        writer.yield(.refresh)
        writer.yield(.glasses(nil, false))
        writer.yield(.refresh)
        writer.yield(.diagnostic(Diagnostic(id: UUID(), date: .now, connection: nil, message: "tail")))
        writer.finish()

        let existence = Mutex<[Bool]>([])
        let environment = RelayNetworkEnvironment.loopback(onResolve: {
            existence.withLock { $0.append(FileManager.default.fileExists(atPath: file.path)) }
        })
        await RelayService(runtime: runtime, file: file, environment: environment, flushInterval: .seconds(30))
            .process(stream)
        #expect(existence.withLock { $0 } == [false, false, true])
        guard case .page(let page) = try TraceJournal(file: file).read(after: .oldest) else {
            Issue.record("Missing journal page")
            return
        }
        #expect(page.records.compactMap(\.record.text) == (0..<10).map(String.init) + ["tail"])
    }

    @Test(.timeLimit(.minutes(1)))
    func pathMonitoringRestartsWithThePairedView() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = GlassesRuntime()
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        await runtime.captureRelayInputs(writer)
        let service = RelayService(runtime: runtime, file: file, environment: .loopback(usePathMonitor: true))
        async let run: Void = service.process(stream)
        await runtime.applyMac(try RelaySettings(key: key))
        for visible in [true, false, true, false] {
            await runtime.showMacLink(visible)
            for await state in await runtime.updates() where (state.mac.address != nil) == visible {
                #expect(state.mac.status == .off)
                break
            }
        }
        writer.finish()
        await run
    }

    @Test(.timeLimit(.minutes(1)))
    func clearingDuringAuthorizationCannotReturnDeletedRecords() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try TraceJournal(file: file).append([TraceRecord(id: UUID(), time: .now, connection: nil, kind: .diagnostic)])
        let runtime = GlassesRuntime()
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        await runtime.captureRelayInputs(writer)
        let service = RelayService(runtime: runtime, file: file, environment: .loopback()) { generation in
            await runtime.clearAllLogs()
            for await state in await runtime.updates() where state.mac.stats.count == 0 { break }
            return await runtime.canShareLogs(generation: generation)
        }
        async let run: Void = service.process(stream)
        defer { writer.finish() }
        await runtime.applyMac(try RelaySettings(key: key, logs: true))
        let port = try await waitForRelaying(runtime)
        let response = try await clientSend(
            port: port, key: key, request: RelayRequest(op: .logs(after: .oldest, limit: nil)))
        guard case .error(.cursorReset, _, _) = response.result else {
            Issue.record("Returned a stale log page")
            return
        }
        writer.finish()
        await run
    }

    @Test func networkDemandTracksPairingVisibilityAndEitherPermission() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = GlassesRuntime()
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        await runtime.captureRelayInputs(writer)
        await runtime.applyMac(nil)
        await runtime.showMacLink(true)
        await runtime.refreshMacLink()
        await runtime.applyMac(try RelaySettings(key: key))
        await runtime.refreshMacLink()
        await runtime.showMacLink(false)
        await runtime.refreshMacLink()
        await runtime.applyMac(try RelaySettings(key: key, control: true))
        await runtime.refreshMacLink()
        await runtime.applyMac(try RelaySettings(key: key, logs: true))
        await runtime.refreshMacLink()
        await runtime.applyMac(try RelaySettings(key: key))
        await runtime.showMacLink(true)
        writer.finish()
        let resolutions = Mutex(0)
        let environment = RelayNetworkEnvironment.loopback(onResolve: { resolutions.withLock { $0 += 1 } })
        await RelayService(runtime: runtime, file: file, environment: environment).process(stream)
        #expect(resolutions.withLock { $0 } == 7)
        #expect(await runtime.state.mac.address == "127.0.0.1")
        #expect(await runtime.state.mac.status == .off)
    }

    @Test func inactiveRelaySkipsNetworkResolutionButLoadsSavedStatistics() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try TraceJournal(file: file).append([
            TraceRecord(id: UUID(), time: .now, connection: nil, kind: .diagnostic)
        ])
        let runtime = GlassesRuntime()
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        await runtime.captureRelayInputs(writer)
        await runtime.applyMac(nil)
        await runtime.refreshMacLink()
        await runtime.applyMac(try RelaySettings(key: key))
        await runtime.refreshMacLink()
        writer.finish()
        let resolutions = Mutex(0)
        let environment = RelayNetworkEnvironment.loopback(onResolve: { resolutions.withLock { $0 += 1 } })
        await RelayService(runtime: runtime, file: file, environment: environment).process(stream)
        #expect(resolutions.withLock { $0 } == 0)
        #expect(await runtime.state.mac.address == nil)
        #expect(await runtime.state.mac.stats.count == 1)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func liveAuthorizationRejectsLogsBeforeConfigureIsConsumed(revoke: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = GlassesRuntime()
        let settings = try RelaySettings(key: key, logs: true)
        await runtime.applyMac(settings)
        let generation = await runtime.macGeneration
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        let service = RelayService(runtime: runtime, file: file, environment: .loopback())
        let task = Task { await service.process(stream) }
        defer {
            writer.finish()
            task.cancel()
        }
        writer.yield(.configure(generation, settings))
        let port = try await waitForRelaying(runtime)
        let request = RelayRequest(op: .logs(after: .now, limit: nil))
        let first = try await clientSend(port: port, key: key, request: request)
        guard case .logs = first.result else {
            Issue.record("Expected authorized logs")
            return
        }

        // Keep the new configuration out of the service stream to simulate a recorder backlog.
        await runtime.applyMac(try RelaySettings(key: key, control: true, logs: !revoke))
        let reply = try await clientSend(port: port, key: key, request: request)
        guard case .error(.stale, _, nil) = reply.result else {
            Issue.record("Expected stale authorization, got \(reply)")
            return
        }
    }

    @Test func revocationFlushesQueuedLogsAndRejectsSubsequentRecords() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = GlassesRuntime()
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        await runtime.captureRelayInputs(writer)
        await runtime.applyMac(try RelaySettings(key: key, logs: true))
        await runtime.recordDiagnostic("allowed")
        await runtime.applyMac(try RelaySettings(key: key))
        writer.yield(.diagnostic(Diagnostic(id: UUID(), date: .now, connection: nil, message: "denied")))
        writer.finish()
        await RelayService(runtime: runtime, file: file, environment: .loopback()).process(stream)
        #expect(await runtime.state.mac.stats.count == 1)
        guard case .page(let page) = try TraceJournal(file: file).read(after: .oldest) else {
            Issue.record("Missing journal page")
            return
        }
        #expect(page.records.compactMap(\.record.text) == ["allowed"])
    }

    @Test func unavailableConfigurationPreservesLogsAndCursor() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let before: JournalRead
        do {
            let journal = try TraceJournal(file: file)
            try journal.append([TraceRecord(id: UUID(), time: .now, connection: nil, kind: .diagnostic)])
            before = try journal.read(after: .oldest)
        }
        let runtime = GlassesRuntime()
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        writer.yield(.configure(UUID(), nil))
        writer.yield(.configure(UUID(), try RelaySettings(key: key, logs: true)))
        writer.yield(.configure(UUID(), nil))
        writer.finish()
        await RelayService(runtime: runtime, file: file, environment: .loopback()).process(stream)
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(try TraceJournal(file: file).read(after: .oldest) == before)
    }

    @Test func failedWriteIsReportedAlongsideStoredStatistics() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = GlassesRuntime()
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        await runtime.captureRelayInputs(writer)
        await runtime.applyMac(try RelaySettings(key: key, logs: true))
        let record = TraceRecord(id: UUID(), time: .now, connection: nil, kind: .deviceLog)
        writer.yield(.deviceLogs([record]))
        writer.yield(.deviceLogs([record]))
        writer.yield(.refresh)
        writer.finish()
        await RelayService(runtime: runtime, file: file, environment: .loopback()).process(stream)
        let mac = await runtime.state.mac
        #expect(mac.logError != nil)
        #expect(mac.stats.count == 1)
    }

    @Test(arguments: [true, false])
    func failedDeletePreservesStoredRowsAndReportsTheFailure(pending: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let record = TraceRecord(id: UUID(), time: .now, connection: nil, kind: .deviceLog)
        try TraceJournal(file: file).append([record])
        var db: OpaquePointer?
        try #require(sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let trigger = "CREATE TRIGGER reject_delete BEFORE DELETE ON trace BEGIN SELECT RAISE(ABORT, 'blocked'); END"
        try #require(sqlite3_exec(db, trigger, nil, nil, nil) == SQLITE_OK)

        let runtime = GlassesRuntime()
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        await runtime.captureRelayInputs(writer)
        await runtime.applyMac(pending ? try RelaySettings(key: key, logs: true) : nil)
        if pending { await runtime.recordDiagnostic("before delete") }
        writer.yield(.clearLogs)
        writer.yield(.refresh)
        writer.finish()
        await RelayService(runtime: runtime, file: file, environment: .loopback()).process(stream)
        let mac = await runtime.state.mac
        #expect(mac.logError != nil)
        let expectedCount = pending ? 2 : 1
        #expect(mac.stats.count == expectedCount)
        #expect(try TraceJournal(file: file).statistics().count == expectedCount)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func resetWipesLogsBeforeDeletingTheKeyAndAllowsRetry(blockDelete: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = try RelaySettings(key: key, control: true, logs: true)
        let saved = Mutex<RelaySettings?>(settings)
        let store = MacStore(read: { saved.withLock { $0 } },
            save: { next in saved.withLock { $0 = next } },
            delete: {
                let count = try TraceJournal(file: file).statistics().count
                #expect(count == 0)
                saved.withLock { $0 = nil }
            })
        let runtime = GlassesRuntime(voice: SpeechService().client, macStore: store)
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        await runtime.captureRelayInputs(writer)
        let service = RelayService(runtime: runtime, file: file, environment: .loopback())
        let task = Task { await service.process(stream) }
        defer { writer.finish() }
        await runtime.loadMac()
        _ = try await waitForRelaying(runtime)
        await runtime.recordDiagnostic("Private log")
        for await state in await runtime.updates() where state.mac.stats.count == 1 { break }
        guard case .page(let before) = try TraceJournal(file: file).read(after: .oldest) else {
            Issue.record("Expected saved logs")
            return
        }
        if blockDelete {
            var db: OpaquePointer?
            try #require(sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
            defer { sqlite3_close(db) }
            let trigger = "CREATE TRIGGER reject_delete BEFORE DELETE ON trace BEGIN SELECT RAISE(ABORT, 'blocked'); END"
            try #require(sqlite3_exec(db, trigger, nil, nil, nil) == SQLITE_OK)
            await #expect(throws: TraceJournal.Failure.self) { try await runtime.resetMacLink() }
            #expect(saved.withLock { $0 } == settings)
            #expect(await !runtime.state.mac.enabled)
            #expect(await runtime.state.mac.logError != nil)
            await #expect(throws: (any Error).self) { try await runtime.createMacPairing() }
            #expect(try TraceJournal(file: file).read(after: .oldest) == .page(before))
            try #require(sqlite3_exec(db, "DROP TRIGGER reject_delete", nil, nil, nil) == SQLITE_OK)
        }
        try await runtime.resetMacLink()
        #expect(saved.withLock { $0 } == nil)
        #expect(try TraceJournal(file: file).statistics().count == 0)
        try await runtime.createMacPairing()
        try await runtime.allowMac(.logs, true)
        let newKey = try #require(saved.withLock { $0?.key })
        #expect(newKey != key)
        let port = try await waitForRelaying(runtime)
        let reply = try await clientSend(port: port, key: newKey,
            request: RelayRequest(op: .logs(after: .oldest, limit: nil)))
        guard case .logs(let page) = reply.result else {
            Issue.record("Expected a fresh log page")
            return
        }
        #expect(page.records.isEmpty)
        #expect(page.generation != before.generation)
        writer.finish()
        await task.value
    }

    @Test func gapBreaksPartialFramesAndPreservesSubsequentFrames() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = GlassesRuntime()
        let id = UUID()
        let frame = try Frame(number: 4, bus: 15, payload: GlassesSettingsTests().status.encoded).encode()
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        writer.yield(.configure(UUID(), try RelaySettings(key: key, logs: true)))
        writer.yield(.bytes(id, .ble, .received, frame.prefix(4), .now))
        writer.yield(.gap(2))
        writer.yield(.bytes(id, .ble, .received, Data(frame.dropFirst(4)), .now))
        writer.yield(.bytes(id, .ble, .received, frame, .now))
        writer.finish()
        await RelayService(runtime: runtime, file: file, environment: .loopback()).process(stream)
        guard case .page(let page) = try TraceJournal(file: file).read(after: .oldest) else {
            Issue.record("Expected a page after the gap")
            return
        }
        #expect(page.dropped == 2)
        #expect(page.records.compactMap(\.record.bytes) == [frame])
    }

    @Test(.timeLimit(.minutes(1)))
    func serverServesLogsAndSendOverTLSPSKAndRejectsWrongKey() async throws {
        defer { try? FileManager.default.removeItem(at: root) }

        let glasses = ConnectedGlasses()
        try await glasses.connect()
        let runtime = glasses.runtime

        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        await runtime.captureRelayInputs(writer)
        let service = RelayService(runtime: runtime, file: file, environment: .loopback())
        let serviceTask = Task { await service.process(stream) }
        defer {
            writer.finish()
            serviceTask.cancel()
        }

        let settings = try RelaySettings(key: key, control: true, logs: true)
        await runtime.applyMac(settings)
        let port = try await waitForRelaying(runtime)

        // Wrong PSK must fail TLS handshake
        await #expect(throws: (any Error).self) {
            _ = try await clientSend(
                port: port, key: Data(repeating: 0xff, count: 32),
                request: RelayRequest(op: .logs(after: .now, limit: nil)))
        }

        // Get initial cursor via `now`
        let nowReply = try await clientSend(
            port: port, key: key, request: RelayRequest(op: .logs(after: .now, limit: nil)))
        guard case .logs(let initialPage) = nowReply.result else {
            Issue.record("Expected logs page, got \(nowReply)")
            return
        }
        #expect(initialPage.records.isEmpty)

        // Record a diagnostic & a valid frame
        await runtime.recordDiagnostic("Authorization: Bearer test")
        let frame = try Frame(number: 4, bus: 15, payload: GlassesSettingsTests().status.encoded).encode()
        await glasses.input(.bytes(.ble, frame))

        // Poll until the 2 records are persisted and fetchable via `logs`
        var fetched: LogsPage?
        for _ in 0..<40 {
            let reply = try await clientSend(
                port: port, key: key,
                request: RelayRequest(op: .logs(after: .cursor(initialPage.next), limit: 10)))
            if case .logs(let page) = reply.result, page.records.count >= 2 {
                fetched = page
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let page = try #require(fetched)
        #expect(page.records.contains { $0.record.kind == .diagnostic && $0.record.text == "Authorization: Bearer test" })
        #expect(page.records.contains { $0.record.kind == .received && $0.record.bytes == frame })

        // Execute a low-level send and confirm real queue acknowledgement
        let sendReq = RelayRequest(op: .send(link: .ble, bytes: Data([0x01, 0x02, 0x03])))
        let responder = Task {
            for await command in runtime.output {
                if case .remoteWrite(let pending, _, _) = command {
                    pending.enqueue { .queued }
                    break
                }
            }
        }
        let sendReply = try await clientSend(port: port, key: key, request: sendReq)
        await responder.value
        #expect(sendReply.result == .queued(connection: glasses.id, link: .ble, bytes: 3))

        // Clearing logs rotates generation and causes cursor_reset for old cursor
        await runtime.clearAllLogs()
        var sawReset = false
        for _ in 0..<40 {
            let reply = try await clientSend(
                port: port, key: key,
                request: RelayRequest(op: .logs(after: .cursor(page.next), limit: 10)))
            if case .error(.cursorReset, _, let resume) = reply.result {
                #expect(resume?.sequence == 0)
                #expect(resume?.generation != page.generation)
                sawReset = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(sawReset)
    }

    @Test(.timeLimit(.minutes(1)))
    func disablingLogsRejectsLogsRequestWhileControlRemainsAvailable() async throws {
        defer { try? FileManager.default.removeItem(at: root) }

        let runtime = GlassesRuntime()
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        await runtime.captureRelayInputs(writer)
        let service = RelayService(runtime: runtime, file: file, environment: .loopback())
        let serviceTask = Task { await service.process(stream) }
        defer {
            writer.finish()
            serviceTask.cancel()
        }

        await runtime.applyMac(try RelaySettings(key: key, control: true, logs: false))
        let port = try await waitForRelaying(runtime)

        let reply = try await clientSend(
            port: port, key: key, request: RelayRequest(op: .logs(after: .oldest, limit: 10)))
        guard case .error(.disabled, _, _) = reply.result else {
            Issue.record("Expected disabled, got \(reply)")
            return
        }

        // Send without connected glasses returns no_glasses (not disabled)
        let sendReply = try await clientSend(
            port: port, key: key, request: RelayRequest(op: .send(link: .ble, bytes: Data([1]))))
        guard case .error(.noGlasses, _, _) = sendReply.result else {
            Issue.record("Expected no_glasses, got \(sendReply)")
            return
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func remoteEndpointFilterBlocksDisallowedPeers() async throws {
        defer { try? FileManager.default.removeItem(at: root) }

        let runtime = GlassesRuntime()
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        await runtime.captureRelayInputs(writer)
        let service = RelayService(
            runtime: runtime, file: file,
            environment: .loopback(allowRemote: { _ in false }))
        let serviceTask = Task { await service.process(stream) }
        defer {
            writer.finish()
            serviceTask.cancel()
        }

        await runtime.applyMac(try RelaySettings(key: key, control: false, logs: true))
        let port = try await waitForRelaying(runtime)

        await #expect(throws: (any Error).self) {
            _ = try await clientSend(
                port: port, key: key, request: RelayRequest(op: .logs(after: .now, limit: nil)))
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func splitFramesSurviveControlChangesOnlyWhileLogsStayOn(continuous: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }

        let runtime = GlassesRuntime()
        let id = UUID()
        let frame = try Frame(number: 4, bus: 15, payload: GlassesSettingsTests().status.encoded).encode()
        let (inputs, writer) = AsyncStream<RelayInput>.makeStream()
        writer.yield(.configure(UUID(), try RelaySettings(key: key, control: false, logs: true)))
        writer.yield(.glasses(id, false))
        writer.yield(.bytes(id, .ble, .received, frame.prefix(4), .now))
        if !continuous {
            writer.yield(.configure(UUID(), try RelaySettings(key: key, control: false, logs: false)))
        }
        writer.yield(.configure(UUID(), try RelaySettings(key: key, control: true, logs: true)))
        writer.yield(.bytes(id, .ble, .received, Data(frame.dropFirst(4)), .now))
        writer.finish()

        let service = RelayService(runtime: runtime, file: file, environment: .loopback())
        await service.process(inputs)

        let journal = try TraceJournal(file: file)
        guard case .page(let page) = try journal.read(after: .oldest, limit: 20) else {
            Issue.record("Expected journal page")
            return
        }
        #expect(!page.records.isEmpty)
        if continuous {
            #expect(page.records.compactMap(\.record.bytes).reduce(Data(), +) == frame)
            #expect(page.records.map(\.record.kind) == [.received, .received])
        } else {
            #expect(page.records.allSatisfy { $0.record.kind == .omitted && $0.record.bytes == nil })
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func restartingServiceWithSameKeyPreservesExistingLogsAndGeneration() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = try RelaySettings(key: key, control: false, logs: true)

        let firstGeneration: UUID
        do {
            let runtime = GlassesRuntime()
            let (stream, writer) = AsyncStream<RelayInput>.makeStream()
            await runtime.captureRelayInputs(writer)
            let service = RelayService(runtime: runtime, file: file, environment: .loopback())
            let task = Task { await service.process(stream) }
            await runtime.applyMac(settings)
            let port = try await waitForRelaying(runtime)
            await runtime.recordDiagnostic("Persisted across restart")
            var observed: LogsPage?
            for _ in 0..<40 {
                let reply = try await clientSend(
                    port: port, key: key, request: RelayRequest(op: .logs(after: .oldest, limit: 10)))
                if case .logs(let page) = reply.result, !page.records.isEmpty {
                    observed = page
                    break
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            firstGeneration = try #require(observed).generation
            writer.finish()
            await task.value
        }

        // Simulate app restart loading the same key from Keychain
        let restarted = GlassesRuntime()
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        await restarted.captureRelayInputs(writer)
        let service = RelayService(runtime: restarted, file: file, environment: .loopback())
        let task = Task { await service.process(stream) }
        defer {
            writer.finish()
            task.cancel()
        }
        await restarted.applyMac(settings)
        let port = try await waitForRelaying(restarted)
        let reply = try await clientSend(
            port: port, key: key, request: RelayRequest(op: .logs(after: .oldest, limit: 10)))
        guard case .logs(let page) = reply.result else {
            Issue.record("Expected logs after restart, got \(reply)")
            return
        }
        #expect(page.generation == firstGeneration)
        #expect(page.records.contains { $0.record.text == "Persisted across restart" })
    }

    @Test(.timeLimit(.minutes(1)))
    func longPollWaitsForScheduledBatchFlushInsteadOfSplittingPendingWrites() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = GlassesRuntime()
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        await runtime.captureRelayInputs(writer)
        let service = RelayService(
            runtime: runtime, file: file, environment: .loopback(), flushInterval: .milliseconds(250))
        let task = Task { await service.process(stream) }
        defer {
            writer.finish()
            task.cancel()
        }
        await runtime.applyMac(try RelaySettings(key: key, logs: true))
        let port = try await waitForRelaying(runtime)

        let initialReply = try await clientSend(
            port: port, key: key, request: RelayRequest(op: .logs(after: .now, limit: 10)))
        guard case .logs(let initial) = initialReply.result else {
            Issue.record("Expected initial cursor")
            return
        }

        await runtime.recordDiagnostic("first")
        let follow = Task {
            try await clientSend(
                port: port, key: key,
                request: RelayRequest(op: .logs(after: .cursor(initial.next), limit: 10, waitMs: 2_000)))
        }
        for _ in 0..<50 where await service.waitingLogReaders == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await service.waitingLogReaders == 1)
        await runtime.recordDiagnostic("second")

        let reply = try await follow.value
        guard case .logs(let page) = reply.result else {
            Issue.record("Expected batched log page, got \(reply)")
            return
        }
        #expect(page.records.compactMap(\.record.text) == ["first", "second"])
    }
}

private extension RelayNetworkEnvironment {
    static func loopback(
        allowRemote: @escaping @Sendable (NWEndpoint) -> Bool = { _ in true },
        usePathMonitor: Bool = false,
        onResolve: @escaping @Sendable () -> Void = {}
    ) -> Self {
        Self(
            resolve: {
                onResolve()
                return TailscaleInterface(name: "lo0", index: 1, address: "127.0.0.1")
            },
            bind: { key, _, _, _ in
                let params = RelaySocket.parameters(
                    key: key, localEndpoint: .hostPort(host: .ipv4(.loopback), port: .any))
                return try NWListener(using: params)
            },
            allowRemote: allowRemote,
            usePathMonitor: usePathMonitor)
    }
}

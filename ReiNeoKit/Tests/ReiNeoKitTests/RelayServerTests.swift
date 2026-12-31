import Foundation
import Network
import Testing

@testable import ReiNeoKit

struct RelayServerTests {
    let key = Data(0..<32)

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

    @Test(.timeLimit(.minutes(1)))
    func serverServesLogsAndSendOverTLSPSKAndRejectsWrongKey() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "mac-link-v2.sqlite")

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
                if case .remoteWrite(let id, _, _, _) = command, id == sendReq.id {
                    await runtime.handle(.remoteWrite(id, .queued))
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
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "mac-link-v2.sqlite")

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
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "mac-link-v2.sqlite")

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
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "mac-link-v2.sqlite")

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
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "mac-link-v2.sqlite")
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
}

import Foundation
import Synchronization
import Testing

@testable import ReiNeoKit

extension GlassesRuntime {
    func captureRelayInputs(_ writer: AsyncStream<RelayInput>.Continuation) {
        macRelay.attach(writer)
    }

    fileprivate func saturateRelay(_ id: UUID) {
        let input = RelayInput.bytes(id, .ble, .received, Data([1]), .now)
        for _ in 0..<4098 { record(input) }
        record(.glasses(nil, false))
        consumedRecords(32)
        record(input)
    }
}

struct MacRuntimeTests {
    @Test func droppingTheRuntimeFinishesItsRecorderAfterAllQueuedEvents() async {
        final class Termination: Sendable { let observed = Mutex(false) }
        let termination = Termination()
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        writer.onTermination = { _ in termination.observed.withLock { $0 = true } }
        var runtime: GlassesRuntime? = GlassesRuntime()
        await runtime?.captureRelayInputs(writer)
        await runtime?.saturateRelay(UUID())
        #expect(await runtime?.state.mac.missed == 2)
        runtime = nil
        #expect(termination.observed.withLock { $0 })
        writer.finish()
        var events: [String] = []
        for await input in stream {
            switch input {
            case .bytes: events.append("data")
            case .gap(let count): events.append("gap \(count)")
            case .glasses(nil, false): events.append("disconnected")
            default: Issue.record("Unexpected recorder input")
            }
        }
        #expect(events.count == 4099)
        #expect(events.suffix(3) == ["gap 2", "disconnected", "data"])
    }

    @Test func aSplitReplyDoesNotIncludeAnAdjacentPushFromTheSameBus() throws {
        let id = UUID()
        var window = ReplyWindow()
        let request = RelayCommand(connection: id, link: .ble, bytes: try RelayCommand.status())
        window.open(request)
        var stream = TraceCapture(connection: id, link: .ble, direction: .received)
        let reply = try Frame(number: 4, bus: 15, payload: GlassesSettingsTests().status.encoded).encode()
        let push = try Frame(number: 5, bus: 15, payload: Message(type: 9, text: "{}").encoded).encode()
        #expect(window.replies(to: stream.append(reply.prefix(4))).isEmpty)
        let batch = window.replies(to: stream.append(Data(reply.dropFirst(4)) + push))
        let bytes = batch.compactMap { message -> Data? in
            if case .reply(request.id, let record) = message { return record.bytes }
            return nil
        }
        #expect(bytes.count == 2)
        #expect(bytes.reduce(Data(), +) == reply)
    }

    @Test func remoteControlAndLoggingRequireIndependentPermission() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        let config = try RelayConfig(address: "100.82.7.8", port: 34938, key: Data(0..<32))
        let command = RelayCommand(connection: glasses.id, link: .ble, bytes: try RelayCommand.status())
        let runtime = glasses.runtime
        let logOnly = await runtime.applyMac(.init(config: config, control: false, logs: true))
        #expect(await runtime.performRemote(command, generation: logOnly) == .disabled)
        let interactive = await runtime.applyMac(.init(config: config, control: true, logs: false))
        let state = await runtime.state.mac
        #expect(state.control && !state.logs)
        #expect(await runtime.performRemote(command, generation: logOnly) == .stale)
        #expect(await runtime.performRemote(command, generation: interactive) == .accepted)
        #expect(await runtime.performRemote(command, generation: interactive) == .duplicate)
        await runtime.handle(.closed(glasses.id, "test"))
        #expect(await runtime.performRemote(command, generation: interactive) == .stale)
    }

    @Test func aLiveReplyIsLimitedToTheRequestedBusAndDoesNotExposeVoice() throws {
        let id = UUID()
        let request = RelayCommand(connection: id, link: .ble, bytes: try RelayCommand.status())
        var window = ReplyWindow()
        window.open(request)
        var stream = TraceCapture(connection: id, link: .ble, direction: .received)
        let other = try Frame(number: 3, bus: 19, payload: Message(type: 14, data: Data([1])).encoded).encode()
        #expect(window.replies(to: stream.append(other)).isEmpty)
        let response = try Frame(number: 7, bus: 15, payload: GlassesSettingsTests().status.encoded).encode()
        let a = window.replies(to: stream.append(response))
        #expect(a.count == 1)
        #expect(window.replies(to: stream.append(response)).isEmpty)
        let voice = RelayCommand(
            connection: id, link: .ble,
            bytes: try RelayCommand.packet(bus: 19, payload: Message(type: 1).encoded, number: 2))
        window.open(voice)
        #expect(window.replies(to: stream.append(other)).isEmpty)
    }
}

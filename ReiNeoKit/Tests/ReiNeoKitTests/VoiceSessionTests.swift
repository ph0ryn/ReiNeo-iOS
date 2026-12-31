import Foundation
import Synchronization
import Testing

@testable import ReiNeoKit

private actor VoiceInbox {
    let frames = AsyncStream<Data>.makeStream()
    var sent: [Data] = []
    var events: [VoiceEvent] = []
    private var pings = 0

    func ping() throws {
        pings += 1
        if pings > 1 { throw VoiceFailure.disconnected }
    }

    func record(_ event: VoiceEvent) { events.append(event) }
    func write(_ bytes: Data) {
        sent.append(bytes)
        frames.continuation.yield(bytes)
    }
}

struct VoiceSessionTests {
    @Test func modeSpecificCatalogCanReturnANameOrAnExplicitModeMapping() throws {
        let route = Data(
            #"{"code":0,"data":{"accessMode":"DIRECT","translationEndpoint":["https://xr-api-eu-p.rayneo.com"]}}"#
                .utf8)
        func choose(_ options: String) throws -> String {
            let catalog = Data(#"{"code":0,"data":\#(options)}"#.utf8)
            let options = try CloudAccount.response(catalog, business: true, failure: .invalidResponse)
            let vendor = try TranslationRoute.vendor(options, mode: "TRANSCRIPTION")
            let resolved = try CloudAccount.response(route, business: true, failure: .invalidResponse)
            return try TranslationRoute(vendor: vendor, resolved: resolved).engine.vendor
        }
        #expect(try choose(#"{"default":"SONIOX_ASR","engines":["SONIOX_ASR","AZURE"]}"#) == "SONIOX_ASR")
        #expect(try choose(#"{"default":{"TRANSCRIPTION":"AZURE"}}"#) == "AZURE")
        for broken in [
            #"{"default":{"TRANSLATION":"SONIOX"}}"#,
            #"{"default":"SONIOX_ASR","engines":["AZURE"]}"#,
            #"{"default":"  "}"#, #"{"default":23}"#,
        ] {
            #expect(throws: CloudError.invalidResponse) { try choose(broken) }
        }
    }

    let settings = CaptionSettings()
    let engine = TranslationEngine(vendor: "SONIOX", access: .direct, token: "route")

    @Test func translationUsesAccountRegionAndValidatedRouteAndSelectedEngine() async throws {
        let client = CloudTests().credentials
        let cloud = RayNeoCloud(client: client) { request in
            let url = try #require(request.url)
            switch url.path {
            case "/route/account": return Data(#"{"data":{"domain":"https://xr-api-eu-p.rayneo.com"}}"#.utf8)
            case "/identify/login":
                #expect(request.value(forHTTPHeaderField: "region") == "eu")
                return Data(
                    #"{"data":{"accountId":"abc","token":"access","refreshToken":"refresh","expiresIn":900,"rtExpiresIn":3600}}"#
                        .utf8)
            case "/translation/config/engine-capabilities":
                #expect(url.query == "modeType=TRANSLATION")
                #expect(request.value(forHTTPHeaderField: "xtcl-access-token") == "access")
                return Data(
                    #"{"code":0,"data":{"default":{"TRANSLATION":"SONIOX"},"engines":["SONIOX","AZURE"]}}"#.utf8)
            case "/translation/route/resolve":
                let body = try #require(request.httpBody)
                let fields = try JSONDecoder().decode([String: String].self, from: body)
                #expect(fields == ["deviceModel": "RayNeo iO", "networkType": "WIFI"])
                return Data(
                    #"{"code":0,"data":{"accessMode":"DIRECT","translationEndpoint":["https://xr-api-sg-p.rayneo.com"],"routeToken":"route"}}"#
                        .utf8)
            default: throw URLError(.badURL)
            }
        }
        try await cloud.login(email: "owner@example.net", password: "fixture")
        let plan = VoicePlan.translation(settings)
        let session = try await cloud.prepareVoice(plan, model: "RayNeo iO", network: "WIFI")
        #expect(session.request.url?.host == "xr-api-sg-p.rayneo.com")
        #expect(session.request.value(forHTTPHeaderField: "region") == "eu")
        #expect(session.wire.service == .translation(settings, engine))
        #expect(session.wire.account == "abc")
        let assistant = try await cloud.prepareVoice(.assistant("ja-JP"), model: "RayNeo iO", network: nil)
        #expect(assistant.request.url?.host == "xr-api-eu-p.rayneo.com")
        #expect(assistant.wire.language == "ja-JP")
        #expect(assistant.wire.service.number == 10)
        let config = try Protobuf(assistant.wire.config())
        #expect(try config.text(4).hasPrefix("RC_"))
        let parameters = try Protobuf(Protobuf(config.bytes(7)).bytes(2))
        #expect(try parameters.text(14) == assistant.wire.dialog)
        #expect(try parameters.text(6) == "ja-JP")
        let rewind = try await cloud.prepareVoice(
            .rewind(language: "en-US", task: "from-glasses"), model: "RayNeo iO", network: nil)
        #expect(rewind.wire.service == .rewind("from-glasses"))
        #expect(rewind.wire.language == "en-US")
        try await cloud.logout()
        await #expect(throws: CloudError.signInRequired) {
            try await cloud.prepareVoice(plan, model: "RayNeo iO", network: "WIFI")
        }
    }

    @Test func routeCannotRedirectAudioOrCredentialsOutsideRayNeoOrInventAMissingVendor() throws {
        let caps = Data(#"{"code":0,"data":{"default":{"TRANSLATION":"SONIOX"}}}"#.utf8)
        let route = Data(
            #"{"code":0,"data":{"accessMode":"DIRECT","translationEndpoint":["https://example.org"],"routeToken":"t"}}"#
                .utf8)
        let options = try CloudAccount.response(caps, business: true, failure: .invalidResponse)
        let vendor = try TranslationRoute.vendor(options, mode: "TRANSLATION")
        let resolved = try CloudAccount.response(route, business: true, failure: .invalidResponse)
        #expect(throws: CloudError.untrustedOrigin) { try TranslationRoute(vendor: vendor, resolved: resolved) }
        #expect(throws: CloudError.invalidResponse) { try TranslationRoute.vendor([:], mode: "TRANSLATION") }
    }

    @Test func audioRequiresServiceReadinessAndRevocationKeepsTheResponsePathOpen() async throws {
        let wire = VoiceWire(service: .rayClaw, language: "en-US", account: "demo")
        let feed = AudioFeed(capacity: 3)
        let input = AsyncStream<Data>.makeStream()
        let output = VoiceInbox()
        let socket = VoiceSocket(
            send: { await output.write($0) },
            receive: {
                for await bytes in input.stream { return bytes }
                throw VoiceFailure.disconnected
            }, close: { input.continuation.finish() })
        let session = Task { try await socket.run(wire, feed: feed) { await output.record($0) } }
        var sent = output.frames.stream.makeAsyncIterator()
        #expect(feed.send(Data([7, 9]), at: .now))
        #expect(await sent.next() == wire.config())
        var reply = Data([8, 10, 26, 1, 48])
        reply.blob(2, Data(wire.dialog.utf8))
        reply.blob(8, Data(wire.session.utf8))
        var wrong = Data([8, 6, 26, 1, 48])
        wrong.blob(6, Data([16, 3]))
        input.continuation.yield(wrong)
        #expect(await output.sent.count == 1)
        input.continuation.yield(reply)
        #expect(await sent.next() == wire.audio(Data([7, 9]), index: 1))
        feed.close()
        #expect(!feed.send(Data([99]), at: .now))
        reply.blob(6, Data([8, 7]))
        input.continuation.yield(reply)
        try await session.value
        #expect(await output.sent.count == 2)
        #expect(await output.events == [.ready, .finished])
    }

    @Test func lifeLogSendsTheQueueBeforeClosingAndAcceptsTheFinalTranscript() async throws {
        let wire = VoiceWire(service: .lifeLog("note"), language: "en-US", account: "demo")
        let feed = AudioFeed(capacity: 2)
        let input = AsyncStream<Data>.makeStream()
        let output = VoiceInbox()
        let end = try #require(wire.finish())
        let socket = VoiceSocket(
            send: { bytes in
                await output.write(bytes)
                if bytes == wire.config() { input.continuation.yield(Data([8, 9, 50, 2, 8, 3])) }
                if bytes == end {
                    // Voice activity stopped, final "Hi" for round 1, then the end event.
                    input.continuation.yield(Data([8, 9, 50, 6, 8, 2, 26, 2, 32, 1]))
                    input.continuation.yield(Data([8, 9, 50, 13, 8, 1, 18, 9, 18, 2, 72, 105, 24, 1, 34, 1, 49]))
                    input.continuation.yield(Data([8, 9, 50, 6, 8, 2, 26, 2, 8, 1]))
                    input.continuation.finish()
                }
            },
            receive: {
                for await bytes in input.stream { return bytes }
                throw VoiceFailure.disconnected
            }, close: { input.continuation.finish() })
        try await socket.run(wire, feed: feed, handshakeTimeout: .seconds(1)) { event in
            await output.record(event)
            if event == .ready {
                #expect(feed.send(opusSilence, at: .now))
                feed.finishInput()
            }
        }
        #expect(await output.sent == [wire.config(), wire.audio(opusSilence, index: 1), end])
        #expect(await output.events == [.ready, .dictation(round: "1", text: "Hi", final: true), .finished])
    }

    @Test func rewindGetsItsFirstResponseAfterTheAudio() async throws {
        let wire = VoiceWire(service: .rewind("recent"), language: "en-US", account: "demo")
        let feed = AudioFeed(capacity: 2)
        let clip = Data([3, 4])
        #expect(feed.send(clip, at: .now, last: true))
        let input = AsyncStream<Data>.makeStream()
        let output = VoiceInbox()
        let socket = VoiceSocket(
            send: { bytes in
                await output.write(bytes)
                if bytes == wire.audio(clip, index: 1, last: true) {
                    // Rewind sends STREAM_END even for silence, without a preceding CONFIG_RESP.
                    input.continuation.yield(Data([8, 12, 50, 4, 18, 2, 16, 5]))
                }
            },
            receive: {
                for await bytes in input.stream { return bytes }
                throw VoiceFailure.disconnected
            }, close: { input.continuation.finish() })
        try await socket.run(wire, feed: feed, handshakeTimeout: .seconds(1)) { await output.record($0) }
        #expect(await output.sent == [wire.config(), wire.audio(clip, index: 1, last: true)])
        #expect(await output.events == [.ready, .finished])
    }

    @Test func aSilentStreamConfirmsRecoveryOnlyAfterTheKeepaliveSucceeds() async throws {
        let wire = VoiceWire(service: .recognition, language: "en-US", account: "demo")
        let input = AsyncStream<Data>.makeStream()
        let output = VoiceInbox()
        input.continuation.yield(Data([8, 1, 50, 2, 16, 3]))
        let socket = VoiceSocket(
            send: { _ in },
            receive: {
                for await bytes in input.stream { return bytes }
                throw VoiceFailure.disconnected
            }, close: { input.continuation.finish() },
            ping: { try await output.ping() })
        await #expect(throws: VoiceFailure.disconnected) {
            try await socket.run(wire, feed: AudioFeed(capacity: 1), pingInterval: .milliseconds(10)) {
                await output.record($0)
            }
        }
        #expect(await output.events == [.ready, .pong])
    }

    @Test func aStalledHandshakeCannotDrainBufferedAudio() async throws {
        let wire = VoiceWire(service: .translation(settings, engine), language: "en-US", account: "demo")
        let feed = AudioFeed(capacity: 2)
        #expect(feed.send(Data([1]), at: .now))
        let output = VoiceInbox()
        let socket = VoiceSocket(
            send: { await output.write($0) },
            receive: {
                try await Task.sleep(for: .seconds(10))
                return Data()
            }, close: {})
        await #expect(throws: VoiceFailure.timedOut) {
            try await socket.run(wire, feed: feed, handshakeTimeout: .milliseconds(25)) { _ in }
        }
        #expect(await output.sent.count == 1)
    }

    @Test func retriesReuseOnlyTheCatalogAndAlwaysResolveAFreshRoute() async throws {
        let reads = Mutex(0)
        let routes = Mutex(0)
        let cloud = RayNeoCloud(client: CloudTests().credentials) { request in
            switch request.url?.lastPathComponent {
            case "account": return Data(#"{"data":{"domain":"https://xr-api-eu-p.rayneo.com"}}"#.utf8)
            case "login":
                return Data(#"{"data":{"accountId":1,"token":"old","refreshToken":"r","expiresIn":900}}"#.utf8)
            case "refresh": return Data(#"{"code":0,"data":{"token":"new","expiresIn":900}}"#.utf8)
            case "engine-capabilities":
                reads.withLock { $0 += 1 }
                return Data(#"{"code":0,"data":{"default":"ASR"}}"#.utf8)
            case "resolve":
                let i = routes.withLock { $0 += 1; return $0 }
                if i == 1 { throw CloudError.serviceUnavailable }
                if i == 4 { throw CloudError.signInRequired }
                if i == 6 { return Data(#"{"code":0,"data":{}}"#.utf8) }
                return Data("""
                    {"code":0,"data":{"accessMode":"BACKFLOW","translationEndpoint":["https://xr-api-eu-p.rayneo.com"],
                    "routeToken":"r\(i)"}}
                    """.utf8)
            default: throw URLError(.badURL)
            }
        }
        try await cloud.login(email: "a@example.net", password: "test")
        let window = UUID()
        func connect(_ settings: CaptionSettings, _ group: UUID) async throws -> VoiceService {
            try await cloud.prepareVoice(.translation(settings), model: "iO", network: "WIFI", retryGroup: group)
                .wire.service
        }
        await #expect(throws: CloudError.serviceUnavailable) { try await connect(settings, window) }
        for index in [2, 3] {
            let connected = try await connect(settings, window)
            #expect(connected == .translation(settings, .init(vendor: "ASR", access: .backflow, token: "r\(index)")))
        }
        #expect(reads.withLock { $0 } == 1)
        _ = try await connect(settings, window)
        #expect(reads.withLock { $0 } == 2)
        await #expect(throws: CloudError.invalidResponse) { try await connect(settings, window) }
        _ = try await connect(settings, window)
        #expect(reads.withLock { $0 } == 3)
        _ = try await connect(.init(transcribing: "ja-JP"), window)
        let next = UUID()
        _ = try await connect(.init(transcribing: "ja-JP"), next)
        #expect(reads.withLock { $0 } == 5)
        try await cloud.logout()
        try await cloud.login(email: "b@example.net", password: "test")
        _ = try await connect(.init(transcribing: "ja-JP"), next)
        #expect(reads.withLock { $0 } == 6)
    }
}

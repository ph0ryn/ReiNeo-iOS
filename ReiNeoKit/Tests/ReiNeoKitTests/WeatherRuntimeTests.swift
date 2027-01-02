import Foundation
import Synchronization
import Testing

@testable import ReiNeoKit

private actor WeatherService {
    private(set) var requests: [URLRequest] = []
    private var online = true
    private var temperature = 12

    func disconnect() { online = false }
    func reconnect() { online = true }
    func setTemperature(_ value: Int) { temperature = value }

    func respond(_ request: URLRequest) throws -> Data {
        switch request.url?.path {
        case "/route/account":
            return Data(#"{"data":{"domain":"https://xr-api-us-p.rayneo.com"}}"#.utf8)
        case "/identify/login":
            return Data(#"{"data":{"accountId":42,"token":"a","refreshToken":"r","expiresIn":3600}}"#.utf8)
        case "/profileapi/v1/voice-languages/list":
            return Data(#"{"code":0,"data":{"languages":[]}}"#.utf8)
        case "/profileapi/weather/getWeatherInfo":
            requests.append(request)
            guard online else { throw CloudError.serviceUnavailable }
            return Data("""
                {"code":0,"data":{"hourly":[
                    {"fxTime":"\(Date.now.ISO8601Format())","temp":"\(temperature)","icon":"101","text":"曇り"}
                ]}}
                """.utf8)
        default: throw URLError(.badURL)
        }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct WeatherRuntimeTests {
    private let service = WeatherService()
    let request = Message(type: 19, text: #"{"cmd":"current_weather_request","payload":{"value":0}}"#)

    private func glasses() -> ConnectedGlasses {
        let cloud = RayNeoCloud(client: CloudTests().credentials) { try await service.respond($0) }
        let runtime = GlassesRuntime(voice: .live(cloud), cloud: cloud, network: { AsyncStream { $0.finish() } })
        return ConnectedGlasses(runtime: runtime)
    }

    private func connected(cancelInitialWeather: Bool = false) async throws -> ConnectedGlasses {
        let g = glasses()
        try await g.runtime.login(email: "test@example.net", password: "test")
        try await g.connect()
        let settings = Message(type: 4, text: #"{"generalSettings":{"language":"ja-JP"}}"#)
        try await g.receive(15, settings.encoded)
        if cancelInitialWeather {
            #expect(await locations(g).count == 1)
            await g.runtime.stopWeatherRequest()
        }
        return g
    }

    private func locations(_ g: ConnectedGlasses) async -> [(UUID, WeatherLocation?)] {
        await g.runtime.request(.stopScan)
        var requests: [(UUID, WeatherLocation?)] = []
        for await command in g.runtime.output {
            if case .stopScan = command { break }
            if case .weatherLocation(let id, let cached, _) = command { requests.append((id, cached)) }
        }
        return requests
    }

    private func expectWeather(_ g: ConnectedGlasses, location id: UUID) async throws {
        let fix = WeatherLocation(point: try GeoPoint(latitude: 35, longitude: 139), time: .now)
        await g.runtime.handle(.weatherLocation(id, .fix(fix)))
        try await expectWeatherUpdate(g)
    }

    private func expectWeatherUpdate(_ g: ConnectedGlasses, on link: Link = .ble, temperature: Int = 12) async throws {
        let frames = try await g.frames(on: 15, link: link) { try Message(decoding: $0.payload).type == 18 }
        let body = try Message(decoding: #require(frames.last).payload).object()
        #expect(body["cmd"] as? String == "current_weather_update")
        #expect(try body.nested("payload")?.nested("data")?.integer("temp") == temperature)
    }

    private func connectedWithExpiredWeather() async throws -> ConnectedGlasses {
        let g = try await connected()
        let (first, _) = try #require(await locations(g).first)
        try await expectWeather(g, location: first)
        await g.runtime.ageWeather(by: 3600)
        return g
    }

    @Test func initialWeatherStartsAndSchedulesEvenIfDashboardReadFails() async throws {
        let g = glasses()
        try await g.runtime.login(email: "test@example.net", password: "test")
        try await g.connect()
        #expect(await g.runtime.state.dashboard.phase == .loading)
        let (id, _) = try #require(await locations(g).first)
        try await g.receive(15, Message(type: 19, text: #"{"cmd":"dashboard_config"}"#).encoded)
        #expect(await g.runtime.state.dashboard.issue != nil)
        try await expectWeather(g, location: id)
        #expect(await g.runtime.hasWeatherRefresh)
    }

    @Test func openingDashboardRetriesFailedInitialWeather() async throws {
        let g = try await connected()
        let (initial, _) = try #require(await locations(g).first)
        let fix = WeatherLocation(point: try GeoPoint(latitude: 35, longitude: 139), time: .now)
        await service.disconnect()
        await g.runtime.handle(.weatherLocation(initial, .fix(fix)))
        for await state in await g.runtime.updates() where state.dashboard.weatherIssue != nil { break }
        await service.reconnect()
        await g.runtime.refreshDashboard()
        let (retry, _) = try #require(await locations(g).first)
        #expect(retry != initial)
        try await expectWeather(g, location: retry)
        #expect(await service.requests.count == 2)
        #expect(await g.runtime.state.dashboard.weatherIssue == nil)
    }

    @Test func automaticPushJoinsAnMFiRequestBeforeMFiDisconnects() async throws {
        let g = try await connected(cancelInitialWeather: true)
        await g.runtime.handle(.accessory(g.id, .connected("first")))
        try await g.receive(15, request.encoded, on: .mfi)
        let (id, _) = try #require(await locations(g).last)
        await g.runtime.pushCurrentWeather()
        await g.runtime.handle(.accessory(g.id, .disconnected))
        try #require(await g.runtime.pendingWeatherID == id)
        try await expectWeather(g, location: id)
    }

    @Test func connectionSendsTheTemperatureBesideTheClockWithoutAWeatherWidgetOrRequest() async throws {
        let g = glasses()
        try await g.runtime.login(email: "test@example.net", password: "test")
        await g.runtime.setForeground(true)
        try await g.connect()
        let frames = try await g.frames(on: 15) { try Message(decoding: $0.payload).type == 18 }
        let sent = try frames.map { try Message(decoding: $0.payload) }.filter { $0.type == 18 }
        #expect(try sent.map { try $0.object()["cmd"] as? String } == ["dashboard_config"])
        try await g.receive(15, DashboardTests().report(widgets: [2], zones: []).encoded)
        let (id, _) = try #require(await locations(g).first)
        try await expectWeather(g, location: id)
        #expect(await service.requests.count == 1)
    }

    @Test(arguments: [WeatherLocationEvent.denied, .unavailable])
    func foregroundRetriesMissingWeatherButDoesNotRepeatAFreshUpdate(failure: WeatherLocationEvent) async throws {
        let g = try await connected()
        try await g.receive(15, DashboardTests().report(widgets: [2], zones: []).encoded)
        let (first, _) = try #require(await locations(g).first)
        await g.runtime.handle(.weatherLocation(first, failure))
        #expect(await g.runtime.state.dashboard.weatherIssue != nil)
        await g.runtime.setForeground(true)
        let (second, _) = try #require(await locations(g).first)
        try await expectWeather(g, location: second)
        #expect(await g.runtime.state.dashboard.weatherIssue == nil)
        await g.runtime.setForeground(false)
        await g.runtime.setForeground(true)
        #expect(await locations(g).isEmpty)
        try await g.receive(15, DashboardTests.response("current_weather_update", value: 3).encoded)
        await g.runtime.setForeground(false)
        await g.runtime.setForeground(true)
        #expect(await locations(g).count == 1)
    }

    @Test func hourlyRefreshUsesTheAgeOfTheForecastAndCoalescesWithARequest() async throws {
        let g = try await connected()
        try await g.receive(15, DashboardTests().report(widgets: [], zones: []).encoded)
        let (first, _) = try #require(await locations(g).first)
        try await expectWeather(g, location: first)
        let fetched = try #require(await g.runtime.weatherCache.forecast?.fetched)
        await g.runtime.refreshWeatherIfNeeded(at: fetched.addingTimeInterval(3599))
        #expect(await locations(g).isEmpty)
        await g.runtime.refreshWeatherIfNeeded(at: fetched.addingTimeInterval(3600))
        let (second, _) = try #require(await locations(g).first)
        try await g.receive(15, request.encoded)
        #expect(await locations(g).isEmpty)
        #expect(first != second)
        await g.runtime.handle(.closed(g.id, "Disconnected"))
        await g.runtime.refreshWeatherIfNeeded(at: fetched.addingTimeInterval(7200))
        #expect(await locations(g).isEmpty)
    }

    @Test func hourlyRefreshCanFetchNewWeatherWhenBackgroundLocationIsUnavailable() async throws {
        let g = try await connectedWithExpiredWeather()
        await service.setTemperature(9)
        await g.runtime.refreshWeatherIfNeeded()
        let (hourly, cached) = try #require(await locations(g).first)
        #expect(cached == nil)
        await g.runtime.handle(.weatherLocation(hourly, .unavailable))
        try #require(await g.runtime.state.dashboard.weatherIssue == nil)
        try await expectWeatherUpdate(g, temperature: 9)
        #expect(await service.requests.count == 2)
        #expect(await service.requests.last?.url?.query == "location=139.000000,35.000000&lang=ja")

        await g.runtime.handle(.accessory(g.id, .connected("test")))
        try await g.receive(15, request.encoded, on: .mfi)
        let (requested, _) = try #require(await locations(g).first)
        await g.runtime.handle(.weatherLocation(requested, .unavailable))
        try await expectWeatherUpdate(g, on: .mfi, temperature: 9)
        #expect(await service.requests.count == 2)

        await g.runtime.setForeground(true)
        let (resumed, previous) = try #require(await locations(g).first)
        #expect(previous == nil)
        await service.setTemperature(7)
        let moved = WeatherLocation(point: try GeoPoint(latitude: 36, longitude: 140), time: .now)
        await g.runtime.handle(.weatherLocation(resumed, .fix(moved)))
        try await expectWeatherUpdate(g, temperature: 7)
        #expect(await service.requests.last?.url?.query == "location=140.000000,36.000000&lang=ja")
        await g.runtime.setForeground(false)
        await g.runtime.setForeground(true)
        #expect(await locations(g).isEmpty)
    }

    @Test(arguments: [false, true])
    func locationTimeoutRequiresPermissionBeforeUsingTheLastLocation(authorized: Bool) async throws {
        let g = try await connectedWithExpiredWeather()
        try await g.receive(15, request.encoded)
        let (id, _) = try #require(await locations(g).first)
        if authorized { await g.runtime.handle(.weatherLocation(id, .locating)) }
        await g.runtime.weatherTimedOut(id)
        if authorized {
            try #require(await g.runtime.state.dashboard.weatherIssue == nil)
            try await expectWeatherUpdate(g)
            #expect(await service.requests.count == 2)
        } else {
            #expect(await g.runtime.state.dashboard.weatherIssue != nil)
            #expect(try await g.messages(on: 15).filter { $0.type == 18 }.isEmpty)
            #expect(await service.requests.count == 1)
        }
    }

    @Test func failedRefreshNeverResendsAnExpiredForecastAndCanRecoverWithoutANewFix() async throws {
        let g = try await connectedWithExpiredWeather()
        await g.runtime.handle(.network(false))
        try await g.receive(15, request.encoded)
        let (offline, _) = try #require(await locations(g).first)
        await g.runtime.handle(.weatherLocation(offline, .unavailable))
        #expect(try await g.messages(on: 15).filter { $0.type == 18 }.isEmpty)
        #expect(await g.runtime.state.dashboard.weatherIssue != nil)
        #expect(await service.requests.count == 1)

        await g.runtime.handle(.network(true))
        let (retry, _) = try #require(await locations(g).first)
        await g.runtime.handle(.weatherLocation(retry, .unavailable))
        try await expectWeatherUpdate(g)
        #expect(await service.requests.count == 2)
        #expect(await g.runtime.state.dashboard.weatherIssue == nil)
    }

    @Test func weatherAndMuseShareOneSubscriptionAndReplayTheCurrentPath() async throws {
        let subscriptions = Mutex<[AsyncStream<Bool>.Continuation]>([])
        let cloud = RayNeoCloud(client: CloudTests().credentials) { try await service.respond($0) }
        let runtime = GlassesRuntime(voice: .live(cloud), cloud: cloud, network: {
            AsyncStream { path in subscriptions.withLock { $0.append(path) } }
        })
        let g = ConnectedGlasses(runtime: runtime)
        try await g.connect()
        #expect(subscriptions.withLock { $0.isEmpty })
        try await runtime.login(email: "test@example.net", password: "test")
        let path = try #require(subscriptions.withLock { $0.first })
        path.yield(false)
        for _ in 0..<100 where await runtime.weatherOnline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await !runtime.weatherOnline)
        try await g.muse(.ready(true))
        let supported = try CapabilityPacket.response("OK", MuseRuntimeTests().caps).encoded()
        try await g.receive(6, supported)
        #expect(await runtime.state.muse.online == false)
        let packets = try await g.outgoingMuse().map(\.packet)
        #expect(packets.filter { $0 == .offline }.count == 1)
        #expect(!packets.contains(.readyAck))
        #expect(subscriptions.withLock { $0.count } == 1)
        try await runtime.logout()
        path.yield(true)
        for await state in await runtime.updates() where state.muse.online == true { break }
        try await g.receive(6, CapabilityPacket.response("OK", [:]).encoded())
        guard case .terminated = path.yield(false) else {
            Issue.record("Unused path still subscribed")
            return
        }
        try await g.receive(6, supported)
        #expect(subscriptions.withLock { $0.count } == 2)
        #expect(await runtime.state.muse.online == nil)
        let next = try #require(subscriptions.withLock { $0.last })
        next.yield(false)
        for await state in await runtime.updates() where state.muse.online == false { break }
        await runtime.handle(.closed(g.id, "Lost connection"))
        guard case .terminated = next.yield(true) else {
            Issue.record("Disconnected path still subscribed")
            return
        }
    }

    @Test func networkRecoveryUpdatesLocalWeatherOnlyWhileSignedInAndConnected() async throws {
        let g = try await connected(cancelInitialWeather: true)
        await g.runtime.handle(.network(false))
        try await g.receive(15, DashboardTests().report(widgets: [], zones: []).encoded)
        await g.runtime.setForeground(true)
        #expect(await locations(g).isEmpty)
        await g.runtime.handle(.network(true))
        let (first, _) = try #require(await locations(g).first)
        try await expectWeather(g, location: first)
        await g.runtime.handle(.network(true))
        #expect(await locations(g).isEmpty)
        await g.runtime.handle(.network(false))
        try await g.receive(15, request.encoded)
        let (offline, _) = try #require(await locations(g).first)
        try await expectWeather(g, location: offline)
        await g.runtime.handle(.network(true))
        let (second, _) = try #require(await locations(g).first)
        try await expectWeather(g, location: second)
        #expect(await service.requests.count == 1)
        try await g.runtime.logout()
        await g.runtime.handle(.network(false))
        await g.runtime.handle(.network(true))
        #expect(await locations(g).isEmpty)
    }

    @Test(arguments: [false, true])
    func accountBecomingAvailableAfterConnectionStartsWeatherSync(restoring: Bool) async throws {
        let g = glasses()
        if restoring {
            try await g.runtime.cloud.login(email: "test@example.net", password: "test")
            await g.runtime.simulateVoiceLanguageRestore(nil)
        }
        try await g.connect()
        await g.runtime.setForeground(true)
        #expect(await locations(g).isEmpty)
        if restoring {
            await g.runtime.restoreAccount()
        } else {
            try await g.runtime.login(email: "test@example.net", password: "test")
        }
        let frames = try await g.frames(on: 15) { try Message(decoding: $0.payload).type == 18 }
        let sent = try frames.map { try Message(decoding: $0.payload) }.filter { $0.type == 18 }
        #expect(try sent.map { try $0.object()["cmd"] as? String } == ["dashboard_config"])
        try await g.receive(15, DashboardTests().report(widgets: [], zones: []).encoded)
        #expect(await locations(g).count == 1)
    }

    @Test func anEarlyRequestWaitsForAccountRestorationAndSurvivesLossOfOnlyTheOtherLink() async throws {
        let cloud = RayNeoCloud(client: CloudTests().credentials) { try await service.respond($0) }
        try await cloud.login(email: "test@example.net", password: "test")
        let runtime = GlassesRuntime(voice: .live(cloud), cloud: cloud)
        await runtime.simulateVoiceLanguageRestore(nil)
        let g = ConnectedGlasses(runtime: runtime)
        try await g.open()
        try await g.receive(15, request.encoded)
        try await g.authenticate()
        #expect(await locations(g).isEmpty)
        await runtime.restoreAccount()
        let (id, _) = try #require(await locations(g).first)
        await runtime.handle(.accessory(g.id, .connected("test")))
        try await g.receive(15, request.encoded, on: .mfi)
        await runtime.handle(.accessory(g.id, .disconnected))
        let fix = WeatherLocation(point: try GeoPoint(latitude: 35, longitude: 139), time: .now)
        await runtime.handle(.weatherLocation(id, .fix(fix)))
        let frames = try await g.frames(on: 15) { try Message(decoding: $0.payload).type == 18 }
        let response = try Message(decoding: #require(frames.last).payload)
        #expect(try response.object()["cmd"] as? String == "current_weather_update")
        #expect(await service.requests.count == 1)
    }

    @Test func respondsOnTheRequestingLinkWithoutOpeningOrChangingDashboardSettings() async throws {
        let g = try await connected(cancelInitialWeather: true)
        await g.runtime.handle(.accessory(g.id, .connected("test")))
        try await g.receive(15, request.encoded, on: .mfi)
        try await g.receive(15, request.encoded, on: .mfi)
        let pending = await locations(g)
        try #require(pending.count == 1)
        #expect(pending[0].1 == nil)
        let fix = WeatherLocation(point: try GeoPoint(latitude: -12.3, longitude: 45), time: .now)
        await g.runtime.handle(.weatherLocation(pending[0].0, .fix(fix)))
        let replies = try await g.frames(on: 15, link: .mfi) { try Message(decoding: $0.payload).type == 18 }
        let message = try Message(decoding: #require(replies.last).payload)
        let body = try message.object()
        #expect(body["cmd"] as? String == "current_weather_update")
        #expect(try body.nested("payload")?.nested("data")?.integer("temp") == 12)
        #expect(await service.requests.first?.url?.query == "location=45.000000,-12.300000&lang=ja")
        #expect(await g.runtime.state.dashboard.layout == nil)
        try await g.receive(15, DashboardTests.response("current_weather_update", value: 3).encoded, on: .mfi)
        #expect(await g.runtime.state.dashboard.weatherIssue?.contains("3") == true)
        #expect(await g.runtime.state.dashboard.issue == nil)

        try await g.receive(15, request.encoded)
        let (id, cached) = try #require(await locations(g).first)
        #expect(cached?.point == fix.point)
        await g.runtime.handle(.weatherLocation(id, .fix(fix)))
        #expect(try await g.messages(on: 15).filter { $0.type == 18 }.count == 1)
        #expect(await service.requests.count == 1)
        #expect(await g.runtime.state.dashboard.weatherIssue == nil)
    }

    @Test func cityRequestsDoNotStartLocationAndSigningOutCancelsAutomaticWeather() async throws {
        let g = try await connected()
        let (id, _) = try #require(await locations(g).first)
        try await g.receive(15, DashboardTests.response("weather_request").encoded)
        #expect(await locations(g).isEmpty)
        try await g.receive(15, DashboardTests().report(widgets: [1], zones: []).encoded)
        try await g.receive(15, request.encoded)
        #expect(await locations(g).isEmpty)
        try await g.runtime.logout()
        let fix = WeatherLocation(point: try GeoPoint(latitude: 35, longitude: 139), time: .now)
        await g.runtime.handle(.weatherLocation(id, .fix(fix)))
        try await g.receive(15, request.encoded)
        #expect(await locations(g).isEmpty)
        #expect(await service.requests.isEmpty)
        #expect(await g.runtime.state.dashboard.weatherIssue?.contains("Sign in") == true)
    }

    @Test(arguments: [WeatherLocationEvent.denied, .needsPermission])
    func temporaryLocationFailureCanUseFreshWeatherButLossOfPermissionClearsBothCaches(
        change: WeatherLocationEvent
    ) async throws {
        let g = try await connected()
        try await g.receive(15, request.encoded)
        let (first, _) = try #require(await locations(g).first)
        let fix = WeatherLocation(point: try GeoPoint(latitude: 35, longitude: 139), time: .now)
        await g.runtime.handle(.weatherLocation(first, .fix(fix)))
        _ = try await g.frames(on: 15) { try Message(decoding: $0.payload).type == 18 }
        try await g.receive(15, request.encoded)
        let (second, _) = try #require(await locations(g).first)
        await g.runtime.handle(.weatherLocation(second, .unavailable))
        #expect(try await g.messages(on: 15).filter { $0.type == 18 }.count == 1)

        try await g.receive(15, request.encoded)
        let (third, _) = try #require(await locations(g).first)
        await g.runtime.handle(.weatherLocation(third, change))
        if case .needsPermission = change { await g.runtime.handle(.weatherLocation(third, .unavailable)) }
        #expect(try await g.messages(on: 15).filter { $0.type == 18 }.isEmpty)
        #expect(await g.runtime.state.dashboard.weatherIssue != nil)
        try await g.receive(15, request.encoded)
        let (fourth, cached) = try #require(await locations(g).first)
        #expect(cached == nil)
        await g.runtime.handle(.weatherLocation(fourth, .unavailable))
        #expect(try await g.messages(on: 15).filter { $0.type == 18 }.isEmpty)
        #expect(await service.requests.count == 1)
    }

    @Test func locationResultsBelongOnlyToTheRequestAndLinkThatStartedThem() async throws {
        let g = try await connected(cancelInitialWeather: true)
        let fix = WeatherLocation(point: try GeoPoint(latitude: 35, longitude: 139), time: .now)
        await g.runtime.handle(.accessory(g.id, .connected("first")))
        try await g.receive(15, request.encoded, on: .mfi)
        let (old, _) = try #require(await locations(g).first)
        await g.runtime.handle(.accessory(g.id, .disconnected))
        await g.runtime.handle(.accessory(g.id, .connected("second")))
        try await g.receive(15, request.encoded)
        let (current, _) = try #require(await locations(g).first)
        #expect(old != current)
        await g.runtime.handle(.weatherLocation(old, .fix(fix)))
        await g.runtime.handle(.closed(g.id, "Disconnected"))
        let next = ConnectedGlasses(runtime: g.runtime, peer: g.peer)
        try await next.connect()
        await g.runtime.handle(.weatherLocation(current, .fix(fix)))
        #expect(await service.requests.isEmpty)
        let frames = try await next.frames(on: 15) { try Message(decoding: $0.payload).type == 18 }
        let sent = try frames.map { try Message(decoding: $0.payload) }.filter { $0.type == 18 }
        #expect(try sent.map { try $0.object()["cmd"] as? String } == ["dashboard_config"])
        try await next.receive(15, DashboardTests().report(widgets: [2], zones: []).encoded)
        let (fresh, cached) = try #require(await locations(next).first)
        #expect(fresh != current && cached == nil)
    }

    @Test func aNewLocationCannotReceiveThePreviousLocationsWeatherIfTheNetworkIsDown() async throws {
        let g = try await connected()
        try await g.receive(15, request.encoded)
        let (first, _) = try #require(await locations(g).first)
        let fix = WeatherLocation(point: try GeoPoint(latitude: 35, longitude: 139), time: .now)
        await g.runtime.handle(.weatherLocation(first, .fix(fix)))
        _ = try await g.frames(on: 15) { try Message(decoding: $0.payload).type == 18 }
        await service.disconnect()
        try await g.receive(15, request.encoded)
        let (second, _) = try #require(await locations(g).first)
        let moved = WeatherLocation(point: try GeoPoint(latitude: 36, longitude: 140), time: .now)
        await g.runtime.handle(.weatherLocation(second, .fix(moved)))
        for await state in await g.runtime.updates() where state.dashboard.weatherIssue != nil { break }
        #expect(try await g.messages(on: 15).filter { $0.type == 18 }.isEmpty)
        #expect(await service.requests.count == 2)
    }
}

private extension GlassesRuntime {
    func ageWeather(by interval: TimeInterval) {
        if let fix = weatherCache.location {
            weatherCache.location = WeatherLocation(point: fix.point, time: fix.time.addingTimeInterval(-interval))
        }
        weatherCache.forecast?.fetched.addTimeInterval(-interval)
    }

    var hasWeatherRefresh: Bool { weatherRefresh.end != nil }
    var pendingWeatherID: UUID? { weatherRequest?.id }
}

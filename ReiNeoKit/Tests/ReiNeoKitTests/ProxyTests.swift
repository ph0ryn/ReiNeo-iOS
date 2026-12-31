import Foundation
import Testing

@testable import ReiNeoKit

private final class GameService: URLProtocol {
    static let headers = ["Authorization": "Bearer test", "Content-Type": "application/json"]
    static let ranking = Data(#"{"records":[{"rank":3,"score":120}]}"#.utf8)

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GameService.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, url.host == "games.rayneo.cn",
            request.httpMethod == (url.path == "/test-ranking" ? "GET" : "POST"),
            Self.headers.allSatisfy({ request.value(forHTTPHeaderField: $0.key) == $0.value }),
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if url.path == "/test-ranking" { client?.urlProtocol(self, didLoad: Self.ranking) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

struct ProxyTests {
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func gameRequestsReturnOverMFiWithoutChangingSiteAccess(existingPermission: Bool) async throws {
        let session = GameService.session()
        defer { session.invalidateAndCancel() }
        let runtime = GlassesRuntime(voice: SpeechService().client, proxySession: session)
        let glasses = ConnectedGlasses(runtime: runtime)
        try await glasses.connect()
        await runtime.handle(.accessory(glasses.id, .connected("test")))

        if existingPermission {
            let message = try Message(
                type: 1, object: ["method": "GET", "url": "https://api.rayneo.com", "requestId": "other"])
            try await glasses.receive(25, message.encoded)
            await runtime.allowSite("api.rayneo.com")
            try #require(await runtime.state.network.allowed == "api.rayneo.com")
        }
        let access = await runtime.state.network
        for (method, path) in [
            ("POST", "/api/v2/account/authenticate/device"), ("POST", "/analytics/api/v1/events"),
            ("GET", "/test-ranking"),
        ] {
            let message = try Message(
                type: 1,
                object: [
                    "method": method, "url": "https://games.rayneo.cn" + path, "requestId": path,
                    "headers": GameService.headers, "bodyBase64": method == "POST" ? "e30=" : "",
                    "timeoutMs": 10_000, "maxResponseBytes": 16_384,
                ])
            try await glasses.receive(25, message.encoded, on: .mfi)
            let frames = try await glasses.frames(on: 25, link: .mfi) { _ in true }
            let reply = try Message(decoding: #require(frames.first).payload)
            let json = try reply.object()
            #expect(reply.type == 2)
            #expect(json["requestId"] as? String == path)
            try #require(json["proxySuccess"] as? Bool == true)
            #expect(json["httpStatusCode"] as? Int == 200)
            if method == "GET" {
                #expect(json["bodyBase64"] as? String == GameService.ranking.base64EncodedString())
            }
            #expect(await runtime.state.network == access)
        }
    }

    @Test func networkingDefaultsToDenyAndPermissionExpiresOnDisconnect() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        let runtime = glasses.runtime
        let url = "https://xr-api-us-p.rayneo.com/demo"
        let message = try Message(type: 1, object: ["method": "GET", "url": url, "requestId": "start"])
        let job = try ProxyEnvelope(message)
        let denied = try await runtime.networkReply(job, on: .ble)
        #expect(try denied?.object()["proxyErrorCode"] as? String == "REQUEST_NOT_ALLOWED")
        let site = try #require(await runtime.state.network.requested)
        #expect(site == "xr-api-us-p.rayneo.com")
        await runtime.allowSite("unrelated.example.com")
        #expect(await runtime.state.network.allowed == nil)
        await runtime.allowSite(site)
        #expect(await runtime.state.network.allowed == site)
        #expect(await runtime.state.network.active == 0)
        await runtime.handle(.closed(glasses.id, "Lost connection"))
        #expect(await runtime.state.network.allowed == nil)
        #expect(await runtime.state.network.requested == nil)
    }

    @Test func untrustedSitesNeverOfferAnApprovalAction() async throws {
        let session = GameService.session()
        defer { session.invalidateAndCancel() }
        let glasses = ConnectedGlasses(runtime: GlassesRuntime(voice: SpeechService().client, proxySession: session))
        try await glasses.connect()
        for url in [
            "https://127.0.0.1", "https://rayneo.com.example.org", "https://other-rayneo.com", "https://device.local",
            "https://rayneo.cn", "https://test-games.rayneo.cn", "https://other.games.rayneo.cn",
            "https://games.rayneo.cn.example.org", "http://games.rayneo.cn", "https://games.rayneo.cn:8443",
            "https://user@games.rayneo.cn",
        ] {
            let message = try Message(type: 1, object: ["method": "GET", "url": url, "requestId": "test"])
            try await glasses.receive(25, message.encoded)
            let denied = try #require(try await glasses.messages(on: 25).first)
            #expect(try denied.object()["proxyErrorCode"] as? String == "REQUEST_NOT_ALLOWED")
            #expect(await glasses.runtime.state.network.requested == nil)
            #expect(await glasses.runtime.state.network.active == 0)
        }
    }

    @Test func jsonAndProtobufRequestsRetainIdentityAndDoNotMixUpHTTPStatusAndTransportErrors() throws {
        let text =
            #"{"url":"https://example.com/demo","method":"get","requestId":"example","headers":{"Connection":"test","User-Agent":"ReiNeo"},"timeoutMs":100000,"maxResponseBytes":4}"#
        let raw = try Payload(bus: 25, bytes: Data(text.utf8))
        guard case .message(25, let decoded) = raw else {
            Issue.record("Unexpected format")
            return
        }
        #expect(decoded.type == 1 && decoded.version == 1)
        let message = Message(version: 3, type: 1, text: text)
        let job = try ProxyEnvelope(message)
        #expect(job.id == "example")
        let request = try job.request(allowing: ["example.com"])
        #expect(request.timeoutInterval == 15 && request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Connection") == nil)
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "ReiNeo")
        let success = try job.result(status: 404, headers: [:], body: Data([1, 2, 3, 4]))
        #expect(success.version == 3 && success.type == 2)
        let json = try success.object()
        #expect(json["proxySuccess"] as? Bool == true && json["httpStatusCode"] as? Int == 404)
        #expect(json["proxyErrorCode"] is NSNull && json["bodyBase64"] as? String == "AQIDBA==")
        #expect(
            try job.result(status: 200, headers: [:], body: Data(count: 5)).object()["proxyErrorCode"] as? String
                == "RESPONSE_TOO_LARGE")
        #expect(try job.result(status: 204, headers: [:], body: Data(count: 5)).object()["bodySize"] as? Int == 0)
    }

    @Test func unknownDestinationsAndCredentialsAreNeverForwardedByDefault() throws {
        for url in [
            "https://example.com", "http://example.com", "https://user:key@example.com", "https://127.0.0.1",
            "https://other.example.com",
        ] {
            let message = try Message(type: 1, object: ["method": "POST", "url": url, "requestId": "1"])
            let job = try ProxyEnvelope(message)
            #expect(throws: ProxyFailure.denied) { try job.request(allowing: []) }
            if url != "https://example.com" {
                #expect(throws: ProxyFailure.denied) { try job.request(allowing: ["example.com"]) }
            }
        }
        let cancel = try ProxyEnvelope(Message(type: 3, object: ["requestId": "123"]))
        #expect(cancel.id == "123" && cancel.isCancellation)
        #expect(try cancel.failure(.cancelled).object()["proxyErrorCode"] as? String == "REQUEST_CANCELLED")
        let bad = try ProxyEnvelope(
            Message(
                type: 1,
                object: [
                    "requestId": "example", "method": "POST",
                    "url": "https://example.com", "bodyBase64": "*",
                ]))
        #expect(throws: ProxyFailure.invalid) { try bad.request(allowing: ["example.com"]) }
    }
}

import Foundation
import Testing

@testable import ReiNeoKit

struct ProxyTests {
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
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        for domain in ["127.0.0.1", "rayneo.com.example.org", "other-rayneo.com", "device.local"] {
            let url = "https://\(domain)/demo"
            let message = try Message(type: 1, object: ["method": "GET", "url": url, "requestId": "test"])
            try await glasses.receive(25, message.encoded)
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

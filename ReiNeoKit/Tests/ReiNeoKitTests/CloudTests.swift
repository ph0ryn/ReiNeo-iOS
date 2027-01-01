import Foundation
import Testing

@testable import ReiNeoKit

private actor Server {
    var calls: [URLRequest] = []
    var domain = "https://xr-api-eu-p.rayneo.com"

    func respond(to request: URLRequest) async throws -> Data {
        calls.append(request)
        switch request.url?.path {
        case "/route/account":
            return try JSONSerialization.data(withJSONObject: ["data": ["domain": domain, "region": "eu"]])
        case "/identify/login":
            return Data(
                #"{"data":{"accountId":12345,"token":"access","refreshToken":"refresh","expiresIn":5,"rtExpiresIn":3600}}"#
                    .utf8)
        case "/authapi/token/refresh":
            try await Task.sleep(for: .milliseconds(20))
            return Data(#"{"code":0,"data":{"token":"fresh","refreshToken":"refresh2","expiresIn":3600}}"#.utf8)
        case "/profileapi/v1/voice-languages/list":
            return Data(
                #"{"code":0,"data":{"languages":[{"languageCode":"en-US","selected":false},{"languageCode":"ja-JP","selected":true}]}}"#
                    .utf8)
        default: throw URLError(.badURL)
        }
    }
}

struct CloudTests {
    let credentials = CloudClient(
        account: .init(appId: "accountClient", appKey: "accountKey"),
        api: .init(appId: "apiClient", appKey: "apiKey"),
        voice: .init(appId: "voiceClient", appKey: "voiceKey")
    )

    @Test func bundledClientRequiresAllThreePairs() throws {
        let values = [
            "AccountAppID": credentials.account.appId, "AccountAppKey": credentials.account.appKey,
            "APIAppID": credentials.api.appId, "APIAppKey": credentials.api.appKey,
            "VoiceAppID": credentials.voice.appId, "VoiceAppKey": credentials.voice.appKey,
        ]
        let client = try #require(try CloudClient.bundled(in: ["RayNeoCloudClient": values]))
        #expect(client.account.appId == credentials.account.appId)
        #expect(client.account.appKey == credentials.account.appKey)
        #expect(client.api.appId == credentials.api.appId)
        #expect(client.api.appKey == credentials.api.appKey)
        #expect(client.voice.appId == credentials.voice.appId)
        #expect(client.voice.appKey == credentials.voice.appKey)

        for key in values.keys {
            var incomplete = values
            incomplete[key] = ""
            #expect(throws: CloudError.invalidClient) {
                try CloudClient.bundled(in: ["RayNeoCloudClient": incomplete])
            }
        }
        #expect(try CloudClient.bundled(in: ["RayNeoCloudClient": values.mapValues { _ in "" }]) == nil)
        #expect(try CloudClient.bundled(in: [:]) == nil)
        #if os(macOS)
        #expect(try CloudClient.bundled() == nil)
        #endif
    }

    @Test func offlineBuildDoesNotReadAnAccountOrSendSignInRequests() async throws {
        let server = Server()
        let cloud = RayNeoCloud(client: nil, readAccount: { throw Keychain.Failure(status: -1) }) {
            try await server.respond(to: $0)
        }
        try await cloud.restore()
        #expect(await !cloud.configured)
        await #expect(throws: CloudError.notProvisioned) {
            try await cloud.login(email: "a@example.net", password: "fixture")
        }
        #expect(await server.calls.isEmpty)
    }

    @Test func signInBeforeAccountRestorationKeepsTheSameDeviceForVoice() async throws {
        let server = Server()
        let cloud = RayNeoCloud(client: credentials) { try await server.respond(to: $0) }
        try await cloud.login(email: "a@example.net", password: "fixture")
        let requests = await server.calls
        let route = try #require(requests.first { $0.url?.path == "/route/account" })
        let login = try #require(requests.first { $0.url?.path == "/identify/login" })
        #expect(route.value(forHTTPHeaderField: "appId") == credentials.account.appId)
        #expect(login.value(forHTTPHeaderField: "xtcl-app") == credentials.api.appId)

        try await cloud.restore()
        let voice = try await cloud.prepareVoice(.assistant("en-US"), model: "RayNeo iO", network: nil).request
        #expect(voice.value(forHTTPHeaderField: "app_id") == credentials.voice.appId)
        #expect(voice.value(forHTTPHeaderField: "rn-token")?.count == 64)
        let device = try #require(login.value(forHTTPHeaderField: "deviceId"))
        #expect(voice.value(forHTTPHeaderField: "deviceId") == device)
    }

    @Test func savedAccountRequiresItsRoutedRegion() throws {
        let legacy = Data(
            """
            {"email":"a@example.net","accountID":"123","domain":"https://xr-api-sg-p.rayneo.com",
            "token":"access","refreshToken":"refresh","accessExpiry":2000000000,"refreshExpiry":2000000000}
            """.utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(CloudAccount.self, from: legacy) }
    }

    @Test func accountReadFailureKeepsSignInAvailable() async throws {
        let server = Server()
        let cloud = RayNeoCloud(client: credentials, readAccount: { throw Keychain.Failure(status: -1) }) {
            try await server.respond(to: $0)
        }
        let runtime = GlassesRuntime(voice: .live(cloud), cloud: cloud)
        await runtime.restoreAccount()
        let state = await runtime.state
        #expect(state.account.configured)
        #expect(state.account.email == nil)
        #expect(state.issue?.contains("Keychain") == true)
        try await runtime.login(email: "a@example.net", password: "abc")
        #expect(await runtime.state.account.email == "a@example.net")
    }

    @Test func restoredRegionIsIndependentOfTheServiceOrigin() async throws {
        let account = try CloudAccount.login(
            validLogin, email: "a@example.net", domain: "https://xr-api-sg-p.rayneo.com", region: "eu")
        let cloud = RayNeoCloud(client: credentials, readAccount: { account }) { _ in throw URLError(.badURL) }
        try await cloud.restore()
        let request = try await cloud.prepareVoice(.assistant("en-US"), model: "RayNeo iO", network: nil).request
        #expect(request.url?.host == "xr-api-sg-p.rayneo.com")
        #expect(request.value(forHTTPHeaderField: "region") == "eu")
    }

    @Test func invalidSavedRegionDoesNotFallBackToTheDeviceOrServiceRegion() async throws {
        let account = try CloudAccount.login(
            validLogin, email: "a@example.net", domain: "https://xr-api-sg-p.rayneo.com", region: "")
        let cloud = RayNeoCloud(client: credentials, readAccount: { account }) { _ in throw URLError(.badURL) }
        let runtime = GlassesRuntime(voice: .live(cloud), cloud: cloud)
        await runtime.restoreAccount()
        let state = await runtime.state
        #expect(state.account.configured)
        #expect(state.account.email == nil)
        #expect(state.issue?.contains(CloudError.routeFailed.localizedDescription) == true)
    }

    @Test func productionAPIOriginRejectsUntrustedRedirectsAndCredentials() throws {
        for value in [
            "http://xr-api-eu-p.rayneo.com", "https://xr-api-eu-p.rayneo.com.example.org",
            "https://xr-api-eu-p.rayneo.com/login", "https://xr-api-eu-p.rayneo.com:443",
            "https://user@xr-api-us-p.rayneo.com", "https://example.com", "https://xr-api-eu-p.rayneo.com?q",
            "https://global-account.rayneo.com", "https://xr-api-eu-pre.rayneo.com",
        ] {
            #expect(throws: CloudError.untrustedOrigin) { try APIOrigin(value) }
        }
        #expect(try APIOrigin("https://xr-api-sg-p.rayneo.com/").base.host == "xr-api-sg-p.rayneo.com")
    }

    @Test func loginRoutesEmailAndOnlyTransmitsTheProtocolDigestAtTheSelectedOrigin() async throws {
        let server = Server()
        let cloud = RayNeoCloud(client: credentials, transport: { try await server.respond(to: $0) })
        try await cloud.login(email: "  a@example.net ", password: "abc")
        let requests = await server.calls
        try #require(requests.count == 2)
        #expect(requests[0].url?.host == "global-account.rayneo.com")
        #expect(
            requests[0].value(forHTTPHeaderField: "X-Authorization")?.hasPrefix(
                "HMAC-SHA256 Credential=accountClient,") == true)
        #expect(
            requests[1].value(forHTTPHeaderField: "xtcl-authorization")?.hasPrefix(
                "TCL1-HMAC-SHA256 Credential=apiClient,") == true)
        #expect(requests[1].url?.absoluteString == "https://xr-api-eu-p.rayneo.com/identify/login")
        let route = try #require(requests[0].httpBody)
        #expect(!String(decoding: route, as: UTF8.self).contains("password"))
        let data = try #require(requests[1].httpBody)
        let login = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(login["password"] as? String == "900150983cd24fb0d6963f7d28e17f72")
        let lookup = try #require(JSONSerialization.jsonObject(with: route) as? [String: Any])
        for payload in [lookup, login] {
            #expect(payload["loginName"] as? String == "a@example.net")
            #expect(payload["bindName"] as? String == "a@example.net")
            #expect(payload["type"] as? Int == 2)
            #expect(payload["bindType"] as? Int == 2)
            #expect(payload["sendType"] as? Int == 2)
            #expect(payload["runtimeType"] as? String == "email")
            #expect(payload["email"] == nil)
            #expect(payload["account"] == nil)
        }
        let device = try #require(requests[1].value(forHTTPHeaderField: "deviceId"))
        #expect(login["deviceId"] as? String == device)
        #expect(device.count == 32 && device.allSatisfy(\.isHexDigit))
        #expect(requests[0].value(forHTTPHeaderField: "deviceId") == "ios_" + device)
        #expect(requests[1].value(forHTTPHeaderField: "region") == "eu")
        for request in requests {
            #expect(request.value(forHTTPHeaderField: "device-code") == device)
            #expect(request.value(forHTTPHeaderField: "device-id") == device)
            #expect(request.value(forHTTPHeaderField: "device_id") == device)
            #expect(
                request.value(forHTTPHeaderField: "app-version") == request.value(forHTTPHeaderField: "version"))
            #expect(request.value(forHTTPHeaderField: "app-build-number")?.isEmpty == false)
            #expect(request.value(forHTTPHeaderField: "env") == "ios")
            #expect(request.value(forHTTPHeaderField: "locale") == "en-US")
        }
        #expect(login["deviceModel"] as? String == "iPhone")
        #expect(login["language"] as? String == "en")
        #expect((login["systemVersion"] as? String)?.first?.isNumber == true)
        #expect(login["countryCode"] as? String == Locale.current.region?.identifier)
        #expect(await cloud.email == "a@example.net")
    }

    @Test func routedRegionAndValidatedServiceDomainFollowTheAccountAcrossRefresh() async throws {
        let cloud = RayNeoCloud(client: credentials) { request in
            switch request.url?.path {
            case "/route/account":
                return Data(
                    #"{"data":{"domain":"https://xr-api-eu-p.rayneo.com","region":"eu","countryCode":"JP"}}"#.utf8)
            case "/identify/login":
                #expect(request.value(forHTTPHeaderField: "region") == "eu")
                let body = try #require(request.httpBody)
                let login = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
                #expect(login["countryCode"] as? String == "JP")
                return Data(
                    """
                    {"data":{"userInfo":{"accountId":"2001","domain":"https://xr-api-sg-p.rayneo.com"},
                    "token":"access","refreshToken":"refresh","expiresIn":5,"rtExpiresIn":7200}}
                    """.utf8)
            case "/authapi/token/refresh":
                #expect(request.url?.host == "xr-api-sg-p.rayneo.com")
                #expect(request.value(forHTTPHeaderField: "region") == "eu")
                return Data(#"{"code":0,"data":{"token":"rotated","expiresIn":3600}}"#.utf8)
            case "/profileapi/v1/voice-languages/list":
                #expect(request.url?.host == "xr-api-sg-p.rayneo.com")
                #expect(request.value(forHTTPHeaderField: "xtcl-access-token") == "rotated")
                #expect(request.value(forHTTPHeaderField: "region") == "eu")
                return Data(#"{"code":0,"data":{"languages":[{"languageCode":"en-US","selected":true}]}}"#.utf8)
            default: throw URLError(.badURL)
            }
        }
        try await cloud.login(email: "a@example.net", password: "abc")
        let result = try await cloud.voiceLanguages()
        #expect(result.map(\.id) == ["en-US"])
    }

    @Test func loginDoesNotAcceptAnUntrustedAPIDomainFromTheProfile() async {
        let cloud = RayNeoCloud(client: credentials) { request in
            if request.url?.path == "/route/account" {
                return Data(#"{"data":{"domain":"https://xr-api-eu-p.rayneo.com"}}"#.utf8)
            }
            return Data(
                """
                {"data":{"userInfo":{"accountId":2001,"domain":"https://example.com"},
                "token":"access","refreshToken":"refresh","expiresIn":3600,"rtExpiresIn":7200}}
                """.utf8)
        }
        await #expect(throws: CloudError.untrustedOrigin) {
            try await cloud.login(email: "a@example.net", password: "abc")
        }
        #expect(await cloud.email == nil)
    }

    @Test func concurrentAuthenticatedCallsShareOneRefreshAndLogoutRejectsFurtherRequests() async throws {
        let server = Server()
        let cloud = RayNeoCloud(client: credentials, transport: { try await server.respond(to: $0) })
        try await cloud.login(email: "a@example.net", password: "abc")
        async let voices = cloud.voiceLanguages()
        async let stream = cloud.prepareVoice(.assistant("ja-JP"), model: "RayNeo iO", network: nil).request
        let (languages, request) = try await (voices, stream)
        #expect(languages.first(where: \.selected)?.languageCode == "ja-JP")
        #expect(request.url?.scheme == "wss")
        #expect(request.value(forHTTPHeaderField: "xtcl-access-token") == "fresh")
        #expect(request.value(forHTTPHeaderField: "app_id") == "voiceClient")
        #expect(request.value(forHTTPHeaderField: "platform") == "ios")
        let all = await server.calls
        let refreshes = all.filter { $0.url?.path == "/authapi/token/refresh" }
        try #require(refreshes.count == 1)
        #expect(refreshes[0].value(forHTTPHeaderField: "xtcl-access-token") == "refresh")
        #expect(all.last?.value(forHTTPHeaderField: "xtcl-access-token") == "fresh")
        #expect(all.last?.value(forHTTPHeaderField: "xr-account-id") == "12345")
        try await cloud.logout()
        #expect(await cloud.email == nil)
        await #expect(throws: CloudError.signInRequired) { try await cloud.voiceLanguages() }
    }

    @Test func serviceErrorsCannotBePresentedAsSuccessOrEchoServerContent() async throws {
        let cloud = RayNeoCloud(
            client: credentials,
            transport: { _ in
                Data(
                    #"{"code":400,"message":"sensitive account details","data":{"domain":"https://xr-api-eu-p.rayneo.com"}}"#
                        .utf8)
            })
        await #expect(throws: CloudError.routeFailed) {
            try await cloud.login(email: "a@example.net", password: "abc")
        }
        #expect(await cloud.email == nil)
    }

    @Test func routingServiceErrorNeverSendsAPasswordOrReportsBadCredentials() async {
        let cloud = RayNeoCloud(client: credentials) { request in
            #expect(request.url?.host == "global-account.rayneo.com")
            return Data(#"{"data":null,"errorCode":"InternalError","message":"Service internal error."}"#.utf8)
        }
        await #expect(throws: CloudError.serviceUnavailable) {
            try await cloud.login(email: "a@example.net", password: "abc")
        }
        #expect(await cloud.email == nil)
    }

    @Test func anInternationalAccountNeverSignsInThroughAMainlandEndpoint() async {
        let cloud = RayNeoCloud(client: credentials) { request in
            #expect(request.url?.host == "global-account.rayneo.com")
            return Data(#"{"data":{"domain":"https://xr-api-p.rayneo.cn"}}"#.utf8)
        }
        do {
            try await cloud.login(email: "a@example.net", password: "abc")
            Issue.record("A mainland route must stop before sign-in.")
        } catch {
            #expect(error.localizedDescription.contains("international RayNeo account"))
        }
        #expect(await cloud.email == nil)
    }

    @Test func aClientHeaderErrorIsNotPresentedAsAnIncorrectPassword() async {
        let cloud = RayNeoCloud(client: credentials) { request in
            if request.url?.path == "/route/account" {
                return Data(#"{"data":{"domain":"https://xr-api-eu-p.rayneo.com"}}"#.utf8)
            }
            return Data(#"{"errorCode":"InvalidParameter","message":"private details","data":null}"#.utf8)
        }
        do {
            try await cloud.login(email: "a@example.net", password: "abc")
            Issue.record("The regional service rejected the request.")
        } catch {
            #expect(!error.localizedDescription.contains("password"))
            #expect(!error.localizedDescription.contains("private details"))
        }
    }

    @Test func aRefreshCannotBringBackASignedOutAccount() async throws {
        let server = Server()
        let cloud = RayNeoCloud(client: credentials, transport: { try await server.respond(to: $0) })
        try await cloud.login(email: "a@example.net", password: "abc")
        let work = Task { try await cloud.voiceLanguages() }
        while await server.calls.count < 3 { await Task.yield() }
        try await cloud.logout()
        await #expect(throws: (any Error).self) { try await work.value }
        #expect(await cloud.email == nil)
        #expect(await server.calls.count == 3)
    }

    @Test func aRejectedRefreshEndsTheSessionWithoutRetryingEveryVoiceRequest() async throws {
        let server = Server()
        let cloud = RayNeoCloud(client: credentials) { request in
            if request.url?.path == "/authapi/token/refresh" { throw CloudError.signInRequired }
            return try await server.respond(to: request)
        }
        try await cloud.login(email: "owner@example.net", password: "fixture")
        await #expect(throws: CloudError.signInRequired) { try await cloud.voiceLanguages() }
        #expect(await cloud.email == nil)
        await #expect(throws: CloudError.signInRequired) {
            try await cloud.prepareVoice(.assistant("en-US"), model: "RayNeo iO", network: nil).request
        }
    }

    @Test func aTemporaryOrUnrecognizedRefreshFailurePreservesTheSession() async throws {
        let server = Server()
        let cloud = RayNeoCloud(client: credentials) { request in
            if request.url?.path == "/authapi/token/refresh" {
                return Data(#"{"errorCode":"InternalError","data":null}"#.utf8)
            }
            return try await server.respond(to: request)
        }
        try await cloud.login(email: "owner@example.net", password: "fixture")
        await #expect(throws: CloudError.serviceUnavailable) { try await cloud.voiceLanguages() }
        #expect(await cloud.email == "owner@example.net")
    }

    private let validLogin = Data(
        #"{"data":{"accountId":"123","token":"old","refreshToken":"rt","expiresIn":900,"rtExpiresIn":3600}}"#
            .utf8)

    @Test func concurrentEarlyTokenRejectionsRenewOnceAndRepeatOnlyTheRead() async throws {
        let server = Server()
        let cloud = RayNeoCloud(client: credentials) { request in
            if request.url?.path == "/identify/login" { return validLogin }
            if request.value(forHTTPHeaderField: "xtcl-access-token") == "old" {
                throw CloudError.signInRequired
            }
            return try await server.respond(to: request)
        }
        try await cloud.login(email: "owner@example.net", password: "fixture")
        async let first = cloud.voiceLanguages()
        async let second = cloud.voiceLanguages()
        let (a, b) = try await (first, second)
        #expect(!a.isEmpty && a == b)
        let requests = await server.calls
        #expect(requests.filter { $0.url?.path == "/authapi/token/refresh" }.count == 1)
        #expect(requests.filter { $0.value(forHTTPHeaderField: "xtcl-access-token") == "fresh" }.count == 2)
    }

    @Test func anIndividualFeatureCannotSignOutAnAccountAfterSuccessfulRenewal() async throws {
        let server = Server()
        let cloud = RayNeoCloud(client: credentials) { request in
            if request.url?.path == "/identify/login" { return validLogin }
            if request.url?.path == "/profileapi/v1/voice-languages/list" {
                throw CloudError.signInRequired
            }
            return try await server.respond(to: request)
        }
        try await cloud.login(email: "owner@example.net", password: "fixture")
        await #expect(throws: CloudError.rejectedRequest) { try await cloud.voiceLanguages() }
        #expect(await cloud.email != nil)
        let request = try await cloud.prepareVoice(.assistant("en-US"), model: "RayNeo iO", network: nil).request
        #expect(request.value(forHTTPHeaderField: "xtcl-access-token") == "fresh")
        let requests = await server.calls
        #expect(requests.filter { $0.url?.path == "/authapi/token/refresh" }.count == 1)
    }

    @Test func theVoicePreferenceIsIndependentOfTheDisplayLanguage() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        try await glasses.receive(15, GlassesSettingsTests().settings.encoded)
        let runtime = glasses.runtime
        await runtime.selectVoice("ja-JP")
        #expect(await runtime.state.account.voice == "ja-JP")
        #expect(await runtime.state.info.language == "en-US")
        #expect(await runtime.state.pendingChange == nil)
        await runtime.selectVoice("invalid")
        #expect(await runtime.state.account.voice == "ja-JP")
        #expect(await runtime.state.issue != nil)
        await runtime.selectVoice(nil)
        #expect(await runtime.state.account.voiceOverride == nil)
    }

    @Test func simultaneousVoiceLanguageRefreshesShareOnlyThePendingRead() async throws {
        let server = Server()
        let cloud = RayNeoCloud(client: credentials, transport: { try await server.respond(to: $0) })
        try await cloud.login(email: "owner@example.net", password: "fixture")
        let runtime = GlassesRuntime(voice: .live(cloud), cloud: cloud)
        await runtime.configureSpeechFixture(history: .temporaryDirectory)
        async let a: Void = runtime.refreshVoiceLanguages()
        async let b: Void = runtime.refreshVoiceLanguages()
        _ = await (a, b)
        #expect(await server.calls.filter { $0.url?.lastPathComponent == "list" }.count == 1)
        await runtime.refreshVoiceLanguages()
        #expect(await server.calls.filter { $0.url?.lastPathComponent == "list" }.count == 2)
        #expect(await runtime.state.account.voice == "ja-JP")
    }
}

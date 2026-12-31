import CryptoKit
import Foundation

actor RayNeoCloud {
    typealias Transport = @Sendable (URLRequest) async throws -> Data

    private let transport: Transport
    private let vault: Keychain?
    private let readAccount: @Sendable () throws -> CloudAccount?
    private var client: CloudClient?
    private var account: CloudAccount?
    private var installation = UUID()
    private var generation = UUID()
    private var signingIn = false
    private var refresh: Task<CloudAccount, Error>?

    var email: String? { account?.email }
    var configured: Bool { client != nil }

    init(vault: Keychain) {
        self.vault = vault
        readAccount = { try vault.read(.account, as: CloudAccount.self) }
        transport = RejectRedirects.fetch
    }

    init(
        client: CloudClient, readAccount: @escaping @Sendable () throws -> CloudAccount? = { nil },
        transport: @escaping Transport
    ) {
        self.client = client
        self.readAccount = readAccount
        self.transport = transport
        vault = nil
    }

    func restore() throws {
        if let vault {
            if let saved = try vault.read(.installation, as: UUID.self) {
                installation = saved
            } else {
                try vault.save(installation, for: .installation)
            }
            client = try CloudClient.bundled()
        }
        guard client != nil, let saved = try readAccount() else { return }
        _ = try APIOrigin(saved.domain)
        try validateRegion(saved.region)
        guard saved.refreshExpiry > .now else {
            try logout()
            return
        }
        account = saved
    }

    private func validateRegion(_ region: String) throws {
        guard (2...3).contains(region.utf8.count), region.allSatisfy({ $0.isASCII && $0.isLetter })
        else { throw CloudError.routeFailed }
    }

    private func signer(region: String) throws -> CloudSigner {
        guard let client else { throw CloudError.notProvisioned }
        try validateRegion(region)
        return CloudSigner(client, deviceID: installation.compact, region: region)
    }

    func login(email input: String, password: String) async throws {
        guard !signingIn else { throw CloudError.busy }
        let email = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty }), !email.contains(where: \.isWhitespace),
            !password.isEmpty
        else { throw CloudError.invalidCredentials }
        signingIn = true
        let id = generation
        defer { signingIn = false }
        let emailFields: [String: Any] = [
            "loginName": email, "bindName": email, "type": 2, "bindType": 2,
            "sendType": 2, "runtimeType": "email",
        ]
        let routeBody = try JSONSerialization.data(withJSONObject: emailFields, options: [.sortedKeys])
        let routeURL = URL(string: "https://global-account.rayneo.com/route/account")!
        guard let country = Locale.current.region?.identifier else { throw CloudError.routeFailed }
        let route = try await transport(signer(region: country).request(url: routeURL, post: routeBody))
        guard id == generation else { throw CloudError.cancelled }
        try Task.checkCancellation()
        let routing = try CloudAccount.response(route, business: false, failure: .routeFailed)
        guard let domain = routing["domain"] as? String else { throw CloudError.routeFailed }
        if domain == "https://xr-api-p.rayneo.cn" || domain == "https://xr-api-p.rayneo.cn/" {
            throw CloudError.unsupportedRegion
        }
        let origin = try APIOrigin(domain)
        // The service requires this legacy digest over HTTPS. Neither representation is persisted.
        let digest = Insecure.MD5.hash(data: Data(password.utf8)).map { String(format: "%02x", $0) }.joined()
        let loginSigner = try signer(region: routing["region"] as? String ?? origin.region)
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var fields = emailFields
        fields["password"] = digest
        fields["deviceId"] = loginSigner.deviceID
        fields["deviceModel"] = "iPhone"
        fields["countryCode"] = (routing["countryCode"] as? String ?? country).uppercased()
        fields["language"] = "en"
        fields["systemVersion"] = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        let body = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        let request = loginSigner.request(url: origin.base.appending(path: "identify/login"), post: body)
        let response = try await transport(request)
        guard id == generation else { throw CloudError.cancelled }
        try Task.checkCancellation()
        let next = try CloudAccount.login(response, email: email, domain: domain, region: loginSigner.region)
        try vault?.save(next, for: .account)
        invalidate()
        account = next
    }

    func logout() throws {
        try vault?.delete(.account)
        invalidate()
        account = nil
    }

    private func invalidate() {
        generation = UUID()
        refresh?.cancel()
        refresh = nil
    }

    private func current(rejectedToken: String? = nil) async throws -> CloudAccount {
        guard let account else { throw CloudError.signInRequired }
        guard account.refreshExpiry > .now else {
            try logout()
            throw CloudError.signInRequired
        }
        if let refresh { return try await refresh.value }
        if account.token != rejectedToken, account.accessExpiry.timeIntervalSinceNow > 60 { return account }
        let url = try APIOrigin(account.domain).base.appending(path: "authapi/token/refresh")
        let body = try JSONSerialization.data(withJSONObject: ["refreshToken": account.refreshToken])
        let request = try signer(region: account.region).request(
            url: url, post: body, token: account.refreshToken, accountID: account.accountID)
        let id = generation
        let task = Task {
            defer { if id == generation { refresh = nil } }
            do {
                let bytes = try await transport(request)
                guard id == generation else { throw CloudError.cancelled }
                let updated = try account.refreshed(bytes)
                try vault?.save(updated, for: .account)
                self.account = updated
                return updated
            } catch CloudError.signInRequired {
                guard id == generation else { throw CloudError.cancelled }
                try logout()
                throw CloudError.signInRequired
            }
        }
        refresh = task
        return try await task.value
    }

    // Only metadata reads and route resolution may be replayed after a 401.
    private func metadata(
        _ url: URL, post: Data? = nil, user: inout CloudAccount, checkJSONUnauthorized: Bool = false
    ) async throws -> Data {
        let id = generation
        for attempt in 0...1 {
            guard id == generation else { throw CloudError.cancelled }
            try Task.checkCancellation()
            let request = try signer(region: user.region).request(
                url: url, post: post, token: user.token, accountID: user.accountID)
            do {
                let bytes = try await transport(request)
                guard id == generation else { throw CloudError.cancelled }
                try Task.checkCancellation()
                // The weather endpoint can report an expired session inside a successful HTTP response.
                if checkJSONUnauthorized, let reply = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                    reply.integer("code") == 401
                {
                    throw CloudError.signInRequired
                }
                return bytes
            } catch CloudError.signInRequired {
                guard id == generation else { throw CloudError.cancelled }
                try Task.checkCancellation()
                if attempt == 0 { user = try await current(rejectedToken: user.token) }
            }
        }
        throw CloudError.rejectedRequest
    }

    func weather(at point: GeoPoint, language: String) async throws -> WeatherForecast {
        let id = generation
        var user = try await current()
        guard id == generation else { throw CloudError.cancelled }
        let location = String(format: "%.6f,%.6f", point.longitude, point.latitude)
        let url = try APIOrigin(user.domain).base.appending(path: "profileapi/weather/getWeatherInfo")
            .appending(queryItems: [
                URLQueryItem(name: "location", value: location), URLQueryItem(name: "lang", value: language),
            ])
        let response = try await metadata(url, user: &user, checkJSONUnauthorized: true)
        let data = try CloudAccount.response(response, business: true, failure: .invalidResponse)
        return try WeatherForecast(data, language: language)
    }

    func voiceLanguages() async throws -> [VoiceLanguage] {
        let id = generation
        var user = try await current()
        guard id == generation else { throw CloudError.cancelled }
        try Task.checkCancellation()
        let url = try APIOrigin(user.domain).base.appending(path: "profileapi/v1/voice-languages/list")
            .appending(queryItems: [URLQueryItem(name: "accountId", value: user.accountID)])
        let response = try await metadata(url, user: &user)
        let data = try CloudAccount.response(response, business: true, failure: .invalidResponse)
        guard let entries = data["languages"] as? [[String: Any]] else { throw CloudError.invalidResponse }
        let list = try JSONDecoder().decode(
            [VoiceLanguage].self, from: JSONSerialization.data(withJSONObject: entries))
        guard Set(list.map(\.id)).count == list.count, list.allSatisfy({ !$0.id.isEmpty }) else {
            throw CloudError.invalidResponse
        }
        return list
    }

    func prepareVoice(_ plan: VoicePlan, model: String, network: String?) async throws -> VoiceEndpoint {
        let id = generation
        var user = try await current()
        guard id == generation else { throw CloudError.cancelled }
        try Task.checkCancellation()
        var origin = try APIOrigin(user.domain)
        let service: VoiceService
        switch plan {
        case .translation(let settings):
            guard settings.valid, let network, !network.isEmpty else { throw CloudError.invalidResponse }
            let catalog = origin.base.appending(path: "translation/config/engine-capabilities")
                .appending(queryItems: [URLQueryItem(name: "modeType", value: settings.serviceMode)])
            let capabilities = try await metadata(catalog, user: &user)
            let body = try JSONSerialization.data(withJSONObject: ["deviceModel": model, "networkType": network])
            let response = try await metadata(
                origin.base.appending(path: "translation/route/resolve"), post: body, user: &user)
            let route = try TranslationRoute(
                capabilities: capabilities, route: response, mode: settings.serviceMode)
            origin = route.origin
            service = .translation(settings, route.engine)
        case .assistant: service = .rayClaw
        case .answers(_, let streaming): service = .answers(streaming: streaming)
        case .lifeLog(_, let task): service = .lifeLog(task)
        case .rewind(_, let task): service = .rewind(task)
        case .recognition: service = .recognition
        }
        let request = try signer(region: user.region).voice(
            origin: origin, accountID: user.accountID, token: user.token, language: plan.language, model: model)
        return VoiceEndpoint(
            request: request, wire: VoiceWire(service: service, language: plan.language, account: user.accountID))
    }
}

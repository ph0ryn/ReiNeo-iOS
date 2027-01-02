import CryptoKit
import Foundation

actor RayNeoCloud {
    typealias Transport = @Sendable (URLRequest) async throws -> Data

    private let transport: Transport
    private let vault: Keychain?
    private let readAccount: @Sendable () throws -> CloudAccount?
    private let client: Result<CloudClient?, Error>
    private var account: CloudAccount?
    private var installation: UUID?
    private var generation = UUID()
    private var signingIn = false
    private var refresh: Task<CloudAccount, Error>?
    private var catalog: (group: UUID, url: URL, vendor: String)?
    private var authorization = UUID()

    var email: String? { account?.email }
    var configured: Bool {
        if case .success(.some) = client { return true }
        return false
    }

    init(vault: Keychain) {
        self.vault = vault
        client = Result { try CloudClient.bundled() }
        readAccount = { try vault.read(.account, as: CloudAccount.self) }
        transport = RejectRedirects.fetch
    }

    init(
        client: CloudClient?, readAccount: @escaping @Sendable () throws -> CloudAccount? = { nil },
        transport: @escaping Transport
    ) {
        self.client = .success(client)
        self.readAccount = readAccount
        self.transport = transport
        vault = nil
    }

    private func installationID() throws -> UUID {
        if let installation { return installation }
        let id: UUID
        if let saved = try vault?.read(.installation, as: UUID.self) {
            id = saved
        } else {
            id = UUID()
            try vault?.save(id, for: .installation)
        }
        installation = id
        return id
    }

    func restore() throws {
        guard try client.get() != nil else { return }
        _ = try installationID()
        guard let saved = try readAccount() else { return }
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
        guard let client = try client.get() else { throw CloudError.notProvisioned }
        try validateRegion(region)
        return try CloudSigner(client, deviceID: installationID().compact, region: region)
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
        catalog = nil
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
        catalog = nil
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
                authorization = UUID()
                catalog = nil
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

    private func metadata(
        _ url: URL, post: Data? = nil, user: inout CloudAccount, checkJSONUnauthorized: Bool = false
    ) async throws -> [String: Any] {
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
                return try CloudAccount.response(
                    bytes, business: true, failure: .invalidResponse, checkJSONUnauthorized: checkJSONUnauthorized)
            } catch CloudError.signInRequired {
                guard id == generation else { throw CloudError.cancelled }
                try Task.checkCancellation()
                if attempt == 0 { user = try await current(rejectedToken: user.token) }
            }
        }
        throw CloudError.rejectedRequest
    }

    func firmwareRelease(for current: StrixVersion) async throws -> FirmwareRelease? {
        let id = generation
        // The public international catalog also supports checks without a user token.
        let origin = try APIOrigin(account?.domain ?? "https://xr-api-eu-p.rayneo.com")
        let request = try signer(region: account?.region ?? origin.region).request(
            url: current.updateURL(at: origin), accountID: account?.accountID)
        let data = try await transport(request)
        try Task.checkCancellation()
        guard id == generation else { throw CloudError.cancelled }
        return try FirmwareRelease.response(data, current: current)
    }

    func firmwareArchive(_ release: FirmwareRelease) async throws -> Data {
        let id = generation
        let request = URLRequest(url: release.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 120)
        let data = try await transport(request)
        try Task.checkCancellation()
        guard id == generation else { throw CloudError.cancelled }
        return data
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
        let data = try await metadata(url, user: &user, checkJSONUnauthorized: true)
        return try WeatherForecast(data, language: language)
    }

    func voiceLanguages() async throws -> [VoiceLanguage] {
        let id = generation
        var user = try await current()
        guard id == generation else { throw CloudError.cancelled }
        try Task.checkCancellation()
        let url = try APIOrigin(user.domain).base.appending(path: "profileapi/v1/voice-languages/list")
            .appending(queryItems: [URLQueryItem(name: "accountId", value: user.accountID)])
        let data = try await metadata(url, user: &user)
        guard let entries = data["languages"] as? [[String: Any]] else { throw CloudError.invalidResponse }
        let list = try JSONDecoder().decode(
            [VoiceLanguage].self, from: JSONSerialization.data(withJSONObject: entries))
        guard Set(list.map(\.id)).count == list.count, list.allSatisfy({ !$0.id.isEmpty }) else {
            throw CloudError.invalidResponse
        }
        return list
    }

    private func translationVendor(
        at url: URL, mode: String, group: UUID?, user: inout CloudAccount
    ) async throws -> String {
        if let group, let catalog, catalog.group == group, catalog.url == url { return catalog.vendor }
        catalog = nil
        let options = try await metadata(url, user: &user)
        let vendor = try TranslationRoute.vendor(options, mode: mode)
        if let group, account?.token == user.token { catalog = (group, url, vendor) }
        return vendor
    }

    func prepareVoice(
        _ plan: VoicePlan, model: String, network: String?, retryGroup: UUID? = nil
    ) async throws -> VoiceEndpoint {
        let id = generation
        var user = try await current()
        guard id == generation else { throw CloudError.cancelled }
        try Task.checkCancellation()
        var origin = try APIOrigin(user.domain)
        let service: VoiceService
        switch plan {
        case .translation(let settings):
            guard settings.valid, let network, !network.isEmpty else { throw CloudError.invalidResponse }
            let mode = settings.serviceMode
            let url = origin.base.appending(path: "translation/config/engine-capabilities")
                .appending(queryItems: [URLQueryItem(name: "modeType", value: mode)])
            do {
                var vendor = try await translationVendor(at: url, mode: mode, group: retryGroup, user: &user)
                let version = authorization
                let body = try JSONSerialization.data(withJSONObject: ["deviceModel": model, "networkType": network])
                let response = try await metadata(
                    origin.base.appending(path: "translation/route/resolve"), post: body, user: &user)
                if version != authorization {
                    vendor = try await translationVendor(at: url, mode: mode, group: retryGroup, user: &user)
                }
                let route = try TranslationRoute(vendor: vendor, resolved: response)
                origin = route.origin
                service = .translation(settings, route.engine)
            } catch {
                if catalog?.group == retryGroup, error as? CloudError != .serviceUnavailable { catalog = nil }
                throw error
            }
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

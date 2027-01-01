import CryptoKit
import Foundation

enum CloudError: LocalizedError, Equatable {
    case invalidClient, untrustedOrigin, invalidCredentials, routeFailed, loginFailed, signInRequired
    case invalidResponse, serviceUnavailable, cancelled, busy, notProvisioned, unsupportedRegion, rejectedRequest

    var errorDescription: String? {
        switch self {
        case .invalidClient: "The RayNeo client configuration is incomplete."
        case .notProvisioned: "This build doesn’t include the RayNeo client configuration."
        case .untrustedOrigin: "The account service returned an unrecognized server."
        case .invalidCredentials: "Enter your email address and password."
        case .routeFailed: "RayNeo couldn’t locate your account region."
        case .unsupportedRegion: "Use an international RayNeo account to sign in."
        case .rejectedRequest: "RayNeo couldn’t process this request."
        case .loginFailed: "RayNeo didn’t accept this sign-in. Check your email and password."
        case .signInRequired: "Sign in to your RayNeo account to continue."
        case .invalidResponse: "RayNeo returned an unexpected response."
        case .serviceUnavailable: "RayNeo is unavailable. Check your connection or try again later."
        case .cancelled: "The account has changed. Try again."
        case .busy: "A sign-in is already in progress."
        }
    }
}

struct APIOrigin: Sendable, Equatable {
    let base: URL
    let region: String

    init(_ domain: String) throws {
        let allowed = [
            "xr-api-eu-p.rayneo.com": "eu", "xr-api-us-p.rayneo.com": "us", "xr-api-sg-p.rayneo.com": "sg",
        ]
        guard let url = URL(string: domain, encodingInvalidCharacters: false),
            let host = url.host, let region = allowed[host],
            domain == "https://" + host || domain == "https://" + host + "/"
        else {
            throw CloudError.untrustedOrigin
        }
        base = url
        self.region = region
    }
}

struct CloudClient: Sendable {
    struct Key: Sendable {
        let appId: String
        let appKey: String
    }
    let account: Key
    let api: Key
    let voice: Key

    static func bundled(in info: [String: Any]? = Bundle.main.infoDictionary) throws -> Self? {
        guard let configuration = info?["RayNeoCloudClient"] else { return nil }
        guard let values = configuration as? [String: String] else { throw CloudError.invalidClient }
        if values.values.allSatisfy(\.isEmpty) { return nil }

        func key(_ service: String) throws -> Key {
            guard let appId = values[service + "AppID"], let appKey = values[service + "AppKey"],
                !appId.isEmpty, !appKey.isEmpty, appId.utf8.allSatisfy({ (33...126).contains($0) })
            else { throw CloudError.invalidClient }
            return Key(appId: appId, appKey: appKey)
        }

        return try Self(account: key("Account"), api: key("API"), voice: key("Voice"))
    }
}

extension UUID {
    var compact: String { uuidString.replacingOccurrences(of: "-", with: "").lowercased() }
}

struct CloudSigner {
    let client: CloudClient
    let deviceID: String
    let region: String
    let timestamp: String
    let nonce: String

    init(_ client: CloudClient, deviceID: String, region: String, now: Date = .now, nonce: UUID = UUID()) {
        self.client = client
        self.deviceID = deviceID
        self.region = region.lowercased()
        timestamp = String(Int64(now.timeIntervalSince1970))
        self.nonce = nonce.compact
    }

    private func digest(_ value: Data) -> String {
        Data(SHA256.hash(data: value)).base64EncodedString()
    }

    private func authorization(
        _ key: CloudClient.Key, route: Bool, method: String,
        path: String, query: String, body: Data
    ) -> String {
        let prefix = route ? "" : "xtcl-"
        let algorithm = route ? "HMAC-SHA256" : "TCL1-HMAC-SHA256"
        let headers = "\(prefix)nonce:\(nonce);\(prefix)timestamp:\(timestamp);"
        let canonical = [method, path, query, headers, digest(body)].joined(separator: "\n")
        let text = [algorithm, timestamp, digest(Data(canonical.utf8))].joined(separator: "\n")
        let signature = HMAC<SHA256>.authenticationCode(
            for: Data(text.utf8), using: SymmetricKey(data: Data(key.appKey.utf8)))
        return
            "\(algorithm) Credential=\(key.appId),SignedHeaders=\(prefix)nonce;\(prefix)timestamp;,Signature=\(Data(signature).base64EncodedString())"
    }

    func request(url: URL, post: Data? = nil, token: String? = nil, accountID: String? = nil) -> URLRequest {
        let method = post == nil ? "GET" : "POST"
        let route = url.host == "global-account.rayneo.com"
        let key = route ? client.account : client.api
        let signature = authorization(
            key, route: route, method: method, path: url.path(percentEncoded: true),
            query: url.query(percentEncoded: true) ?? "", body: post ?? Data())
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        var headers = [
            "env": "ios", "platform": "ios", "locale": "en-US", "region": region,
            "version": version, "app-version": version, "app-build-number": build,
            "device-code": deviceID, "device-id": deviceID, "device_id": deviceID,
            "deviceId": route ? "ios_" + deviceID : deviceID,
            "time-zone": TimeZone.current.identifier, "Content-Type": "application/json",
        ]
        if route {
            headers["requestId"] = UUID().uuidString
            headers["nonce"] = nonce
            headers["timestamp"] = timestamp
            headers["signVersion"] = "1.0"
            headers["appId"] = key.appId
            headers["X-Authorization"] = signature
        } else {
            headers["xtcl-nonce"] = nonce
            headers["xtcl-timestamp"] = timestamp
            headers["xtcl-app"] = key.appId
            headers["xtcl-authorization"] = signature
            headers["xtcl-access-token"] = token
            if let accountID {
                for header in ["xr-account-id", "account_id", "accountId"] { headers[header] = accountID }
            }
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = method
        request.httpBody = post
        request.allHTTPHeaderFields = headers
        return request
    }

    func voice(origin: APIOrigin, accountID: String, token: String, language: String, model: String) throws
        -> URLRequest
    {
        let values: [String: Any] = [
            "user_id": accountID, "language_code": language, "device_id": deviceID,
            "device_model": model, "lat": 0, "lng": 0,
        ]
        let encoded = try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys])
            .base64EncodedString()
        guard let host = origin.base.host, let url = URL(string: "wss://\(host)/voice/v3?param=\(encoded)") else {
            throw CloudError.untrustedOrigin
        }
        var result = request(url: url, token: token, accountID: accountID)
        result.setValue(client.voice.appId, forHTTPHeaderField: "app_id")
        result.setValue(timestamp, forHTTPHeaderField: "timestamp")
        let proof = SHA256.hash(data: Data((client.voice.appKey + timestamp + encoded).utf8))
        result.setValue(proof.map { String(format: "%02x", $0) }.joined(), forHTTPHeaderField: "rn-token")
        return result
    }
}

final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: RejectRedirects(), delegateQueue: nil)
    }()

    static func fetch(_ request: URLRequest) async throws -> Data {
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw CloudError.serviceUnavailable
        }
        guard let http = response as? HTTPURLResponse else { throw CloudError.invalidResponse }
        switch http.statusCode {
        case 200...299: return data
        case 401, 403:
            switch request.url?.path {
            case "/identify/login": throw CloudError.loginFailed
            case "/route/account": throw CloudError.rejectedRequest
            default: throw http.statusCode == 401 ? CloudError.signInRequired : CloudError.rejectedRequest
            }
        case 300...399: throw CloudError.untrustedOrigin
        default: throw CloudError.serviceUnavailable
        }
    }
}

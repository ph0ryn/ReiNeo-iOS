import Foundation

enum ProxyFailure: String, Error, Sendable {
    case invalid = "INVALID_REQUEST"
    case denied = "REQUEST_NOT_ALLOWED"
    case offline = "PHONE_NETWORK_UNAVAILABLE"
    case timeout = "TIMEOUT"
    case connection = "CONNECTION_FAILED"
    case tls = "TLS_FAILED"
    case cancelled = "REQUEST_CANCELLED"
    case tooLarge = "RESPONSE_TOO_LARGE"
    case busy = "TOO_MANY_REQUESTS"
    case duplicate = "DUPLICATE_REQUEST"
    case internalError = "INTERNAL_ERROR"
}

struct ProxyEnvelope: Sendable {
    private struct Details: Decodable {
        let requestId: String
        let url: String?
        let method: String?
        let headers: [String: String]?
        let bodyBase64: String?
        let timeoutMs: Int?
        let maxResponseBytes: Int?
    }

    private static let excluded = Set([
        "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
        "te", "trailer", "transfer-encoding", "upgrade", "host", "content-length",
    ])
    private let version: UInt32
    private let details: Details
    let isCancellation: Bool
    var id: String { details.requestId }
    var limit: Int { min(details.maxResponseBytes ?? 262_144, 49_152) }
    var method: String { details.method?.uppercased() ?? "" }
    var host: String? {
        guard let value = details.url, let url = URL(string: value),
            url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
            url.port == nil || url.port == 443, url.fragment == nil
        else { return nil }
        return url.host?.lowercased()
    }

    init(_ message: Message) throws {
        guard [1, 3].contains(message.type), message.data.isEmpty else { throw ProxyFailure.invalid }
        version = message.version
        isCancellation = message.type == 3
        details = try JSONDecoder().decode(Details.self, from: Data(message.text.utf8))
        guard !id.isEmpty, id.utf8.count <= 256 else { throw ProxyFailure.invalid }
    }

    func request(allowing hosts: Set<String>) throws -> URLRequest {
        guard !isCancellation, let host, hosts.contains(host), let url = details.url.flatMap(URL.init(string:)),
            ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD"].contains(method)
        else { throw ProxyFailure.denied }
        guard limit >= 0, let body = Data(base64Encoded: details.bodyBase64 ?? ""), body.count <= 65536,
            body.isEmpty || (method != "GET" && method != "HEAD")
        else { throw ProxyFailure.invalid }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = Double(min(15000, max(1000, details.timeoutMs ?? 10000))) / 1000
        request.httpShouldHandleCookies = false
        request.httpBody = body.isEmpty ? nil : body
        for (name, value) in details.headers ?? [:] where !Self.excluded.contains(name.lowercased()) {
            guard !name.isEmpty,
                name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }),
                !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { throw ProxyFailure.invalid }
            request.setValue(value, forHTTPHeaderField: name)
        }
        return request
    }

    func result(status: Int, headers: [String: [String]], body: Data) throws -> Message {
        let content = method == "HEAD" || status == 204 ? Data() : body
        guard content.count <= limit else { return try failure(.tooLarge) }
        let safe = headers.filter { !Self.excluded.contains($0.key.lowercased()) }
        let response = try response(status: status, headers: safe, body: content, error: nil)
        return try response.encoded.count <= 65531 ? response : failure(.tooLarge)
    }

    func failure(_ error: ProxyFailure) throws -> Message {
        try response(status: nil, headers: [:], body: Data(), error: error)
    }

    private func response(status: Int?, headers: [String: [String]], body: Data, error: ProxyFailure?) throws
        -> Message
    {
        let json: [String: Any] = [
            "type": "http.response", "requestId": id, "proxySuccess": error == nil,
            "proxyErrorCode": error?.rawValue as Any, "proxyErrorMessage": error?.rawValue as Any,
            "httpStatusCode": status as Any, "headers": headers, "bodyBase64": body.base64EncodedString(),
            "bodySize": body.count,
        ]
        return Message(version: version, type: 2, text: try Message.json(json))
    }
}

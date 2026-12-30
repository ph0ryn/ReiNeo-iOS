import Foundation

public struct VoiceLanguage: Decodable, Identifiable, Sendable, Equatable {
    public let languageCode: String
    public let selected: Bool
    public var id: String { languageCode }
}

struct CloudAccount: Codable, Sendable {
    let email: String
    let accountID: String
    let domain: String
    let token: String
    let refreshToken: String
    let accessExpiry: Date
    let refreshExpiry: Date

    static func response(_ bytes: Data, business: Bool, failure: CloudError) throws -> [String: Any] {
        guard let json = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw CloudError.invalidResponse
        }
        if business {
            guard (json["code"] as? Int) == 0 else { throw failure }
        } else {
            switch json["errorCode"] as? String {
            case "InternalError": throw CloudError.serviceUnavailable
            case "InvalidParameter": throw CloudError.rejectedRequest
            default: break
            }
            for field in ["code", "errorCode"] where json[field] != nil && !(json[field] is NSNull) {
                throw failure
            }
        }
        guard let payload = json["data"] as? [String: Any] else { throw CloudError.invalidResponse }
        return payload
    }

    static func login(_ bytes: Data, email: String, domain: String) throws -> Self {
        let data = try response(bytes, business: false, failure: .loginFailed)
        let profile = data["userInfo"] as? [String: Any] ?? data
        let id = profile["accountId"]
        guard let accountID = id as? String ?? (id as? NSNumber)?.stringValue else {
            throw CloudError.invalidResponse
        }
        return try parse(data, email: email, accountID: accountID, domain: domain, refreshExpiry: nil)
    }

    func refreshed(_ bytes: Data) throws -> Self {
        let data = try Self.response(bytes, business: true, failure: .signInRequired)
        return try Self.parse(
            data, email: email, accountID: accountID, domain: domain, refreshExpiry: refreshExpiry)
    }

    private static func parse(
        _ data: [String: Any], email: String, accountID: String,
        domain: String, refreshExpiry: Date?
    ) throws -> Self {
        let fields = data["tokenData"] as? [String: Any] ?? data["token"] as? [String: Any] ?? data
        guard let access = fields["token"] as? String ?? fields["accessToken"] as? String,
            let refresh = fields["refreshToken"] as? String,
            let seconds = fields["expiresIn"] as? Double, seconds > 0,
            let rt = (fields["rtExpiresIn"] as? Double).map({ Date.now.addingTimeInterval($0) }) ?? refreshExpiry,
            rt > .now,
            [access, refresh, accountID].allSatisfy({
                !$0.isEmpty && $0.utf8.allSatisfy { (33...126).contains($0) }
            })
        else { throw CloudError.invalidResponse }
        return Self(
            email: email, accountID: accountID, domain: domain, token: access, refreshToken: refresh,
            accessExpiry: .now.addingTimeInterval(seconds), refreshExpiry: rt)
    }
}

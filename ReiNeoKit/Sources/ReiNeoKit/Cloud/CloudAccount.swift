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
    let region: String
    let token: String
    let refreshToken: String
    let accessExpiry: Date
    let refreshExpiry: Date

    static func response(
        _ bytes: Data, business: Bool, failure: CloudError, checkJSONUnauthorized: Bool = false
    ) throws -> [String: Any] {
        guard let json = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw CloudError.invalidResponse
        }
        if checkJSONUnauthorized, json.integer("code") == 401 { throw CloudError.signInRequired }
        switch json["errorCode"] as? String {
        case "InternalError": throw CloudError.serviceUnavailable
        case "InvalidParameter": throw CloudError.rejectedRequest
        default: break
        }
        if business {
            guard json.integer("code") == 0, json["errorCode"] == nil || json["errorCode"] is NSNull else {
                throw failure
            }
        } else {
            for field in ["code", "errorCode"] where json[field] != nil && !(json[field] is NSNull) {
                throw failure
            }
        }
        guard let payload = json["data"] as? [String: Any] else { throw CloudError.invalidResponse }
        return payload
    }

    static func login(_ bytes: Data, email: String, domain: String, region: String) throws -> Self {
        let data = try response(bytes, business: false, failure: .loginFailed)
        let profile = data["userInfo"] as? [String: Any] ?? data
        guard let accountID = profile["accountId"] as? String ?? profile.integer("accountId").map(String.init)
        else {
            throw CloudError.invalidResponse
        }
        let service = try APIOrigin(profile["domain"] as? String ?? domain)
        return try parse(
            data, email: email, accountID: accountID, domain: service.base.absoluteString,
            region: region, previous: nil)
    }

    func refreshed(_ bytes: Data) throws -> Self {
        let data = try Self.response(bytes, business: true, failure: .invalidResponse)
        return try Self.parse(
            data, email: email, accountID: accountID, domain: domain, region: region, previous: self)
    }

    private static func parse(
        _ data: [String: Any], email: String, accountID: String,
        domain: String, region: String, previous: Self?
    ) throws -> Self {
        let fields = data["tokenData"] as? [String: Any] ?? data["token"] as? [String: Any] ?? data
        let now = Date.now
        guard let access = fields["token"] as? String ?? fields["accessToken"] as? String,
            let refresh = fields["refreshToken"] as? String ?? previous?.refreshToken,
            let seconds = fields.integer("expiresIn"), seconds > 0,
            [access, refresh, accountID].allSatisfy({
                !$0.isEmpty && $0.utf8.allSatisfy { (33...126).contains($0) }
            })
        else { throw CloudError.invalidResponse }
        let accessExpiry = now.addingTimeInterval(TimeInterval(seconds))
        let refreshExpiry: Date
        if fields["rtExpiresIn"] == nil || fields["rtExpiresIn"] is NSNull {
            refreshExpiry = previous?.refreshExpiry ?? accessExpiry
        } else {
            guard let lifetime = fields.integer("rtExpiresIn"), lifetime > 0 else {
                throw CloudError.invalidResponse
            }
            refreshExpiry = now.addingTimeInterval(TimeInterval(lifetime))
        }
        guard refreshExpiry > now else { throw CloudError.signInRequired }
        return Self(
            email: email, accountID: accountID, domain: domain, region: region, token: access,
            refreshToken: refresh,
            accessExpiry: accessExpiry, refreshExpiry: refreshExpiry)
    }
}

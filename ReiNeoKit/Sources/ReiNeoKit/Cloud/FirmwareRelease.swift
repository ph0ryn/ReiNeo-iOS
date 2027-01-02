import Foundation

struct StrixVersion: Equatable, Sendable {
    let display: String
    let padded: String

    init?(_ raw: String) {
        guard let parts = Self.components(raw), parts.prefix(3).allSatisfy({ $0 < 100 }),
            parts[3] < 10_000, parts.contains(where: { $0 != 0 })
        else { return nil }
        display = parts.map(String.init).joined(separator: ".")
        padded = String(format: "%02d.%02d.%02d.%04d", parts[0], parts[1], parts[2], parts[3])
    }

    static func components(_ raw: String) -> [Int]? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("Strix OS") {
            value.removeFirst("Strix OS".count)
            value = value.trimmingCharacters(in: .whitespaces)
        }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({
            (1...9).contains($0.utf8.count) && $0.utf8.allSatisfy { (48...57).contains($0) }
        }) else { return nil }
        return parts.compactMap { Int($0) }
    }

    init?(versionName: String) {
        guard versionName.utf8.count == 10, versionName.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        let digits = Array(versionName)
        self.init([0..<2, 2..<4, 4..<6, 6..<10].map { String(digits[$0]) }.joined(separator: "."))
    }

    func updateURL(at origin: APIOrigin) -> URL {
        origin.base.appending(path: "xrlauncherhwapi/v1/signApi/gray/upgrade").appending(queryItems: [
            URLQueryItem(name: "appType", value: "RayNeoAI"),
            // RayNeo gates the S3 firmware catalog on the compatible RayNeo AI release.
            URLQueryItem(name: "appVersion", value: "01.01.10.0763"),
            URLQueryItem(name: "deviceType", value: "ios"),
            URLQueryItem(name: "glassesOsVersion", value: padded),
            URLQueryItem(name: "glassesType", value: "S3"),
            URLQueryItem(name: "packageName", value: "strix OS"),
            URLQueryItem(name: "packageType", value: "firmware"),
            URLQueryItem(name: "versionCode", value: padded),
        ])
    }
}

public struct FirmwareRelease: Equatable, Sendable {
    // A confirmation belongs to one check, even if a later check offers the same version.
    let id = UUID()
    let target: StrixVersion
    let url: URL
    let checksum: String
    public var version: String { target.display }
    public let size: Int
    public let notes: String?

    static func response(_ bytes: Data, current: StrixVersion) throws -> Self? {
        guard let json = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
            json.integer("error_code") == 1000, let payload = json["data"]
        else { throw CloudError.invalidResponse }
        if payload is NSNull { return nil }
        guard let data = payload as? [String: Any], let address = data["downloadUrl"] as? String
        else { throw CloudError.invalidResponse }
        if address.isEmpty { return nil }
        guard (data["packageName"] as? String)?.lowercased() == "strix os",
            let name = data["versionName"] as? String, let target = StrixVersion(versionName: name),
            data.integer("versionCode") == Int(name), target.padded > current.padded,
            let size = data.integer("apkSize"), (1...64 * 1024 * 1024).contains(size),
            let digest = data["apkMd5"] as? String, digest.utf8.count == 32,
            digest.allSatisfy({ $0.isASCII && $0.isHexDigit })
        else { throw CloudError.invalidResponse }
        guard let url = URL(string: address, encodingInvalidCharacters: false), url.scheme == "https",
            url.host == "file-tdp-ffalcon-asia-o.api.leiniao.com", url.port == nil,
            url.user == nil, url.password == nil, url.fragment == nil, url.pathExtension.lowercased() == "zip"
        else { throw CloudError.untrustedOrigin }
        return Self(target: target, url: url, checksum: digest.lowercased(), size: size, notes: data["updateDesc"] as? String)
    }
}

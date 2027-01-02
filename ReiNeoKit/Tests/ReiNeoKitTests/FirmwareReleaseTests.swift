import Foundation
import Testing

@testable import ReiNeoKit

enum FirmwareFixture {
    static let url = "https://file-tdp-ffalcon-asia-o.api.leiniao.com/res/test.zip"

    static func response(archive: Data, fields: [String: Any] = [:]) throws -> Data {
        let release: [String: Any] = [
            "packageName": "strix OS", "versionName": "0100090008", "versionCode": 100090008,
            "updateDesc": "Improvements", "apkSize": archive.count, "apkMd5": archive.fileChecksum,
            "downloadUrl": url,
        ]
        return try JSONSerialization.data(withJSONObject: [
            "error_code": 1000, "data": release.merging(fields) { _, new in new },
        ])
    }
}

struct FirmwareReleaseTests {
    @Test func checkUsesTheGlassesVersionAndReturnsANewerSystem() async throws {
        let client = CloudTests().credentials
        let cloud = RayNeoCloud(client: client) { request in
            let url = try #require(request.url)
            #expect(url.host == "xr-api-eu-p.rayneo.com")
            #expect(url.path == "/xrlauncherhwapi/v1/signApi/gray/upgrade")
            #expect(request.httpMethod == "GET")
            #expect(request.value(forHTTPHeaderField: "xtcl-app") == client.api.appId)
            #expect(request.value(forHTTPHeaderField: "xtcl-access-token") == nil)
            let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            #expect(Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value) }) == [
                "appType": "RayNeoAI", "appVersion": "01.01.10.0763", "deviceType": "ios",
                "glassesType": "S3", "glassesOsVersion": "01.00.08.0022", "versionCode": "01.00.08.0022",
                "packageName": "strix OS", "packageType": "firmware",
            ])
            return Data("""
                {"error_code":1000,"data":{"packageName":"Strix OS","versionName":"0100090008",
                "versionCode":100090008,"updateDesc":"Improvements","apkSize":12008782,
                "downloadUrl":"https://file-tdp-ffalcon-asia-o.api.leiniao.com/res/test.zip",
                "apkMd5":"87225bdc1442aa70959d641cdae54ad2"}}
                """.utf8)
        }
        let current = try #require(StrixVersion("Strix OS 1.0.8.22"))
        let update = try #require(try await cloud.firmwareRelease(for: current))
        #expect(update.version == "1.0.9.8")
        #expect(update.size == 12_008_782)
        #expect(update.notes == "Improvements")
    }

    @Test func usesTheAccountRegionWithoutSendingTheUserToken() async throws {
        let account = try CloudAccount.login(
            Data(#"{"data":{"accountId":43,"token":"a","refreshToken":"b","expiresIn":600}}"#.utf8),
            email: "test@example.com", domain: "https://xr-api-sg-p.rayneo.com", region: "us")
        let cloud = RayNeoCloud(client: CloudTests().credentials, readAccount: { account }) { request in
            #expect(request.url?.host == "xr-api-sg-p.rayneo.com")
            #expect(request.value(forHTTPHeaderField: "region") == "us")
            #expect(request.value(forHTTPHeaderField: "accountId") == "43")
            #expect(request.value(forHTTPHeaderField: "xtcl-access-token") == nil)
            return Data(#"{"error_code":1000,"data":null}"#.utf8)
        }
        try await cloud.restore()
        let os = try #require(StrixVersion("1.0.9.8"))
        #expect(try await cloud.firmwareRelease(for: os) == nil)
    }

    @Test func theDistributionServerReceivesOnlyAnUnsignedDownload() async throws {
        let archive = try FirmwareFixture.archive()
        let release = try FirmwareFixture.release(for: archive)
        let cloud = RayNeoCloud(client: CloudTests().credentials) { request in
            #expect(request.url?.absoluteString == FirmwareFixture.url)
            #expect(request.httpMethod == "GET")
            #expect(request.allHTTPHeaderFields?.isEmpty != false)
            return archive
        }
        #expect(try await cloud.firmwareArchive(release) == archive)
    }

    @Test func onlySuccessfulEmptyResultsMeanNoUpdate() throws {
        let os = try #require(StrixVersion("  Strix OS 01.00.09.0008 "))
        #expect(os.display == "1.0.9.8")
        for body in [#"{"error_code":1000,"data":null}"#, #"{"error_code":1000,"data":{"downloadUrl":""}}"#] {
            #expect(try FirmwareRelease.response(Data(body.utf8), current: os) == nil)
        }
        for body in [#"{"error_code":1001,"data":null}"#, #"{"code":0,"data":null}"#,
                     #"{"error_code":1000}"#, #"{"error_code":1000,"data":{}}"#] {
            #expect(throws: CloudError.self) { try FirmwareRelease.response(Data(body.utf8), current: os) }
        }
    }

    @Test func invalidOrNonIncreasingVersionsAndUntrustedPackagesAreRejected() throws {
        let os = try #require(StrixVersion("1.0.8.22"))
        for value in ["0.0.0.0", "1.0.8", "1..8.1", "1.0.100.1", "1.0.8.10000", "Other OS 1.0.9.8"] {
            #expect(StrixVersion(value) == nil)
        }
        let replacements: [[String: Any]] = [
            ["versionName": "100090008"], ["versionCode": 1],
            ["versionName": "0100080022", "versionCode": 100080022],
            ["versionName": "0100070022", "versionCode": 100070022],
            ["packageName": "RayNeoAI"], ["apkMd5": "invalid"], ["apkSize": true], ["apkSize": -1],
            ["downloadUrl": "https://file-tdp-ffalcon-asia-o.api.leiniao.com.example.org/file.zip"],
            ["downloadUrl": "http://file-tdp-ffalcon-asia-o.api.leiniao.com/file.zip"],
            ["downloadUrl": "https://user@file-tdp-ffalcon-asia-o.api.leiniao.com/file.zip"],
        ]
        for fields in replacements {
            let bytes = try FirmwareFixture.response(archive: Data([1]), fields: fields)
            #expect(throws: CloudError.self) { try FirmwareRelease.response(bytes, current: os) }
        }
        let next = try FirmwareFixture.response(archive: Data([1]), fields: [
            "versionName": "0100100002", "versionCode": 100100002,
        ])
        #expect(try FirmwareRelease.response(next, current: os)?.version == "1.0.10.2")
    }
}

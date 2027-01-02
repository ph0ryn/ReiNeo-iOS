import Foundation
import Testing
import zlib

@testable import ReiNeoKit

extension FirmwareFixture {
    static let image = Data("hello".utf8)

    static func manifest(changes: [String: Any] = [:], duplicate: Bool = false) throws -> Data {
        let item: [String: Any] = [
            "Name": "nuttx_ap.bin", "Size": image.count, "Md5": image.fileChecksum.uppercased(),
            "BurnMode": 1, "BurnAddr": "0", "BurnPath": "",
        ]
        let file = item.merging(changes) { _, new in new }
        return try JSONSerialization.data(withJSONObject: duplicate ? [file, file] : [file], options: [.sortedKeys])
    }

    static func archive(_ manifest: Data? = nil, extra: String? = nil, deflated: Bool = true) throws -> Data {
        var entries = [("OtaFileInfo.json", try manifest ?? self.manifest()), ("nuttx_ap.bin", image)]
        if let extra { entries.append((extra, image)) }
        var local = Data()
        var directory = Data()
        for (name, data) in entries {
            let compress = deflated && name == "nuttx_ap.bin"
            // Raw DEFLATE for "hello".
            let bytes = compress ? Data([0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x07, 0]) : data
            var header = Data()
            header.appendLE(UInt16(20))
            header.appendLE(UInt16(0))
            header.appendLE(UInt16(compress ? 8 : 0))
            header.appendLE(UInt32(0))
            header.appendLE(data.withUnsafeBytes { UInt32(crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32(data.count))) })
            header.appendLE(UInt32(bytes.count))
            header.appendLE(UInt32(data.count))
            header.appendLE(UInt16(name.utf8.count))
            header.appendLE(UInt16(0))
            directory.appendLE(UInt32(0x02014b50))
            directory.appendLE(UInt16(20))
            directory.append(header)
            directory.append(Data(count: 10))
            directory.appendLE(UInt32(local.count))
            directory.append(contentsOf: name.utf8)
            local.appendLE(UInt32(0x04034b50))
            local.append(header)
            local.append(contentsOf: name.utf8)
            local.append(bytes)
        }
        var end = Data()
        end.appendLE(UInt32(0x06054b50))
        end.appendLE(UInt32(0))
        end.appendLE(UInt16(entries.count))
        end.appendLE(UInt16(entries.count))
        end.appendLE(UInt32(directory.count))
        end.appendLE(UInt32(local.count))
        end.appendLE(UInt16(0))
        return local + directory + end
    }

    static func release(for bytes: Data) throws -> FirmwareRelease {
        let current = try #require(StrixVersion("1.0.8.22"))
        return try #require(try FirmwareRelease.response(response(archive: bytes), current: current))
    }
}

struct FirmwarePackageTests {
    @Test func checksTheDownloadAndAllManifestEntriesBeforeServingAnything() throws {
        let archive = try FirmwareFixture.archive()
        let release = try FirmwareFixture.release(for: archive)
        var damaged = archive
        damaged[52] ^= 1
        #expect(throws: WireError.checksum) { try FirmwarePackage(damaged, release: release) }
        #expect(throws: WireError.checksum) { try FirmwarePackage(archive.dropLast(), release: release) }

        let invalid = try [
            damaged, Data(archive.dropLast()), FirmwareFixture.archive(Data("[]".utf8)),
            FirmwareFixture.archive(FirmwareFixture.manifest(changes: ["Md5": Data().fileChecksum])),
            FirmwareFixture.archive(FirmwareFixture.manifest(changes: ["Size": 2])),
            FirmwareFixture.archive(FirmwareFixture.manifest(changes: ["Name": "../nuttx_ap.bin"])),
            FirmwareFixture.archive(FirmwareFixture.manifest(duplicate: true), extra: "other.bin"),
            FirmwareFixture.archive(extra: "unlisted.bin"), FirmwareFixture.archive(extra: "nuttx_ap.bin"),
            FirmwareFixture.archive(extra: "../file"),
        ]
        for bad in invalid {
            let offer = try FirmwareFixture.release(for: bad)
            #expect(throws: WireError.self) { try FirmwarePackage(bad, release: offer) }
        }
    }

    @Test func rejectsInvalidCompressionAndUnboundedExpansion() throws {
        let archive = try FirmwareFixture.archive()
        let central = try #require(archive.range(of: Data([0x50, 0x4b, 1, 2]))?.lowerBound)
        for (localOffset, value) in [(6, UInt8(1)), (8, 12), (25, 127)] {
            var invalid = archive
            invalid[localOffset] = value
            invalid[central + 2 + localOffset] = value
            let release = try FirmwareFixture.release(for: invalid)
            #expect(throws: WireError.self) { try FirmwarePackage(invalid, release: release) }
        }
        var invalid = archive
        invalid[central - 7] = 0xff
        let release = try FirmwareFixture.release(for: invalid)
        #expect(throws: WireError.self) { try FirmwarePackage(invalid, release: release) }
    }

    @Test(arguments: [true, false])
    func verifiedPackagePreservesTheManifestAndServesOnlyItsFiles(deflated: Bool) throws {
        let manifest = try FirmwareFixture.manifest()
        let archive = try FirmwareFixture.archive(manifest, deflated: deflated)
        let release = try FirmwareFixture.release(for: archive)
        let package = try FirmwarePackage(archive, release: release)
        #expect(Data(package.manifest.utf8) == manifest)
        #expect(try package.slice(name: "nuttx_ap.bin", start: 1, size: 3) == Data("ell".utf8))
        #expect(try package.slice(name: "nuttx_ap.bin", start: 4, size: 20) == Data("o".utf8))
        for name in ["", "OtaFileInfo.json", "../nuttx_ap.bin", "not-in-manifest"] {
            #expect(throws: WireError.self) { try package.slice(name: name, start: 0, size: 5) }
        }
        for (start, size) in [(0, 0), (-1, 1), (5, 1), (Int.max, 1)] {
            #expect(throws: WireError.self) { try package.slice(name: "nuttx_ap.bin", start: start, size: size) }
        }
    }
}

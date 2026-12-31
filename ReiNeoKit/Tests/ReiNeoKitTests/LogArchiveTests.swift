import Foundation
import Testing

@testable import ReiNeoKit

struct LogArchiveTests {
    @Test func concatenatedFramesFormOneLogAndRespectTheCombinedLimit() throws {
        let stream = try #require(Data(base64Encoded: compressed)) + #require(Data(base64Encoded: stored))
        let expected = Data(String(repeating: text, count: 13).utf8)
        #expect(try LogArchive.decompress(stream, limit: expected.count) == expected)
        #expect(throws: WireError.tooLarge) { try LogArchive.decompress(stream, limit: expected.count - 1) }
        #expect(throws: WireError.self) { try LogArchive.decompress(stream + Data([1, 2, 3]), limit: 4096) }
        let records = try LogArchive.inspect(tar("system_log.lz4", stream), connection: UUID()).records
        #expect(records.first?.text == "system_log.lz4")
        #expect(records.compactMap(\.bytes).reduce(Data(), +) == expected)
    }

    @Test func corruptMemberDoesNotRemoveOtherVerifiedLogs() throws {
        let valid = tar("ap.log", Data("Good\n".utf8))
        let damaged = tar("system_log.lz4", LogArchive.magic + Data([1, 2, 3]))
        let records = try LogArchive.inspect(valid + damaged, connection: UUID()).records
        #expect(records.compactMap(\.bytes) == [Data("Good\n".utf8)])
        #expect(records.last?.kind == .omitted)
    }

    func tar(_ name: String, _ body: Data, prefix: String = "") -> Data {
        var header = Data(count: 512)
        header.replaceSubrange(0..<name.utf8.count, with: name.utf8)
        header.replaceSubrange(124..<135, with: String(format: "%011o", body.count).utf8)
        header[156] = 48
        header.replaceSubrange(257..<262, with: "ustar".utf8)
        header.replaceSubrange(345..<(345 + prefix.utf8.count), with: prefix.utf8)
        header.replaceSubrange(148..<156, with: Data(repeating: 32, count: 8))
        let sum = header.reduce(0) { $0 + Int($1) }
        header.replaceSubrange(148..<156, with: Array(String(format: "%06o", sum).utf8) + [0, 32])
        return header + body + Data(count: (512 - body.count % 512) % 512)
    }

    @Test func preservesCredentialsAndFileNamesWithoutArchivingUnrecognizedEntries() throws {
        let body = Data("First line\nrefreshToken=abcd\nAnother line\n".utf8)
        let archive = tar("access_token.log", body) + tar("firmware.bin", Data([0xfe, 0xff])) + Data(count: 1024)
        let records = try LogArchive.inspect(archive, connection: UUID()).records
        #expect(records.map(\.kind) == [.deviceLog, .omitted])
        #expect(records.compactMap(\.bytes) == [body])
        #expect(records.first?.text == "access_token.log")
        #expect(records.first?.offset == 0)
        #expect(records.first?.size == body.count)
    }

    @Test func preservesRnEventsDictionaryAndBinaryLogsWithEntryNames() throws {
        let dict = Data("{\"event\":\"ANCS_ENABLE_GATE\"}\n".utf8)
        let events = Data([0x0c, 0xf0, 0x97, 0x00, 0x01, 0x02])
        let archive =
            tar("0.json", dict, prefix: "rnevents/dict")
            + tar("rnevents/log/0000000001.rel", events)
            + tar("firmware.bin", Data([0xfe, 0xff]))
            + Data(count: 1024)
        let records = try LogArchive.inspect(archive, connection: UUID()).records
        let kept = records.filter { $0.kind == .deviceLog }
        #expect(kept.map(\.text) == ["rnevents/dict/0.json", "rnevents/log/0000000001.rel"])
        #expect(kept.compactMap(\.bytes) == [dict, events])
        #expect(records.filter { $0.kind == .omitted }.count == 1)
    }

    @Test func longMultilineValuesSurviveChunkBoundariesAndFilesStaySeparate() throws {
        let start = Data("正常\nAuthorization: Bearer\n".utf8)
        let value = Data(repeating: 0x61, count: 32 * 1024)
        let body = start + value + Data("\npassword:\n".utf8)
        let next = Data("ok\n".utf8)
        let file = tar("first.log", body) + tar("next.txt", next)
        let records = try LogArchive.inspect(file, connection: UUID()).records
        try #require(records.count == 3)
        #expect(records.allSatisfy { $0.kind == .deviceLog })
        #expect(records.map(\.text) == ["first.log", "first.log", "next.txt"])
        #expect(records.compactMap(\.bytes).reduce(Data(), +) == body + next)
        #expect(records.map(\.offset) == [0, 32 * 1024, 0])
        #expect(records.map(\.size) == [32 * 1024, body.count - 32 * 1024, next.count])
        #expect(records[0].chunk != nil && records[0].chunk == records[1].chunk)
        #expect(records[1].chunk != records[2].chunk)
    }

    @Test func corruptArchivesProduceNoPartialLog() throws {
        let first = tar("a.log", Data("ok\n".utf8))
        var second = tar("b.log", Data("ok\n".utf8))
        second[0] ^= 1
        #expect(throws: WireError.self) { try LogArchive.inspect(first + second, connection: UUID()) }
        #expect(throws: WireError.self) { try LogArchive.inspect(first.dropLast(512), connection: UUID()) }
    }

    let text = "ReiNeo device diagnostics\n"
    let compressed = "BCJNGGRApyYAAAD/C1JlaU5lbyBkZXZpY2UgZGlhZ25vc3RpY3MKGgD/B1B0aWNzCgAAAAC54F0e"
    let stored = "BCJNGGRApxoAAIBSZWlOZW8gZGV2aWNlIGRpYWdub3N0aWNzCgAAAAA3qaAo"

    @Test func independentAndPlainBlocksDecodeExactly() throws {
        let large = try #require(Data(base64Encoded: compressed))
        let small = try #require(Data(base64Encoded: stored))
        let original = Data(String(repeating: text, count: 12).utf8)
        #expect(try LogArchive.decompress(large, limit: original.count) == original)
        #expect(try LogArchive.decompress(small, limit: 1024) == Data(text.utf8))
        #expect(throws: WireError.tooLarge) { try LogArchive.decompress(large, limit: original.count - 1) }
    }

    @Test func archivesRequireIntactHeadersEndMarksAndContentChecksums() throws {
        let valid = try #require(Data(base64Encoded: compressed))
        for i in [0, 5, 6, 10, 17, valid.count - 1] {
            var copy = valid
            copy[i] ^= 8
            #expect(throws: WireError.self) { try LogArchive.decompress(copy, limit: 1024) }
        }
        #expect(throws: WireError.self) { try LogArchive.decompress(valid.dropLast(8), limit: 1024) }
    }

    @Test func inspectionWithoutSharingCountsChunksAndSkipsRecordCreation() throws {
        let archive = tar("a.log", Data(count: 65537)) + tar("bad.lz4", LogArchive.magic + Data([1]))
        let result = try LogArchive.inspect(archive, connection: nil)
        #expect(result.included == 3)
        #expect(result.excluded == 1)
        #expect(result.records.isEmpty)
    }
}

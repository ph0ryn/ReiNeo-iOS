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
        let records = try LogArchive.inspect(tar("system_log.lz4", stream), connection: UUID())
        #expect(records.compactMap(\.bytes).reduce(Data(), +) == expected)
    }

    @Test func corruptMemberDoesNotRemoveOtherVerifiedLogs() throws {
        let valid = tar("ap.log", Data("Good\n".utf8))
        let damaged = tar("system_log.lz4", LogArchive.magic + Data([1, 2, 3]))
        let records = try LogArchive.inspect(valid + damaged, connection: UUID())
        #expect(records.compactMap(\.bytes) == [Data("Good\n".utf8)])
        #expect(records.last?.kind == .omitted)
    }

    func tar(_ name: String, _ body: Data) -> Data {
        var header = Data(count: 512)
        header.replaceSubrange(0..<name.utf8.count, with: name.utf8)
        header.replaceSubrange(124..<135, with: String(format: "%011o", body.count).utf8)
        header[156] = 48
        header.replaceSubrange(257..<262, with: "ustar".utf8)
        header.replaceSubrange(148..<156, with: Data(repeating: 32, count: 8))
        let sum = header.reduce(0) { $0 + Int($1) }
        header.replaceSubrange(148..<156, with: Array(String(format: "%06o", sum).utf8) + [0, 32])
        return header + body + Data(count: (512 - body.count % 512) % 512)
    }

    @Test func keepsWholeSafeLinesByOffsetWithoutArchivingOpaqueEntries() throws {
        let first = Data("First line\n".utf8)
        let privateData = Data("refreshToken=abcd\n".utf8)
        let second = Data("Another line\n".utf8)
        let ap = tar("ap.log", first + privateData + second)
        let archive = ap + tar("firmware.bin", Data([0xfe, 0xff])) + Data(count: 1024)
        let records = try LogArchive.inspect(archive, connection: UUID())
        let clear = records.filter { $0.kind == .deviceLog }
        #expect(clear.compactMap(\.bytes) == [first, second])
        #expect(clear.compactMap(\.offset) == [0, first.count + privateData.count])
        #expect(records.filter { $0.kind == .omitted }.count == 2)
        #expect(records.allSatisfy { !($0.text ?? "").contains("abcd") })
    }

    @Test(arguments: [
        "access_token=\nnot-for-export\n",
        "  \"refreshToken\":\r\n \t\r\n    \"not-for-export\",\r\n",
        "Authorization: Bearer\n  not-for-export\n",
        "12:34:56 Authorization: Bearer\n  not-for-export\n",
        "12:34:56 Authorization: Basic\n  not-for-export\n",
        "password\n=\nnot-for-export\n",
        "accessToken=secret\n",
        "accessToken=YWJjZA==\n",
        "\"accessTo\\u006ben\":\n\"not-for-export\"\n",
        "sessionKey=\"start\\\"=line\nnot-for-export\"\n",
        "clientSecret=\"part-one\nnot-for-export\"\n",
        "12:34:56 clientSecret=\"part-one\nnot-for-export\"\n",
        "12:34:56 accessToken\nnot-for-export\n",
        "level=info sessionKey='a=b\nnot-for-export'\n",
        "client_secret_v2=\nnot-for-export\n",
        "12:34:56 accessTokenV2=\"part-one\nnot-for-export\"\n",
        "\"credentials\": {\n  \"value\": \"not-for-export\"\n},\n",
        "\"Authorization\":\n[\n  {\"value\": \"not-for-export]\"}\n]\n",
        "-----BEGIN PRIVATE KEY-----\nnot-for-export\nmore-data\n-----END PRIVATE KEY-----\n",
        "link=mgst_not-for-export\n",
    ])
    func credentialContinuationsAreOmittedWithTheirOriginalByteRanges(_ field: String) throws {
        let before = Data("正常\n".utf8)
        let hidden = Data(field.utf8)
        let after = Data("Next event\n".utf8)
        let file = tar("ap.log", before + hidden + after)
        let records = try LogArchive.inspect(file, connection: UUID())
        #expect(records.map(\.kind) == [.deviceLog, .omitted, .deviceLog])
        #expect(records.compactMap(\.bytes) == [before, after])
        #expect(records.compactMap(\.offset) == [0, before.count, before.count + hidden.count])
        #expect(records.compactMap(\.size) == [before.count, hidden.count, after.count])
        #expect(records.allSatisfy { !($0.text ?? "").contains("not-for-export") })
    }

    @Test func anUnfinishedCredentialCannotConsumeAnotherArchiveMember() throws {
        let file = tar("first.log", Data("password:\n".utf8)) + tar("next.log", Data("ok\n".utf8))
        let records = try LogArchive.inspect(file, connection: UUID())
        #expect(records.map(\.kind) == [.omitted, .deviceLog])
        #expect(records.compactMap(\.bytes) == [Data("ok\n".utf8)])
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
}

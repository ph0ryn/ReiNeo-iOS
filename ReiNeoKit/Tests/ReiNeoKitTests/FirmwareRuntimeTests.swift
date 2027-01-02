import Foundation
import Testing

@testable import ReiNeoKit

struct FirmwareRuntimeTests {
    private func connect(
        model: String = "RayNeo iO", archive: Data? = nil, catalog: Data? = nil
    ) async throws -> ConnectedGlasses {
        let zip = try archive ?? FirmwareFixture.archive()
        let response = try catalog ?? FirmwareFixture.response(archive: zip)
        let cloud = RayNeoCloud(client: CloudTests().credentials) { request in
            switch request.url?.path {
            case "/xrlauncherhwapi/v1/signApi/gray/upgrade": return response
            case "/res/test.zip": return zip
            default: throw URLError(.badURL)
            }
        }
        let g = ConnectedGlasses(runtime: GlassesRuntime(voice: .live(cloud), cloud: cloud))
        await g.runtime.setForeground(true)
        try await g.connect()
        try await g.receive(15, Message(type: 4, object: ["generalSettings": ["productModel": model]]).encoded)
        return g
    }

    private func reply(_ g: ConnectedGlasses, _ type: UInt32, _ body: [String: Any] = [:], on link: Link = .ble)
        async throws
    {
        try await g.receive(9, Message(type: type, object: body).encoded, on: link)
    }

    private func offer(_ g: ConnectedGlasses) async throws -> FirmwareRelease {
        await g.runtime.checkFirmwareUpdate()
        #expect(try await g.messages(on: 9).map(\.type) == [1])
        try await reply(g, 1, ["OsVersion": "Strix OS 1.0.8.22"])
        await g.runtime.waitForFirmwareWork()
        let update = await g.runtime.state.firmwareUpdate
        try #require(update.phase == .available)
        #expect(update.currentVersion == "1.0.8.22")
        #expect(try await g.messages(on: 9).isEmpty)
        return try #require(update.release)
    }

    private func download(_ g: ConnectedGlasses) async throws -> FirmwareRelease {
        let release = try await offer(g)
        await g.runtime.installFirmware(release)
        await g.runtime.waitForFirmwareWork()
        #expect(try await g.messages(on: 9).map(\.type) == [1])
        return release
    }

    private func startTransfer(_ g: ConnectedGlasses) async throws {
        let release = try await download(g)
        try await reply(g, 1, ["OsVersion": "Strix OS 1.0.8.22"])
        #expect(try await g.messages(on: 9).map(\.type) == [2])
        try await reply(g, 2, ["BatteryLevel": 50])
        let space = try #require(try await g.messages(on: 9).only)
        #expect(space.type == 3)
        #expect(try space.object().integer("OtaSize") == release.size)
        try await reply(g, 3, ["Result": true])
        #expect(try await g.messages(on: 9).map(\.type) == [11])
        try await reply(g, 11, ["Result": true])
        #expect(try await g.messages(on: 9) == [Message(type: 4, text: #"{"Mode":2}"#)])
    }

    private func prepare(_ g: ConnectedGlasses, manifest: Data? = nil) async throws {
        try await startTransfer(g)
        try await reply(g, 4, ["Result": true])
        try await reply(g, 5)
        let version = try #require(try await g.messages(on: 9).only)
        #expect(version.type == 5)
        #expect(try version.object()["OtaVersion"] as? String == "Strix OS 1.0.9.8")
        try await reply(g, 6, ["OtaVersion": "Strix OS 1.0.9.8"])
        let metadata = try #require(try await g.messages(on: 9).only)
        #expect(metadata.type == 6)
        #expect(Data(metadata.text.utf8) == (try manifest ?? FirmwareFixture.manifest()))
    }

    @Test func checkImmediatelyAfterConnectingWaitsForTheReportedModel() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        _ = try await g.messages(on: 15)
        await g.runtime.checkFirmwareUpdate()
        #expect(try await g.messages(on: 15).contains { $0.type == 4 })
        #expect(await g.runtime.state.firmwareUpdate.busy)
        try await replySettings(g, code: "RayNeoS3")
        #expect(try await g.messages(on: 9) == [Message(type: 1)])
        try await replySettings(g, code: "RayNeoS3")
        #expect(try await g.messages(on: 9).isEmpty)
    }

    @Test func internationalIOReportsRayNeoS3AsItsProductCode() async throws {
        let g = try await connect()
        let settings = ["productModel": "RayNeo iO", "productCode": "RayNeoS3"]
        try await g.receive(15, Message(type: 4, object: ["generalSettings": settings]).encoded)
        await g.runtime.checkFirmwareUpdate()
        #expect(try await g.messages(on: 9) == [Message(type: 1)])
    }

    @Test func onlyCheckAnIdentifiedDeviceAndNeverInstallAnEmptyResponse() async throws {
        let g = try await connect(model: "RayNeo iO+", catalog: Data(#"{"error_code":1000,"data":null}"#.utf8))
        await g.runtime.checkFirmwareUpdate()
        #expect(try await g.messages(on: 9).isEmpty)
        #expect(await g.runtime.state.firmwareUpdate.failed)
        try await replySettings(g, code: "S4")
        await g.runtime.checkFirmwareUpdate()
        #expect(try await g.messages(on: 9).isEmpty)
        try await replySettings(g, code: "S3")
        await g.runtime.checkFirmwareUpdate()
        await g.runtime.checkFirmwareUpdate()
        await g.runtime.readMaintenanceInfo()
        #expect(try await g.messages(on: 9) == [Message(type: 1)])
        try await reply(g, 1, ["OsVersion": "1.0.9.8"])
        await g.runtime.waitForFirmwareWork()
        #expect(await g.runtime.state.firmwareUpdate.phase == .current)
        #expect(await g.runtime.state.firmwareUpdate.release == nil)
        try await reply(g, 5)
        #expect(try await g.messages(on: 9).isEmpty)
    }

    private func replySettings(_ g: ConnectedGlasses, code: String) async throws {
        let settings = ["productModel": "RayNeoS3", "productCode": code]
        try await g.receive(15, Message(type: 4, object: ["generalSettings": settings]).encoded)
    }

    @Test func onlyTheVisibleOfferCanBeConfirmedInTheForeground() async throws {
        let g = try await connect()
        let old = try await offer(g)
        let new = try await offer(g)
        await g.runtime.installFirmware(old)
        await g.runtime.setForeground(false)
        await g.runtime.installFirmware(new)
        #expect(await g.runtime.state.firmwareUpdate.phase == .available)
        #expect(try await g.messages(on: 9).isEmpty)
        await g.runtime.setForeground(true)
        await g.runtime.installFirmware(new)
        await g.runtime.installFirmware(new)
        await g.runtime.checkFirmwareUpdate()
        await g.runtime.waitForFirmwareWork()
        #expect(try await g.messages(on: 9).map(\.type) == [1])
        #expect(await !g.runtime.state.canReconnect)
        #expect(await g.runtime.state.unlinkTarget == nil)
        await g.runtime.reconnect()
        #expect(await g.runtime.state.connection.ready)
    }

    @Test func invalidDownloadStopsBeforeAnyUpdateRequest() async throws {
        let bad = try FirmwareFixture.archive(FirmwareFixture.manifest(changes: ["Size": 1]))
        let g = try await connect(archive: bad)
        let release = try await offer(g)
        await g.runtime.installFirmware(release)
        await g.runtime.waitForFirmwareWork()
        #expect(await g.runtime.state.firmwareUpdate.failed)
        #expect(try await g.messages(on: 9).isEmpty)
        #expect(await g.runtime.state.canReconnect)
    }

    enum Rejection: CaseIterable { case changedOS, lowBattery, insufficientSpace, busy, background, rejected }

    @Test(arguments: Rejection.allCases)
    func eachPreconditionStopsTheUpdate(_ rejection: Rejection) async throws {
        let g = try await connect()
        _ = try await download(g)
        try await reply(g, 1, ["OsVersion": rejection == .changedOS ? "1.0.8.23" : "1.0.8.22"])
        try await reply(g, 2, ["BatteryLevel": rejection == .lowBattery ? 49 : 55])
        try await reply(g, 3, ["Result": rejection != .insufficientSpace])
        if rejection == .background { await g.runtime.setForeground(false) }
        try await reply(g, 11, ["Result": rejection != .busy])
        try await reply(g, 4, ["Result": false])
        try await reply(g, 5)
        try await reply(g, 6, ["OtaVersion": "1.0.9.8"])
        try await reply(g, 7, ["Name": "nuttx_ap.bin", "Start": 0, "Size": 5])
        let expected: [UInt32] = switch rejection {
        case .changedOS: []
        case .lowBattery: [2]
        case .insufficientSpace: [2, 3]
        case .busy, .background: [2, 3, 11]
        case .rejected: [2, 3, 11, 4]
        }
        #expect(try await g.messages(on: 9).map(\.type) == expected)
        #expect(await g.runtime.state.firmwareUpdate.failed)
    }

    @Test func staleOrUnsolicitedProgressAndEarlyRequestsCannotAdvanceTheUpdate() async throws {
        let g = try await connect()
        _ = try await download(g)
        try await reply(g, 4, ["Result": true])
        try await reply(g, 5)
        try await reply(g, 6, ["OtaVersion": "1.0.9.8"])
        try await reply(g, 7, ["Name": "nuttx_ap.bin", "Start": 0, "Size": 5])
        try await reply(g, 8, ["Progress": 100])
        try await reply(g, 9)
        #expect(await g.runtime.state.firmwareUpdate.phase == .confirmingVersion)
        #expect(try await g.messages(on: 9).isEmpty)
        let id = try #require(await g.runtime.firmwareRequestID)
        await g.runtime.expireFirmware(id)
        #expect(await g.runtime.state.firmwareUpdate.failed)
        _ = try await offer(g)
        await g.runtime.expireFirmware(id)
        #expect(await g.runtime.state.firmwareUpdate.phase == .available)
    }

    @Test func transferCountsOnlyUniquePayloadBytesAcrossFilesAndReconnects() async throws {
        let files = ["nuttx_ap.bin", "second.bin"]
        let manifest = try JSONSerialization.data(withJSONObject: files.map {
            ["Name": $0, "Size": FirmwareFixture.image.count, "Md5": FirmwareFixture.image.fileChecksum] as [String: Any]
        })
        let g = try await connect(archive: FirmwareFixture.archive(manifest, extra: files[1]))
        try await prepare(g, manifest: manifest)
        let initial = await g.runtime.state.firmwareUpdate
        #expect(initial.sentBytes == 0)
        #expect(initial.totalBytes == 10)

        try await reply(g, 7, ["Name": files[0], "Start": 3, "Size": 4096])
        #expect(await g.runtime.state.firmwareUpdate.sentBytes == 2)
        try await reply(g, 7, ["Name": files[0], "Start": 1, "Size": 3])
        #expect(await g.runtime.state.firmwareUpdate.sentBytes == 4)
        let next = try await reconnect(g)
        #expect(await next.runtime.state.firmwareUpdate.sentBytes == 4)
        try await reply(next, 7, ["Name": files[0], "Start": 1, "Size": 3])
        #expect(await next.runtime.state.firmwareUpdate.sentBytes == 4)
        try await reply(next, 7, ["Name": files[1], "Start": 0, "Size": 5])
        #expect(await next.runtime.state.firmwareUpdate.sentBytes == 9)
        try await reply(next, 7, ["Name": files[0], "Start": 0, "Size": 1])
        let sent = await next.runtime.state.firmwareUpdate
        #expect(sent.sentBytes == sent.totalBytes)
        #expect(sent.phase == .transferring(nil))
        try await reply(next, 8, ["Progress": 99])
        #expect(await next.runtime.state.firmwareUpdate.phase == .transferring(99))
        #expect(await next.runtime.state.firmwareUpdate.sentBytes == 10)
    }

    @Test func repeatSlicesUseVerifiedMFiThenBLEAndKeepTheRequestedRange() async throws {
        let g = try await connect()
        try await prepare(g)
        await g.runtime.handle(.accessory(g.id, .connected("test")))
        try await g.receive(6, CapabilityPacket.queryBytes, on: .mfi)
        #expect(await g.runtime.state.mfiVerified)
        let request: [String: Any] = ["Name": "nuttx_ap.bin", "Start": 0, "Size": 4]
        try await reply(g, 7, request)
        let fast = try #require(try await g.messages(on: 9, link: .mfi).only)
        #expect(await g.runtime.state.firmwareUpdate.sentBytes == 4)
        #expect(fast == (try Message(type: 7, object: request, data: Data("hell".utf8))))
        await g.runtime.handle(.accessory(g.id, .disconnected))
        try await reply(g, 7, request)
        #expect(try await g.messages(on: 9) == [fast])
        #expect(await g.runtime.state.firmwareUpdate.sentBytes == 4)
        try await reply(g, 8, ["Progress": 54])
        try await reply(g, 8, ["Progress": 15])
        #expect(await g.runtime.state.firmwareUpdate.phase == .transferring(54))
        #expect(await g.runtime.state.firmwareUpdate.sentBytes == 4)
        try await reply(g, 10, ["errcode": -3])
        #expect(await g.runtime.state.firmwareUpdate.phase == .failed("The glasses couldn’t process the update (code -3)."))
        try await reply(g, 7, request)
        try await reply(g, 9)
        #expect(try await g.messages(on: 9).isEmpty)
        #expect(await g.runtime.state.firmwareUpdate.failed)
        _ = try await offer(g)
        #expect(await g.runtime.state.firmwareUpdate.sentBytes == 0)
        #expect(await g.runtime.state.firmwareUpdate.totalBytes == 0)
    }

    @Test(arguments: [true, false])
    func wrongVersionOrUnlistedFileNeverGetsData(wrongVersion: Bool) async throws {
        let g = try await connect()
        try await prepare(g)
        if wrongVersion { try await reply(g, 6, ["OtaVersion": "Strix OS 1.0.8.22"]) }
        try await reply(g, 7, ["Name": wrongVersion ? "nuttx_ap.bin" : "other.bin", "Start": 0, "Size": 5])
        #expect(await g.runtime.state.firmwareUpdate.failed)
        #expect(try await g.messages(on: 9).isEmpty)
    }

    private func reconnect(_ g: ConnectedGlasses) async throws -> ConnectedGlasses {
        await g.runtime.handle(.closed(g.id, "Connection lost"))
        let next = ConnectedGlasses(runtime: g.runtime, peer: g.peer)
        try await next.connect()
        return next
    }

    @Test func transferDisconnectOnlyAllowsFiveSecondsForTheSameTransferToContinue() async throws {
        let g = try await connect()
        try await prepare(g)
        let id = try #require(await g.runtime.firmwareRequestID)
        let start = ContinuousClock.now
        let next = try await reconnect(g)
        let end = try #require(await g.runtime.firmwareDeadline)
        #expect(end >= start + .seconds(5) && end <= .now + .seconds(5))
        #expect(await g.runtime.state.firmwareUpdate.busy)
        try await reply(g, 9)
        try await reply(next, 1, ["OsVersion": "1.0.9.8"])
        #expect(try await next.messages(on: 9).isEmpty)
        #expect(await g.runtime.firmwareDeadline == end)
        await g.runtime.expireFirmware(id)
        #expect(await g.runtime.state.firmwareUpdate.failed)
        try await reply(next, 9)
        let later = try await reconnect(next)
        #expect(try await later.messages(on: 9).isEmpty)
    }

    @Test func transferCanContinueByRequestAfterABriefDisconnect() async throws {
        let g = try await connect()
        try await prepare(g)
        let next = try await reconnect(g)
        #expect(try await next.messages(on: 9).isEmpty)
        try await reply(next, 7, ["Name": "nuttx_ap.bin", "Start": 1, "Size": 2])
        let slice = try #require(try await next.messages(on: 9).only)
        #expect(slice.type == 7 && slice.data == Data("el".utf8))
        let end = try #require(await next.runtime.firmwareDeadline)
        #expect(end > .now + .seconds(110))
        try await reply(next, 9)
        #expect(await next.runtime.state.firmwareUpdate.phase == .installing)
        let after = try await reconnect(next)
        #expect(try await after.messages(on: 9) == [Message(type: 1)])
        try await reply(after, 1, ["OsVersion": "1.0.9.8"])
        #expect(await after.runtime.state.firmwareUpdate.phase == .installed)
    }

    @Test(arguments: [false, true])
    func anInstallNoticeBufferedDuringReauthenticationRequiresAnotherRestart(recovering: Bool) async throws {
        let g = try await connect()
        try await prepare(g)
        if recovering {
            for _ in 0..<3 { try await sendSliceAndAcknowledge(g, late: true) }
            try #require(try await g.messages(on: 9) == [Message(type: 11)])
        }
        await g.runtime.handle(.closed(g.id, "Interrupted"))
        let next = ConnectedGlasses(runtime: g.runtime, peer: g.peer)
        try await next.open()
        try await reply(next, 9)
        #expect(await next.runtime.state.firmwareUpdate.phase == (recovering ? .recovering : .transferring(nil)))
        try await next.authenticate()
        #expect(await next.runtime.state.firmwareUpdate.phase == .installing)
        #expect(try await next.messages(on: 9).isEmpty)
        let restarted = try await reconnect(next)
        #expect(try await restarted.messages(on: 9) == [Message(type: 1)])
        try await reply(restarted, 1, ["OsVersion": "1.0.9.8"])
        #expect(await restarted.runtime.state.firmwareUpdate.phase == .installed)
    }

    @Test func aReconnectDuringRecoveryDiscardsTheFirstIdleReading() async throws {
        let g = try await connect()
        try await startTransfer(g)
        let id = try #require(await g.runtime.firmwareRequestID)
        await g.runtime.expireFirmware(id)
        #expect(try await g.messages(on: 9) == [Message(type: 11)])
        try await reply(g, 11, ["Result": true])
        let next = try await reconnect(g)
        #expect(try await next.messages(on: 9) == [Message(type: 11)])
        try await reply(g, 11, ["Result": true])
        try await reply(next, 11, ["Result": false])
        try await reply(next, 1, ["OsVersion": "1.0.9.8"])
        try await Task.sleep(for: .milliseconds(1200))
        #expect(await g.runtime.state.firmwareUpdate.phase == .recovering)
        #expect(try await next.messages(on: 9).isEmpty)
        await g.runtime.expireFirmware(id)
        #expect(await g.runtime.state.firmwareUpdate.phase == .unconfirmed)
        #expect(await !g.runtime.state.firmwareUpdate.busy)
    }

    @Test func concurrentSliceRequestsKeepTheirOwnDeliveryReceipts() async throws {
        let g = try await connect()
        try await prepare(g)
        var requests: [UInt16] = []
        for _ in 0..<3 {
            try await reply(g, 7, ["Name": "nuttx_ap.bin", "Start": 0, "Size": 5])
            let frame = try #require(try await g.frames(on: 9).only)
            requests.append(frame.number)
        }
        var transport = g
        transport.inputTime = .now + .seconds(6)
        for number in requests {
            let ack = try Frame(number: number, bus: 9, payload: Data(), isAck: true).encode()
            try await transport.input(.bytes(.ble, ack))
        }
        #expect(try await g.messages(on: 9) == [Message(type: 11)])
        #expect(await g.runtime.state.firmwareUpdate.phase == .recovering)
    }

    @Test func anotherPairCannotContinueTheTransferOrVerifyAnInstall() async throws {
        let g = try await connect()
        try await prepare(g)
        await g.runtime.handle(.closed(g.id, "Lost"))
        let different = ConnectedGlasses(runtime: g.runtime)
        try await different.connect()
        try await reply(different, 7, ["Name": "nuttx_ap.bin", "Start": 0, "Size": 5])
        try await reply(different, 9)
        try await reply(different, 1, ["OsVersion": "1.0.9.8"])
        #expect(try await different.messages(on: 9).isEmpty)
        #expect(await g.runtime.state.firmwareUpdate.failed)
    }

    @Test(arguments: ["1.0.9.8", "1.0.8.22"])
    func missingStartResponseRequiresTwoIdleAndTwoStableVersionReports(_ version: String) async throws {
        let g = try await connect()
        try await startTransfer(g)
        let id = try #require(await g.runtime.firmwareRequestID)
        await g.runtime.expireFirmware(id)
        try #require(try await g.messages(on: 9) == [Message(type: 11)])
        try await reply(g, 11, ["Result": true])
        try await reply(g, 11, ["Result": true])
        try await reply(g, 1, ["OsVersion": version])
        #expect(try await g.messages(on: 9).isEmpty)
        try await Task.sleep(for: .milliseconds(1200))
        #expect(try await g.messages(on: 9) == [Message(type: 11)])
        try await reply(g, 11, ["Result": true])
        #expect(try await g.messages(on: 9) == [Message(type: 1)])
        try await reply(g, 1, ["OsVersion": version])
        try await reply(g, 1, ["OsVersion": version])
        #expect(try await g.messages(on: 9).isEmpty)
        try await Task.sleep(for: .milliseconds(1200))
        #expect(try await g.messages(on: 9) == [Message(type: 1)])
        try await reply(g, 1, ["OsVersion": "Strix OS " + version])
        if version == "1.0.9.8" {
            #expect(await g.runtime.state.firmwareUpdate.phase == .verifying)
            #expect(try await g.messages(on: 9) == [Message(type: 1)])
            try await reply(g, 1, ["OsVersion": version])
            #expect(await g.runtime.state.firmwareUpdate.phase == .installed)
        } else {
            #expect(await g.runtime.state.firmwareUpdate.failed)
            #expect(try await g.messages(on: 9).isEmpty)
        }
    }

    private func sendSliceAndAcknowledge(_ g: ConnectedGlasses, late: Bool) async throws {
        try await reply(g, 7, ["Name": "nuttx_ap.bin", "Start": 0, "Size": 5])
        let slice = try #require(try await g.frames(on: 9).only)
        var transport = g
        if late { transport.inputTime = .now + .seconds(6) }
        try await transport.input(.bytes(.ble, Frame(number: slice.number, bus: 9, payload: Data(), isAck: true).encode()))
    }

    @Test func onlyConsecutiveUnconfirmedSlicesStartRecoveryAndLateInstallStopsIt() async throws {
        let g = try await connect()
        try await prepare(g)
        for attempt in 1...6 {
            try await sendSliceAndAcknowledge(g, late: attempt != 3)
            #expect(try await g.messages(on: 9).map(\.type) == (attempt == 6 ? [11] : []))
        }
        try await reply(g, 11, ["Result": true])
        try await reply(g, 9)
        try await Task.sleep(for: .milliseconds(1200))
        #expect(try await g.messages(on: 9).isEmpty)
        #expect(await g.runtime.state.firmwareUpdate.phase == .installing)
        let next = try await reconnect(g)
        #expect(try await next.messages(on: 9) == [Message(type: 1)])
        try await reply(next, 1, ["OsVersion": "1.0.9.8"])
        #expect(await g.runtime.state.firmwareUpdate.phase == .installed)
    }

    @Test(arguments: ["Strix OS 1.0.9.8", "01.00.08.0022"])
    func versionMismatchRequiresAFreshSecondObservation(_ second: String) async throws {
        let g = try await connect()
        try await prepare(g)
        let start = ContinuousClock.now
        try await reply(g, 9)
        let end = try #require(await g.runtime.firmwareDeadline)
        #expect(end >= start + .seconds(300) && end <= .now + .seconds(300))
        let next = try await reconnect(g)
        #expect(try await next.messages(on: 9) == [Message(type: 1)])
        try await reply(next, 1, ["OsVersion": "1.0.8.22"])
        try await reply(next, 1, ["OsVersion": "1.0.8.22"])
        try await reply(next, 1, ["OsVersion": "1.0.9.8"])
        try await reply(next, 7, ["Name": "nuttx_ap.bin", "Start": 1, "Size": 1])
        #expect(try await next.messages(on: 9).isEmpty)
        try #require(await next.runtime.state.firmwareUpdate.phase == .verifying)
        #expect(await next.runtime.firmwareDeadline == end)
        try await Task.sleep(for: .milliseconds(3200))
        #expect(try await next.messages(on: 9) == [Message(type: 1)])
        try await reply(next, 1, ["OsVersion": second])
        let result = await next.runtime.state.firmwareUpdate
        if second == "Strix OS 1.0.9.8" {
            #expect(result.phase == .installed)
        } else {
            #expect(result.failed)
        }
        let later = try await reconnect(next)
        #expect(try await later.messages(on: 9).isEmpty)
    }

    @Test func normalUpdateRequiresAnOfferAndARebootWithTheExpectedVersion() async throws {
        let g = try await connect()
        try await prepare(g)
        try await reply(g, 7, ["Name": "nuttx_ap.bin", "Start": 3, "Size": 4096])
        let frame = try #require(try await g.frames(on: 9).only)
        let slice = try Message(decoding: frame.payload)
        #expect(slice.type == 7 && slice.data == Data("lo".utf8))
        #expect(try slice.object().integer("Size") == 4096)
        try await g.input(.bytes(.ble, Frame(number: frame.number, bus: 9, payload: Data(), isAck: true).encode()))
        try await reply(g, 8, ["Progress": 100])
        #expect(await g.runtime.state.firmwareUpdate.phase == .transferring(100))
        try await reply(g, 9)
        try await reply(g, 1, ["OsVersion": "Strix OS 1.0.9.8"])
        #expect(await g.runtime.state.firmwareUpdate.phase == .installing)
        await g.runtime.handle(.closed(g.id, "Restarting"))
        let next = ConnectedGlasses(runtime: g.runtime, peer: g.peer)
        try await next.connect()
        #expect(try await next.messages(on: 9).map(\.type) == [1])
        #expect(await g.runtime.state.firmwareUpdate.phase == .verifying)
        try await reply(next, 1, ["OsVersion": "1.0.9.8"])
        #expect(await g.runtime.state.firmwareUpdate.phase == .installed)
        #expect(await g.runtime.state.firmwareUpdate.currentVersion == "1.0.9.8")
    }

    @Test func relaunchAfterInstallNotificationOnlyChecksTheOriginalPairOnce() async throws {
        let g = try await connect()
        try await prepare(g)
        try await reply(g, 9)
        let end = try #require(await g.runtime.firmwareDeadline)
        await g.runtime.handle(.closed(g.id, "Restarting"))

        let unrelated = ConnectedGlasses()
        try await unrelated.connect()
        #expect(try await unrelated.messages(on: 9).isEmpty)
        let restored = ConnectedGlasses(peer: g.peer)
        try await restored.connect()
        let restoredEnd = try #require(await restored.runtime.firmwareDeadline)
        #expect(abs((end - restoredEnd).components.seconds) < 1)
        #expect(try await restored.messages(on: 9).map(\.type) == [1])
        try await reply(restored, 5)
        try await reply(restored, 6, ["OtaVersion": "1.0.9.8"])
        try await reply(restored, 7, ["Name": "nuttx_ap.bin", "Start": 0, "Size": 1])
        #expect(try await restored.messages(on: 9).isEmpty)
        try await reply(restored, 1, ["OsVersion": "Strix OS 1.0.9.8"])
        #expect(await restored.runtime.state.firmwareUpdate.phase == .installed)

        let later = ConnectedGlasses(peer: g.peer)
        try await later.connect()
        #expect(try await later.messages(on: 9).isEmpty)
    }

    @Test(arguments: [false, true])
    func verificationDeadlineDistinguishesNoReplyFromNoReconnect(reconnected: Bool) async throws {
        let g = try await connect()
        try await prepare(g)
        try await reply(g, 9)
        let id = try #require(await g.runtime.firmwareRequestID)
        await g.runtime.handle(.closed(g.id, "Restarting"))
        if reconnected {
            let next = ConnectedGlasses(runtime: g.runtime, peer: g.peer)
            try await next.connect()
            try #require(try await next.messages(on: 9) == [Message(type: 1)])
        }
        await g.runtime.expireFirmware(id)
        let result = await g.runtime.state.firmwareUpdate
        #expect(reconnected ? result.phase == .unconfirmed : result.failed)
        #expect(!result.busy)
        #expect(UserDefaults.standard.object(forKey: FirmwareJob.verificationKey(g.peer.id)) == nil)
    }

    @Test func expiredVerificationDoesNotRestartItsFiveMinuteWindow() async throws {
        let g = ConnectedGlasses()
        let key = FirmwareJob.verificationKey(g.peer.id)
        UserDefaults.standard.set(["version": "1.0.9.8", "deadline": Date.distantPast], forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        try await g.connect()
        #expect(try await g.messages(on: 9).isEmpty)
        try await reply(g, 1, ["OsVersion": "1.0.9.8"])
        #expect(await g.runtime.state.firmwareUpdate.failed)
        #expect(UserDefaults.standard.object(forKey: key) == nil)
    }

    @Test func versionOnlyRecordCanBeVerifiedOnceWithoutResendingFiles() async throws {
        let g = ConnectedGlasses()
        let key = FirmwareJob.verificationKey(g.peer.id)
        UserDefaults.standard.set("1.0.9.8", forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        try await g.connect()
        #expect(try await g.messages(on: 9) == [Message(type: 1)])
        #expect(UserDefaults.standard.dictionary(forKey: key)?["deadline"] is Date)
        try await reply(g, 1, ["OsVersion": "Strix OS 1.0.9.8"])
        #expect(await g.runtime.state.firmwareUpdate.phase == .installed)
        #expect(UserDefaults.standard.object(forKey: key) == nil)
    }

    @Test func reportedOSVersionDeterminesTheResultEvenWhileTheGlassesAreValidating() async throws {
        let g = try await connect()
        try await prepare(g)
        try await reply(g, 9)
        await g.runtime.handle(.closed(g.id, "Restarting"))
        let next = ConnectedGlasses(runtime: g.runtime, peer: g.peer)
        try await next.connect()
        try await reply(next, 1, ["OsVersion": "1.0.9.8", "OtaValidationConfirmed": false])
        #expect(await g.runtime.state.firmwareUpdate.phase == .installed)
        #expect(await g.runtime.state.firmwareUpdate.currentVersion == "1.0.9.8")
    }

    @Test func versionReadsIgnoreAdditionalValidationFieldsAndOfferTheCanonicalOSName() async throws {
        let g = try await connect()
        await g.runtime.checkFirmwareUpdate()
        _ = try await g.messages(on: 9)
        try await reply(g, 1, ["OsVersion": "1.0.8.22", "OtaValidationConfirmed": false])
        await g.runtime.waitForFirmwareWork()
        let release = try #require(await g.runtime.state.firmwareUpdate.release)
        await g.runtime.installFirmware(release)
        await g.runtime.waitForFirmwareWork()
        try await reply(g, 1, ["OsVersion": "1.0.8.22", "OtaValidationConfirmed": "pending"])
        try await reply(g, 2, ["BatteryLevel": 80])
        try await reply(g, 3, ["Result": true])
        try await reply(g, 11, ["Result": true])
        try await reply(g, 4, ["Result": true])
        try await reply(g, 5)
        let version = try #require(try await g.messages(on: 9).last)
        #expect(version.type == 5)
        #expect(try version.object()["OtaVersion"] as? String == "Strix OS 1.0.9.8")
    }

    @Test func repeatedReconnectsOnlyAcceptANewReportFromTheCurrentConnection() async throws {
        let g = try await connect()
        try await prepare(g)
        try await reply(g, 9)
        await g.runtime.handle(.closed(g.id, "Restarting"))
        let first = ConnectedGlasses(runtime: g.runtime, peer: g.peer)
        try await first.connect()
        #expect(try await first.messages(on: 9) == [Message(type: 1)])
        #expect(await g.runtime.state.firmwareUpdate.currentVersion == nil)
        let stale = ContinuousClock.now
        await g.runtime.handle(.closed(first.id, "Restarting again"))
        var second = ConnectedGlasses(runtime: g.runtime, peer: g.peer)
        try await second.connect()
        #expect(try await second.messages(on: 9) == [Message(type: 1)])
        try await reply(first, 1, ["OsVersion": "1.0.9.8"])
        second.inputTime = stale
        try await reply(second, 1, ["OsVersion": "1.0.9.8"])
        #expect(await g.runtime.state.firmwareUpdate.phase == .verifying)
        second.inputTime = nil
        try await reply(second, 1, ["OsVersion": "1.0.9.8", "OtaValidationConfirmed": true])
        #expect(await g.runtime.state.firmwareUpdate.phase == .installed)
    }
}

private extension GlassesRuntime {
    func waitForFirmwareWork() async { await firmwareJob?.work?.value }
    var firmwareRequestID: UUID? { firmwareJob?.id }
    var firmwareDeadline: ContinuousClock.Instant? { firmwareJob?.timeout.end }
}

private extension FirmwareUpdate {
    var failed: Bool {
        if case .failed = phase { return true }
        return false
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}

import Foundation
import Testing

@testable import ReiNeoKit

struct MaintenanceTests {
    @Test func versionPowerAndIdleAreReadOnlyAndUseTheNativeKeyCasing() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        let runtime = glasses.runtime
        let version = try Message(type: 1, object: ["OsVersion": "1.0.8.22"])
        try await glasses.receive(9, version.encoded)
        #expect(await runtime.state.maintenance.version == nil)
        await runtime.readMaintenanceInfo()
        try await glasses.receive(9, version.encoded)
        try await glasses.receive(9, Message(type: 2, object: ["BatteryLevel": 91]).encoded)
        try await glasses.receive(9, Message(type: 11, object: ["Result": true]).encoded)
        let state = await runtime.state.maintenance
        #expect(state.version == "1.0.8.22" && state.battery == 91 && state.idle == true)
        #expect(!state.checking)
        await runtime.handle(.closed(glasses.id, "Lost connection"))
        #expect(await runtime.state.maintenance.version == nil)
    }

    @Test func updateSlicesUseTheExactFileNameAndNeverReadPastTheBuffer() throws {
        let body = try Message(type: 7, object: ["Name": "image", "Start": 2, "Size": 10])
        let event = try FirmwareEvent(body)
        #expect(event == .slice("image", 2, 10))
        let files = ["image": Data([0, 1, 2, 3, 4])]
        let reply = try event.reply(files: files)
        #expect(reply.data == Data([2, 3, 4]))
        #expect(try reply.object()["Size"] as? Int == 10)
        #expect(throws: WireError.self) { try FirmwareEvent.slice("../image", 1, 2).reply(files: files) }
        #expect(throws: WireError.self) { try FirmwareEvent.slice("image", 5, 1).reply(files: files) }
        #expect(throws: WireError.self) { try FirmwareEvent.slice("image", 0, 0).reply(files: files) }
        #expect(try FirmwareEvent(Message(type: 9)) == .installing)
        #expect(try FirmwareEvent(Message(type: 10, object: ["errcode": -3])) == .failed("-3"))
    }
}

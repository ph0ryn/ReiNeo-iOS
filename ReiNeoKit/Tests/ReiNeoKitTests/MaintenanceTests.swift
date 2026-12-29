import Foundation
import Testing

@testable import ReiNeoKit

struct MaintenanceTests {
    @Test func requestHardwareOnlyOnceAfterACompatibleSystemReport() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.readMaintenanceInfo()
        #expect(try await !g.messages(on: 15).contains { $0.type == 97 })
        let os = try Message(type: 1, object: ["OsVersion": "Strix OS 1.0.10.4 "])
        try await g.receive(9, os.encoded)
        try await g.receive(9, os.encoded)
        let queries = try await g.frames(on: 15).map(\.payload)
        #expect(queries == [Data([8, 1, 16, 97, 26, 2, 123, 125])])
    }

    @Test(arguments: ["Strix OS 1.0.7.99", "1.0.8", "1.0.8.4 beta", "1.0..8.0", "other OS 1.2.3.4"])
    func noHardwareProbeAfterOldOrUnrecognizedVersions(_ version: String) async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.readMaintenanceInfo()
        try await g.receive(9, Message(type: 1, object: ["OsVersion": version]).encoded)
        #expect(try await !g.messages(on: 15).contains { $0.type == 97 })
        #expect(await g.runtime.state.maintenance.version == version)
    }

    @Test func hardwareBelongsToThisReadAndDoesNotReplaceAppCapabilities() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.handle(.accessory(g.id, .connected("test")))
        let capabilities = ["small.launcher.main": "1.0.2.0"]
        try await g.receive(6, CapabilityPacket.response("OK", capabilities).encoded())
        let status = try Message(
            type: 98,
            object: [
                "fw_version": " 1.0.8.0 ", "hw_model": " Glasses ",
                "display_info": [
                    "resolution": ["width_px": 480, "height_px": 360], "density_dpi": 100, "color_mode": 3,
                ] as [String: Any],
                "features": ["display": true, "camera": false, "audio_tx": true, "image_chunk_buffer": 0]
                    as [String: Any],
            ])
        await g.runtime.readMaintenanceInfo()
        try await g.receive(15, status.encoded)
        #expect(await g.runtime.state.maintenance.hardware == .idle)
        try await g.receive(9, Message(type: 1, object: ["OsVersion": "1.0.8.0"]).encoded)
        let malformed = try Message(type: 98, object: ["fw_version": "1.0.8.0", "hw_model": ""])
        try await g.receive(15, malformed.encoded, on: .mfi)
        #expect(await g.runtime.state.maintenance.hardware == .querying)
        #expect(await !g.runtime.state.mfiVerified)
        try await g.receive(15, status.encoded, on: .mfi)
        let state = await g.runtime.state
        guard case .reported(let profile) = state.maintenance.hardware else {
            Issue.record("No profile after receiving a valid report")
            return
        }
        #expect(state.mfiVerified)
        #expect(state.info.capabilities == capabilities)
        #expect(profile.model == "Glasses" && profile.firmware == "1.0.8.0")
        #expect(profile.width == 480 && profile.height == 360)
        #expect(profile.density == 100 && profile.colorMode == 3)
        #expect(profile.imageBuffer == 0)
        #expect(profile.features == [.display: true, .camera: false, .audioTX: true])
        try await g.receive(15, Message(type: 98, object: ["fw_version": "new", "hw_model": "other"]).encoded)
        #expect(await g.runtime.state.maintenance.hardware == state.maintenance.hardware)
        await g.runtime.handle(.closed(g.id, "Ended"))
        #expect(await g.runtime.state.maintenance.hardware == .idle)
    }

    @Test func hardwareReportsRespectTypesAndOptionalFields() throws {
        let basic = ["fw_version": "1.0.8.22", "hw_model": "Glasses"]
        let message = try Message(type: 98, object: basic)
        let profile = try HardwareProfile(message)
        #expect(profile.width == nil && profile.features.isEmpty)
        var withBytes = message
        withBytes.data = Data([0])
        #expect(throws: WireError.self) { try HardwareProfile(withBytes) }
        var unknown = message
        unknown.version = 0
        #expect(throws: WireError.self) { try HardwareProfile(unknown) }
        let invalid: [[String: Any]] = [
            ["display_info": NSNull()], ["display_info": ["density_dpi": 0]],
            ["display_info": ["resolution": ["width_px": true]]],
            ["display_info": ["resolution": ["height_px": -1]]],
            ["features": ["audio_tx": 1]], ["features": ["camera": "true"]],
            ["features": ["image_chunk_buffer": -1]], ["features": ["shadow": []]],
        ]
        for extra in invalid {
            let invalid = try Message(type: 98, object: extra.merging(basic) { old, _ in old })
            #expect(throws: WireError.self) { try HardwareProfile(invalid) }
        }
    }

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

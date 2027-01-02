import Foundation
import Testing

@testable import ReiNeoKit

struct MaintenanceTests {
    private func glassesWithStatus() async throws -> ConnectedGlasses {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.readMaintenanceInfo()
        try await g.receive(9, Message(type: 1, object: ["OsVersion": "1.0.8.0"]).encoded)
        try await g.receive(9, Message(type: 2, object: ["BatteryLevel": 91]).encoded)
        try await g.receive(9, Message(type: 11, object: ["Result": true]).encoded)
        try await g.receive(15, Message(type: 98, object: ["fw_version": "1.0.8.0", "hw_model": "A"]).encoded)
        return g
    }

    @Test func rereadKeepsValuesButRequiresFreshReplies() async throws {
        let g = try await glassesWithStatus()
        let first = await g.runtime.state.maintenance
        await g.runtime.refresh()
        #expect(await g.runtime.state.maintenance == first)
        #expect(try await g.messages(on: 9).map(\.type) == [1, 2, 11])

        await g.runtime.readMaintenanceInfo()
        await g.runtime.readMaintenanceInfo()
        #expect(try await g.messages(on: 9).map(\.type) == [1, 2, 11])
        let reading = await g.runtime.state.maintenance
        #expect(reading.checking && reading.version == "1.0.8.0" && reading.battery == 91 && reading.idle == true)
        #expect(reading.hardware == first.hardware)
        try await g.receive(9, Message(type: 2, object: ["BatteryLevel": 75]).encoded)
        #expect(await g.runtime.state.maintenance.checking)
        let version = try Message(type: 1, object: ["OsVersion": "1.0.9.0"])
        try await g.receive(9, version.encoded)
        try await g.receive(9, version.encoded)
        #expect(try await g.messages(on: 15).map(\.type) == [97])
        #expect(await g.runtime.state.maintenance.checking)
        try await g.receive(9, Message(type: 11, object: ["Result": false]).encoded)
        let updated = await g.runtime.state.maintenance
        #expect(updated.version == "1.0.9.0" && updated.battery == 75 && updated.idle == false)
        #expect(!updated.checking && updated.hardware == .querying)
        #expect(updated.busy && updated.profile?.model == "A")
        await g.runtime.refresh()
        #expect(await g.runtime.state.maintenance == updated)
        await g.runtime.readMaintenanceInfo()
        #expect(try await g.messages(on: 9).isEmpty)
        let hardware = try Message(type: 98, object: ["fw_version": "1.0.9.0", "hw_model": "B"])
        try await g.receive(15, hardware.encoded)
        #expect(try await g.runtime.state.maintenance.hardware == .reported(HardwareProfile(hardware)))
        #expect(await !g.runtime.state.maintenance.busy)
    }

    @Test func incompatibleRereadDropsPreviousProfileWithoutProbing() async throws {
        let g = try await glassesWithStatus()
        _ = try await g.messages(on: 15)
        await g.runtime.readMaintenanceInfo()
        try await g.receive(9, Message(type: 1, object: ["OsVersion": "1.0.7.0"]).encoded)
        #expect(try await !g.messages(on: 15).contains { $0.type == 97 })
        let info = await g.runtime.state.maintenance
        #expect(info.version == "1.0.7.0" && info.hardware == .idle && info.profile == nil)
    }

    @Test func rereadExpiresOnlyMissingValuesAndAllowsRetry() async throws {
        let g = try await glassesWithStatus()
        await g.runtime.readMaintenanceInfo()
        try await g.receive(9, Message(type: 2, object: ["BatteryLevel": 78]).encoded)
        await g.runtime.expireMaintenance(g.id)
        let partial = await g.runtime.state.maintenance
        #expect(partial.timedOut && !partial.busy)
        #expect(partial.version == nil && partial.battery == 78 && partial.idle == nil)
        #expect(partial.profile == nil && partial.hardware == .idle)

        await g.runtime.readMaintenanceInfo()
        #expect(await !g.runtime.state.maintenance.timedOut)
        try await g.receive(9, Message(type: 1, object: ["OsVersion": "1.0.8.0"]).encoded)
        try await g.receive(9, Message(type: 11, object: ["Result": true]).encoded)
        await g.runtime.expireMaintenance(g.id)
        let late = await g.runtime.state.maintenance
        #expect(late.timedOut && late.battery == nil && late.busy)
        #expect(late.hardware == .querying)
        await g.runtime.expireHardware(g.id)
        #expect(await !g.runtime.state.maintenance.busy)
        #expect(await g.runtime.state.maintenance.hardware == .unreported)
    }

    @Test func hardwareTimeoutDiscardsPreviousProfileAndIgnoresLateReplies() async throws {
        let g = try await glassesWithStatus()
        await g.runtime.readMaintenanceInfo()
        try await g.receive(9, Message(type: 1, object: ["OsVersion": "1.0.8.0"]).encoded)
        await g.runtime.expireHardware(g.id)
        try await g.receive(15, Message(type: 98, object: ["fw_version": "1.0.8.0", "hw_model": "B"]).encoded)
        let expired = await g.runtime.state.maintenance
        #expect(expired.checking && expired.hardware == .unreported && expired.profile == nil)
        await g.runtime.handle(.closed(g.id, "Ended"))
        #expect(await g.runtime.state.maintenance == MaintenanceInfo())
    }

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

    @Test func malformedFirmwareMessagesCannotVerifyMFiEvenWithoutAPendingRead() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.handle(.accessory(g.id, .connected("test")))
        let invalid = try [
            Message(version: 0, type: 5), Message(type: 9, data: Data([0])),
            Message(type: 1), Message(type: 2, object: ["BatteryLevel": false]), Message(type: 11),
            Message(type: 3, object: ["Result": 2]), Message(type: 4),
            Message(type: 5, text: "invalid"), Message(type: 6, object: ["OtaVersion": 1]),
            Message(type: 7, object: ["Name": "image", "Start": -1, "Size": 1]),
            Message(type: 7, object: ["Name": "image", "Start": 0, "Size": 0]),
            Message(type: 8, object: ["Progress": 101]), Message(type: 8, object: ["Progress": true]),
            Message(type: 9, text: "invalid"), Message(type: 10, text: "[]"), Message(type: 12),
        ]
        for message in invalid {
            #expect(throws: (any Error).self) { try FirmwareEvent(message) }
            try await g.receive(9, message.encoded, on: .mfi)
        }
        #expect(await !g.runtime.state.mfiVerified)
    }

    @Test func firmwareUpdatesAreRecognizedWithoutReplyingOrAdvancingTheRead() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.readMaintenanceInfo()
        let pending = await g.runtime.state.maintenance
        let updates: [(Message, FirmwareEvent)] = try [
            (Message(type: 3, object: ["Result": true]), .storage(true)),
            (Message(type: 4, object: ["Result": "0"]), .started(false)),
            (Message(type: 5), .requestVersion),
            (Message(type: 6, object: ["OtaVersion": "1.0.9.0"]), .requestPackage("1.0.9.0")),
            (Message(type: 7, object: ["Name": "image", "Start": 0, "Size": 10]), .slice("image", 0, 10)),
            (Message(type: 8, object: ["Progress": 100]), .progress(100)),
            (Message(type: 9), .installing),
            (Message(type: 10, object: ["errcode": -3]), .failed("-3")),
            (Message(type: 10, object: ["errcode": "E1"]), .failed("E1")),
            (Message(type: 10), .failed(nil)),
        ]
        for (message, event) in updates {
            #expect(try FirmwareEvent(message) == event)
            try await g.receive(9, message.encoded)
        }
        #expect(await g.runtime.state.maintenance == pending)
        #expect(try await g.messages(on: 9).map(\.type) == [1, 2, 11])
    }
}

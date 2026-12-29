import Foundation
import Testing

@testable import ReiNeoKit

struct SettingsRuntimeTests {
    let glasses = ConnectedGlasses()
    let samples = GlassesSettingsTests()

    @Test func launcherVisibilityIsAnExplicitReplacementAndDoesNotChangeInstalledApps() async throws {
        try await glasses.connect()
        let runtime = glasses.runtime
        let report = Message(
            type: 100,
            text:
                #"{"cmd":"sync_apps","payload":{"data":{"version":2,"action":2,"apps":[{"pkgName":"calendar"},{"pkgName":"todo"}]}}}"#
        )
        try await glasses.receive(15, report.encoded)
        await runtime.showApps(["calendar"])
        #expect(await runtime.state.info.apps == ["calendar", "todo"])
        #expect(await runtime.state.lastLauncherRequest == ["calendar"])
        await runtime.showApps(["invalid"])
        #expect(await runtime.state.issue != nil)
        #expect(await runtime.state.lastLauncherRequest == ["calendar"])
        try await glasses.receive(15, report.encoded)
        #expect(await runtime.state.lastLauncherRequest == ["calendar"])
    }

    @Test func writesAreConfirmedByTheGlassesAndNeverReplayedAcrossConnections() async throws {
        let runtime = glasses.runtime
        try await glasses.connect()
        try await glasses.receive(15, samples.settings.encoded)
        #expect(await runtime.state.info.autoLock == 15)
        await runtime.change(.autoLock(30))
        #expect(await runtime.state.info.autoLock == 15)
        #expect(await runtime.state.pendingChange == .autoLock(30))
        try await glasses.receive(15, samples.settings.encoded)
        #expect(await runtime.state.pendingChange == .autoLock(30))
        let reply = Message(type: 4, text: #"{"generalSettings":{"autoLockTime":30}}"#)
        try await glasses.receive(15, reply.encoded)
        #expect(await runtime.state.info.autoLock == 30)
        #expect(await runtime.state.pendingChange == nil)
        await runtime.change(.autoLock(15))
        await runtime.handle(.closed(glasses.id, "Interrupted"))
        #expect(await runtime.state.pendingChange == nil)
        #expect(await runtime.state.info.autoLock == nil)
        #expect(await runtime.state.issue != nil)
        try await glasses.receive(15, samples.settings.encoded)
        #expect(await runtime.state.info.autoLock == nil)
    }

    @Test func invalidAndUnknownMessagesDoNotInvalidateTheConnection() async throws {
        try await glasses.connect()
        try await glasses.receive(15, samples.status.encoded)
        try await glasses.receive(15, Data([0xff]))
        try await glasses.receive(
            15, Message(type: 4, text: #"{"generalSettings":{"language":"xx","displayConfig":"{"}}"#).encoded)
        try await glasses.receive(255, Data([1]))
        let runtime = glasses.runtime
        #expect(await runtime.state.connection.ready)
        #expect(await runtime.state.info.battery == 91)
        #expect(await runtime.state.info.language == nil)
        let bundle = ["small.aisubtitle.segment": "1.4.0.1"]
        try await glasses.receive(6, CapabilityPacket.update(bundle).encoded())
        #expect(await runtime.state.info.capabilities == bundle)
        let apps = Message(
            type: 100,
            text: #"{"cmd":"sync_apps","payload":{"data":{"version":2,"action":2,"apps":[{"pkgName":"clock"}]}}}"#)
        try await glasses.receive(15, apps.encoded)
        #expect(await runtime.state.info.apps == ["clock"])
    }

    @Test func offlineAndUnsynchronizedWritesAreRejected() async throws {
        let runtime = glasses.runtime
        await runtime.change(.autoLock(15))
        #expect(await runtime.state.issue != nil)
        try await glasses.connect()
        await runtime.change(.autoLock(15))
        #expect(await runtime.state.issue != nil)
        #expect(await runtime.state.pendingChange == nil)
    }
}

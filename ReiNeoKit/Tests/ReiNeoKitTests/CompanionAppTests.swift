import Foundation
import Testing

@testable import ReiNeoKit

struct CompanionAppTests {
    @Test func onlyStandardGlassesAppsAppearBeforeConnecting() {
        let state = GlassesState()
        let apps = state.companionApps
        let expected: Set<CompanionApp> = [
            .translation, .captions, .answers, .recordings, .lifeLog,
            .teleprompter, .navigation, .toDos, .focus, .muse,
        ]
        #expect(Set(apps) == expected)
        #expect(apps.count == expected.count)
        for app in [CompanionApp.translation, .captions, .answers] {
            #expect(app.controls(in: state)?.blocker?.hasPrefix("Sign in to RayNeo") == true)
        }
        #expect(CompanionApp.recordings.controls(in: state) == .disconnected)
        #expect(CompanionApp.teleprompter.controls(in: state) == .disconnected)
        #expect(state.info.apps.isEmpty)
    }

    @Test func standardCatalogMatchesTheInstalledGlassesPackages() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        let packages = [
            "recorder", "translation", "aiSubtitle", "conversationAssist", "todo",
            "navigation", "prompter", "ai_memory", "focusmode", "musechat",
        ].map { "com.rayneo.liteos." + $0 }
        try await glasses.receive(15, inventory(packages))
        let state = await glasses.runtime.state
        #expect(Set(state.companionApps) == Set(packages.map(CompanionApp.init(package:))))
        #expect(state.companionApps == GlassesState().companionApps)
        #expect(state.info.apps == packages)
    }

    @Test func onlyTheActiveSpeechAppOffersPlaybackControls() async throws {
        let fixture = SpeechRuntimeTests()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let glasses = try await fixture.setup()
        let ready = await glasses.runtime.state
        #expect(CompanionApp.translation.controls(in: ready) == .start)
        #expect(CompanionApp.captions.controls(in: ready) == .start)

        try await glasses.receive(19, fixture.start.encoded)
        try await fixture.service.call(0).emit(.ready)
        let active = await glasses.runtime.state
        #expect(CompanionApp.translation.controls(in: active) == .pauseAndEnd)
        #expect(CompanionApp.captions.controls(in: active)?.blocker != nil)
        await glasses.runtime.stopTranslation()
    }

    @Test func disconnectKeepsTheListButOnlyCurrentPackagesCanBeCustomized() async throws {
        let glasses = ConnectedGlasses()
        let offline = GlassesState().companionApps
        try await glasses.connect()
        #expect(await glasses.runtime.state.companionApps == offline)

        let packages = ["com.rayneo.liteos.recorder", "calendar", "com.rayneo.liteos.calendar", "clock"]
        try await glasses.receive(15, inventory(packages))
        let state = await glasses.runtime.state
        #expect(state.companionApps == offline + [.other("clock")])
        #expect(state.info.apps == packages)
        await glasses.runtime.handle(.closed(glasses.id, "Disconnected"))
        let disconnected = await glasses.runtime.state
        #expect(disconnected.companionApps == state.companionApps)
        #expect(disconnected.info.apps.isEmpty)
        #expect(CompanionApp.recordings.controls(in: disconnected) == .disconnected)

        try await glasses.connect()
        #expect(await glasses.runtime.state.companionApps == state.companionApps)
        try await glasses.receive(15, inventory(["calendar"]))
        #expect(await glasses.runtime.state.companionApps == offline)
        await glasses.runtime.showApps(["clock"], replacing: ["calendar"])
        #expect(await glasses.runtime.state.lastLauncherRequest == nil)
        #expect(await glasses.runtime.state.issue != nil)
    }

    private func inventory(_ packages: [String]) throws -> Data {
        try Message(type: 100, object: [
            "cmd": "sync_apps", "payload": ["data": ["apps": packages.map { ["pkgName": $0] }]],
        ]).encoded
    }
}

import Foundation
import Testing

@testable import ReiNeoKit

struct DashboardRuntimeTests {
    let g = ConnectedGlasses()
    let samples = DashboardTests()

    func connect() async throws -> DashboardLayout {
        try await g.connect()
        _ = try await g.messages(on: 15)
        await g.runtime.refreshDashboard()
        #expect(try await sent() == ["dashboard_config"])
        try await g.receive(15, samples.report().encoded)
        let state = await g.runtime.state.dashboard
        #expect(state.phase == .idle)
        return try #require(state.layout)
    }

    func sent(on link: Link = .ble) async throws -> [String] {
        try await g.messages(on: 15, link: link).filter { $0.type == 18 }.compactMap {
            try $0.object()["cmd"] as? String
        }
    }

    @Test func verifyBeforeAndAfterASingleWriteAndRefreshOffsetsOnlyForConfirmedClocks() async throws {
        let original = try await connect()
        var update = original
        update.widgets.swapAt(0, 2)
        update.style = 4
        await g.runtime.saveDashboard(update, replacing: original)
        #expect(try await sent() == ["dashboard_config"])
        try await g.receive(15, samples.report(asText: true).encoded)
        #expect(try await sent() == ["dashboard_update"])
        #expect(await g.runtime.state.dashboard.layout == original)
        try await g.receive(15, DashboardTests.response("dashboard_update").encoded)
        #expect(try await sent() == ["dashboard_config"])
        #expect(await g.runtime.state.dashboard.phase == .saving)
        try await g.receive(15, samples.report(style: 4, zones: ["America/New_York", "Asia/Tokyo"]).encoded)
        #expect(try await sent() == ["clock_update"])
        let state = await g.runtime.state.dashboard
        #expect(state.layout?.widgets == update.widgets)
        #expect(state.phase == .idle && state.issue == nil)
        try await g.receive(15, DashboardTests.response("clock_update", value: 3).encoded)
        #expect(await g.runtime.state.dashboard.clockIssue != nil)
        #expect(await g.runtime.state.dashboard.issue == nil)
        await g.runtime.handle(.accessory(g.id, .connected("test")))
        try await g.receive(15, DashboardTests.response("clock_request").encoded, on: .mfi)
        #expect(try await sent(on: .mfi) == ["clock_update"])
    }

    @Test func otherWritersAndRejectedChangesNeverCauseBlindReplacement() async throws {
        let previous = try await connect()
        var update = previous
        update.style = 4
        await g.runtime.saveDashboard(update, replacing: previous)
        try await g.receive(15, samples.report(style: 1).encoded)
        #expect(try await sent() == ["dashboard_config"])
        #expect(await g.runtime.state.dashboard.issue != nil)
        #expect(await g.runtime.state.dashboard.layout?.style == 1)
        await g.runtime.saveDashboard(update, replacing: previous)
        #expect(try await sent().isEmpty)
        let current = try #require(await g.runtime.state.dashboard.layout)
        var second = current
        second.style = 4
        await g.runtime.saveDashboard(second, replacing: current)
        try await g.receive(15, samples.report(style: 1).encoded)
        try await g.receive(15, DashboardTests.response("dashboard_update", value: 3).encoded)
        #expect(try await sent() == ["dashboard_config", "dashboard_update"])
        #expect(await g.runtime.state.dashboard.issue != nil)
        #expect(await g.runtime.state.dashboard.layout?.style == 1)
    }

    @Test func ackAloneIsNotProofAndDisconnectDropsPendingRequests() async throws {
        let old = try await connect()
        var next = old
        next.style = 1
        await g.runtime.saveDashboard(next, replacing: old)
        try await g.receive(15, samples.report().encoded)
        try await g.receive(15, DashboardTests.response("dashboard_update").encoded)
        try await g.receive(15, samples.report().encoded)
        #expect(await g.runtime.state.dashboard.issue != nil)
        #expect(await g.runtime.state.dashboard.layout?.style == 3)
        _ = try await sent()
        await g.runtime.saveDashboard(next, replacing: old)
        await g.runtime.handle(.closed(g.id, "Out of range"))
        #expect(await g.runtime.state.dashboard.layout == nil)
        #expect(await g.runtime.state.dashboard.phase == .idle)
        try await g.receive(15, samples.report().encoded)
        #expect(try await sent() == ["dashboard_config"])
    }

    @Test func glassCanRequestCurrentOffsetsBeforeIPhoneOpensSettings() async throws {
        try await g.connect()
        try await g.receive(15, DashboardTests.response("clock_request").encoded)
        try await g.receive(15, DashboardTests.response("clock_request").encoded)
        #expect(try await sent() == ["dashboard_config"])
        try await g.receive(15, samples.report().encoded)
        #expect(try await sent() == ["clock_update"])
        try await g.receive(15, DashboardTests.response("health_request").encoded)
        try await g.receive(15, DashboardTests.response("mail_request").encoded)
        #expect(try await sent().isEmpty)
    }
}

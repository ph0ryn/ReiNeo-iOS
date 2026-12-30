import Foundation
import Testing

@testable import ReiNeoKit

struct FocusTests {
    @Test func preflightChecksTheGlassesAgainBeforeWritingAndReadbackConfirmsTheChange() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        let status = GlassesSettingsTests().status
        try await g.receive(15, status.encoded)
        _ = try await g.messages(on: 15)
        let original = try #require(await g.runtime.state.info.focusSchedule)
        var next = original
        next.automatic = true
        let edit = DeviceChange.focusSchedule(next, replacing: original)
        await g.runtime.change(edit)
        let first = try await g.messages(on: 15)
        #expect(first.map(\.type) == [1])
        let manual = Message(
            type: 1,
            text: """
                {"generalStatus":{"focusMode":{"enable":1,"enableGlassClose":0,
                    "policy":{"auto":0,"begin":"11:00","end":"13:00","weekday":[1,4],"other":3}}}}
                """)
        try await g.receive(15, manual.encoded)
        let messages = try await g.messages(on: 15)
        let writes = messages.filter { $0.type == 2 }
        #expect(writes.count == 1)
        let data = try #require(try writes.first?.object().nested("payload"))
        #expect(data.integer("value") == 1 && data.integer("mode") == 0)
        #expect(try data.nested("data")?.integer("other") == 3)
        try await g.receive(15, manual.encoded)
        #expect(try await !g.messages(on: 15).contains { $0.type == 2 })
        #expect(await g.runtime.state.pendingChange == edit)
        let saved = Message(type: 1, text: manual.text.replacingOccurrences(of: #""auto":0"#, with: #""auto":1"#))
        try await g.receive(15, saved.encoded)
        #expect(await g.runtime.state.info.focusSchedule == next)
        #expect(await g.runtime.state.pendingChange == nil)
    }

    @Test func preflightRejectsAChangedScheduleWithoutSendingTheDraft() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        let status = GlassesSettingsTests().status
        try await g.receive(15, status.encoded)
        _ = try await g.messages(on: 15)
        let original = try #require(await g.runtime.state.info.focusSchedule)
        var next = original
        next.startMinute = 8 * 60
        await g.runtime.change(.focusSchedule(next, replacing: original))
        let newer = Message(type: 1, text: status.text.replacingOccurrences(of: "11:00", with: "11:55"))
        try await g.receive(15, newer.encoded)
        #expect(try await !g.messages(on: 15).contains { $0.type == 2 })
        #expect(await g.runtime.state.pendingChange == nil)
        #expect(await g.runtime.state.issue != nil)
        #expect(await g.runtime.state.info.focusSchedule?.startMinute == 715)
    }

    @Test func editingOnlyTheTimesPreservesTheReportedWeekdaysAndManualMode() throws {
        var info = GlassesInfo()
        try info.apply(GlassesSettingsTests().status)
        let current = try #require(info.focusSchedule)
        #expect(current.startMinute == 660 && current.endMinute == 780)
        #expect(!current.automatic && current.daysPerWeek == 2)
        var next = current
        next.automatic = true
        next.startMinute = 22 * 60 + 5
        next.endMinute = 7 * 60 + 30
        let change = DeviceChange.focusSchedule(next, replacing: current)
        let message = try change.message(for: info)
        #expect(message.type == 2)
        #expect(try message.object()["cmd"] as? String == "focus_mode")
        let payload = try #require(try message.object().nested("payload"))
        let data = try #require(try payload.nested("data"))
        #expect(payload.integer("value") == 0 && payload.integer("mode") == 1)
        #expect(data.integer("type") == 2 && data.integer("auto") == 1)
        #expect(data["begin"] as? String == "22:05")
        #expect(data["end"] as? String == "07:30")
        #expect(data["weekday"] as? [Int] == [1, 4])
        #expect(info.focusSchedule == current)
        #expect(!change.confirmed(by: GlassesSettingsTests().status, values: info))
        let report = try Message(
            type: 1,
            object: [
                "generalStatus": [
                    "focusMode": ["enable": 0, "enableGlassClose": 1, "policy": data] as [String: Any]
                ]
            ])
        try info.apply(report)
        #expect(info.focusSchedule == next)
        #expect(change.confirmed(by: report, values: info))
        #expect(throws: DeviceChange.Issue.self) { try change.message(for: info) }
    }

    @Test func malformedOrIncompleteTimesAndUncertainWeekdaysAreNeverSent() throws {
        var info = GlassesInfo()
        try info.apply(GlassesSettingsTests().status)
        let current = try #require(info.focusSchedule)
        for minute in [-1, 24 * 60, current.endMinute] {
            var next = current
            next.startMinute = minute
            let change = DeviceChange.focusSchedule(next, replacing: current)
            #expect(throws: DeviceChange.Issue.self) { try change.message(for: info) }
        }
        for (start, days) in [("24:00", [1]), ("14:61", [2]), ("", [2]), ("08:10", []), ("08:10", [1, 1])] {
            let policy: [String: Any] = ["auto": 0, "begin": start, "end": "00:00", "weekday": days]
            let mode: [String: Any] = ["enable": 0, "enableGlassClose": 1, "policy": policy]
            try info.apply(Message(type: 1, object: ["generalStatus": ["focusMode": mode]]))
            #expect(info.focusSchedule == nil)
        }
    }

    @Test func updatedScheduleOnGlassesPreventsOverwritingItFromAnOpenEditor() throws {
        var info = GlassesInfo()
        try info.apply(GlassesSettingsTests().status)
        let baseline = try #require(info.focusSchedule)
        var edited = baseline
        edited.automatic = true
        try info.apply(
            Message.command(
                3, "focus_mode", value: 1, mode: 0,
                data:
                    #"{"begin":"09:10","end":"12:40","auto":1,"weekday":[0,1,2,3,4,5,6]}"#))
        #expect(info.focus == true)
        #expect(info.focusSchedule?.daysPerWeek == 7)
        #expect(throws: DeviceChange.Issue.self) {
            try DeviceChange.focusSchedule(edited, replacing: baseline).message(for: info)
        }
        let manual = try DeviceChange.focus(false).message(for: info)
        #expect(try manual.object().nested("payload")?.integer("mode") == 0)
        #expect(try manual.object().nested("payload")?.nested("data")?["begin"] as? String == "09:10")
    }

    @Test func manualFocusUsesWireFlagsAndPreservesTheExistingSchedule() throws {
        var info = GlassesInfo()
        try info.apply(
            Message(
                type: 1,
                text: """
                    {"generalStatus":{"focusMode":{"enable":0,"enableGlassClose":1,
                        "policy":{"auto":true,"begin":"08:30","end":"16:15","weekday":[3,6],"extra":"keep"}}}}
                    """))
        let message = try DeviceChange.focus(true).message(for: info)
        let payload = try #require(try message.object().nested("payload"))
        let data = try #require(try payload.nested("data"))
        #expect(payload.integer("value") == 1)
        #expect(payload.integer("mode") == 1)
        #expect(data.integer("auto") == 1)
        #expect(data.integer("type") == 1)
        #expect(data["extra"] as? String == "keep")
        #expect(data["weekday"] as? [Int] == [3, 6])
    }

    @Test func manualAndScheduledChangesUseTheirOwnTriggerAfterAGlassesUpdate() throws {
        var info = GlassesInfo()
        try info.apply(GlassesSettingsTests().status)
        try info.apply(Message.command(3, "focus_mode", value: 1, mode: 0, data: #"{"type":4}"#))
        #expect(info.focus == true)
        let current = try #require(info.focusSchedule)
        let toggle = try DeviceChange.focus(false).message(for: info)
        let payload = try #require(try toggle.object().nested("payload"))
        #expect(payload.integer("value") == 0)
        #expect(try payload.nested("data")?.integer("type") == 1)
        var edited = current
        edited.automatic.toggle()
        let save = try DeviceChange.focusSchedule(edited, replacing: current).message(for: info)
        #expect(try save.object().nested("payload")?.nested("data")?.integer("type") == 2)
        #expect(info.focusSchedule == current)
    }
}

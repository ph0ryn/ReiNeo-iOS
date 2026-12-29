import Foundation
import Testing

@testable import ReiNeoKit

struct DashboardTests {
    func report(
        widgets: [Int] = [6, 2, 6, 4, 17], style: Int = 3, zones: [String] = ["Asia/Tokyo", "America/New_York"],
        asText: Bool = false
    ) throws -> Message {
        let value: [String: Any] = [
            "widgets": widgets, "widget_enable": 1, "style": style, "simple_mode": 2,
            "future": ["key": "preserve"],
            "widgets_data": [
                "clock": ["location_ids": zones, "other": 9] as [String: Any],
                "stock": [["code": "XYZ", "exchange": "example", "micCode": "TEST"]],
                "other": ["future": true],
            ] as [String: Any],
        ]
        return try Self.response("dashboard_config", value: 0, data: asText ? Message.json(value) as Any : value)
    }

    static func response(_ name: String, value: Int = 0, data: Any = "") throws -> Message {
        try Message(type: 19, object: ["cmd": name, "payload": ["data": data, "value": value] as [String: Any]])
    }

    @Test func queryAndLayoutEditsKeepUnknownValuesAndMoveClockSlotsTogether() throws {
        let query = try DashboardWire.query()
        #expect(query.type == 18)
        let request = try query.object()
        #expect(request["cmd"] as? String == "dashboard_config")
        let payload = try #require(try request.nested("payload"))
        #expect(payload["ts"] as? String == "0" && payload["data"] as? String == "")
        var layout = try DashboardLayout(report())
        #expect(try layout == DashboardLayout(report(asText: true)))
        #expect(layout.widgets.map(\.code) == [6, 2, 6, 4, 17])
        #expect(layout.widgets.compactMap(\.zone) == ["Asia/Tokyo", "America/New_York"])
        layout.widgets.swapAt(0, 2)
        layout.widgets.remove(at: 1)
        layout.widgets.append(.init(code: 3))
        layout.enabled = false
        let update = try DashboardWire.update(layout, date: Date(timeIntervalSince1970: 125))
        #expect(update.type == 18)
        let root = try update.object()
        #expect(root["cmd"] as? String == "dashboard_update")
        let body = try #require(try root.nested("payload"))
        #expect(body["ts"] as? String == "125000")
        let raw = try #require(try body.nested("data"))
        #expect(raw["simple_mode"] as? Int == 2 && raw["widget_enable"] as? Int == 0)
        #expect(raw["widgets"] as? [Int] == [6, 6, 4, 17, 3])
        #expect(raw["future"] as? [String: String] == ["key": "preserve"])
        let details = try #require(try raw.nested("widgets_data"))
        #expect(try details.nested("clock")?["location_ids"] as? [String] == ["America/New_York", "Asia/Tokyo"])
        #expect(try details.nested("clock")?["other"] as? Int == 9)
        #expect(
            try details.nested("stock")?["stock"] as? [[String: String]] == [
                ["code": "XYZ", "exchange": "example", "micCode": "TEST"]
            ])
        #expect(try details.nested("other")?["future"] as? Bool == true)
    }

    @Test func computesClockOffsetsOnDemandIncludingDaylightSavingAndFractionalHours() throws {
        let layout = try DashboardLayout(report(widgets: [6, 6], zones: ["America/New_York", "Asia/Kathmandu"]))
        for (time, expected): (Double, [Int]) in [
            (1_704_067_200, [-18000, 20700]), (1_719_792_000, [-14400, 20700]),
        ] {
            let packet = try DashboardWire.clocks(layout, date: Date(timeIntervalSince1970: time))
            let object = try packet.object()
            #expect(object["cmd"] as? String == "clock_update")
            let data = try #require(object.nested("payload")?["data"] as? String)
            let list = try #require(JSONSerialization.jsonObject(with: Data(data.utf8)) as? [[String: Any]])
            #expect(list.compactMap { $0["offset"] as? Int } == expected)
            #expect(list.compactMap { $0["location_id"] as? String } == ["America/New_York", "Asia/Kathmandu"])
            #expect(list.compactMap { $0["location"] as? String } == ["New York", "Kathmandu"])
        }
    }

    @Test func rejectsIncompleteDataInvalidStylesAndAmbiguousClockReplacement() throws {
        #expect(throws: WireError.malformed) {
            try DashboardLayout(Self.response("dashboard_config", data: ["widgets": [6]]))
        }
        #expect(throws: WireError.malformed) { try DashboardLayout(report(style: 5)) }
        var old = try DashboardLayout(report(widgets: [2, 6], zones: ["provider-city-id"]))
        old.enabled = false
        _ = try DashboardWire.update(old)
        #expect(throws: WireError.unsupported) { try DashboardWire.clocks(old) }
        old.widgets.append(.init(zone: "Asia/Tokyo"))
        #expect(throws: WireError.unsupported) { try DashboardWire.update(old) }
        var draft = try DashboardLayout(report())
        draft.widgets.append(.init(code: 2))
        #expect(throws: WireError.malformed) { try DashboardWire.update(draft) }
    }

    @Test func invalidNumericFieldsCannotTurnIntoWidgetsOrStyleOne() throws {
        let base: [String: Any] = [
            "widgets": [2], "style": 1, "simple_mode": 0, "widget_enable": 1, "widgets_data": [String: Any](),
        ]
        for (key, invalid): (String, Any) in [("widgets", [true]), ("style", true), ("simple_mode", true)] {
            var body = base
            body[key] = invalid
            let report = try Self.response("dashboard_config", data: body)
            #expect(throws: WireError.malformed) { try DashboardLayout(report) }
        }
    }

    @Test func previouslyConfiguredButHiddenClocksMustNotBeDiscarded() throws {
        var layout = try DashboardLayout(report(widgets: [2, 3], zones: ["Asia/Tokyo"]))
        #expect(!layout.canEditClocks)
        layout.style = 1
        let update = try DashboardWire.update(layout)
        let raw = try update.object().nested("payload")?.nested("data")?.nested("widgets_data")?.nested("clock")
        #expect(raw?["location_ids"] as? [String] == ["Asia/Tokyo"])
    }
}

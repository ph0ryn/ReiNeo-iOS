import Foundation
import Testing

@testable import ReiNeoKit

struct ChargingCaseTests {
    func report(_ data: [String: Any], command: String = "glasses_box_state") throws -> Message {
        try .command(77, command, data: Message.json(data))
    }

    @Test func rejectOutOfRangeBatteryAndDoNotConfuseGlassesWithCaseMessages() throws {
        var info = GlassesInfo()
        try info.apply(GlassesSettingsTests().status)
        try info.apply(report(["boxBatteryLevel": 0], command: ""))
        #expect(info.chargingCase.battery == 0)
        #expect(throws: WireError.malformed) { try info.apply(report(["boxBatteryLevel": 101])) }
        #expect(throws: WireError.malformed) { try info.apply(report(["boxBatteryLevel": true])) }
        try info.apply(Message.command(77, "battery_change", value: 5))
        #expect(info.battery == 91)
        #expect(info.chargingCase.battery == 0)
    }

    @Test func currentCaseReportUpdatesFirmwareIndependentlyFromTheGlasses() throws {
        var info = GlassesInfo()
        try info.apply(report(["boxBatteryLevel": 56, "inBox": 1, "boxVersion": "2.1.0"]))
        #expect(info.chargingCase.firmware == "2.1.0")
        #expect(info.chargingCase.battery == 56)
        #expect(info.firmware == nil)
    }

    @Test func partialReportsKeepKnownCaseValuesAndNeverInventOtherMeasurements() throws {
        var info = GlassesInfo()
        try info.apply(GlassesSettingsTests().status)
        try info.apply(
            Message(
                type: 77,
                text:
                    #"{"payload":{"data":{"inBox":"0","boxBatteryLevel":79,"isCharging":true,"boxOpen":1,"currentTemp":-23}}}"#
            ))
        #expect(info.chargingCase.containsGlasses == false)
        #expect(info.chargingCase.charging == true)
        #expect(info.chargingCase.open == true)
        #expect(info.chargingCase.temperature == -23)
        #expect(info.chargingCase.millivolts == nil)
        try info.apply(report(["currentVoltage": 3705, "boxOpen": false]))
        #expect(info.chargingCase.millivolts == 3705)
        #expect(info.chargingCase.open == false)
        #expect(info.chargingCase.battery == 79)
        #expect(info.battery == 91)
    }

    func page(_ rows: [Any], offset: Int, transfer: String = "first") throws -> Message {
        try report(
            [
                "schemaVersion": 1, "transferId": transfer, "recordOffset": offset,
                "recordCount": rows.count, "records": rows, "cycleCount": 74,
            ], command: "glasses_box_abn")
    }

    @Test func pagesMergeByIndexAndDiscardUnknownRowsWithoutShiftingTheNextEntry() throws {
        var info = GlassesInfo()
        let last = try page([[1, 51, 4560, "0", 3, 2]], offset: 3)
        try info.apply(last)
        try info.apply(page([["0", 43, 485, "1760000000", 1], NSNull(), [1, "bad", 20, ""]], offset: 0))
        try info.apply(last)
        let history = try #require(info.chargingCase.history)
        #expect(history.cycles == 74)
        #expect(history.excluded == 2)
        #expect(history.events.map(\.id) == [0, 3])
        #expect(history.events.first?.date == Date(timeIntervalSince1970: 1_760_000_000))
        #expect(history.events.first?.measurement == .temperature(485))
        #expect(history.events.first?.state == .charging)
        #expect(history.events.last?.date == nil)
        #expect(history.events.last?.measurement == .voltage(4560))
        #expect(history.events.last?.cell == 2)
        #expect(history.events.last?.state == .chargingAndDischarging)
        try info.apply(page([[0, 1, 470, "", 5, 1]], offset: 0, transfer: "next"))
        let next = try #require(info.chargingCase.history)
        #expect(next.excluded == 0)
        #expect(next.events.count == 1)
        #expect(next.events.first?.cell == nil)
        #expect(next.events.first?.state == nil)
    }

    @Test func malformedPagesCannotReplaceOrExtendAnExistingHistory() throws {
        var info = GlassesInfo()
        try info.apply(page([[1, 1, 4001, "", 2, 0]], offset: 0))
        let prior = info.chargingCase.history
        #expect(prior?.events.first?.cell == nil)
        #expect(throws: WireError.malformed) { try info.apply(page([], offset: -1, transfer: "other")) }
        #expect(throws: WireError.malformed) { try info.apply(page([[1, 2, 4010, ""]], offset: Int.max)) }
        #expect(info.chargingCase.history == prior)
    }
}

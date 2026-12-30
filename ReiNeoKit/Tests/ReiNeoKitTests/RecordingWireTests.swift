import Foundation
import Testing

@testable import ReiNeoKit

struct RecordingWireTests {
    @Test func matchesTheGlassesInventoryWithoutSendingADeletion() throws {
        let query = try RecordingWire.inventory()
        #expect(query == Message(type: 12, text: #"{"action":1}"#))
        let response = Message(
            type: 12,
            text: #"{"action":2,"total_items":0,"deleteOther":false,"hasPendingData":false,"items":[]}"#)
        let inventory = try RecordingInventory(response)
        #expect(!inventory.pending && inventory.total == 0 && inventory.bytes == 0)
        let pending = Message(
            type: 12,
            text: #"{"action":2,"total_items":1,"hasPendingData":true,"items":[{"uuid":"old","offlineSize":240}]}"#)
        #expect(try RecordingInventory(pending).bytes == 240)
        #expect(throws: WireError.self) { try RecordingInventory(query) }
    }

    @Test func invalidInventoriesCannotCertifyAnEmptyBacklogOrDoubleCountRecordings() throws {
        for body in [
            #"{"action":2,"total_items":false,"hasPendingData":false,"items":[]}"#,
            #"{"action":2,"total_items":0,"hasPendingData":"unknown","items":[]}"#,
            #"{"action":2,"total_items":0,"items":[]}"#,
            #"{"action":2,"total_items":1,"items":[{"uuid":"file","offlineSize":true}]}"#,
            #"{"action":2,"total_items":2,"items":[{"uuid":"x","offlineSize":4},{"uuid":"x","offlineSize":4}]}"#,
        ] {
            #expect(throws: WireError.self) { try RecordingInventory(Message(type: 12, text: body)) }
        }
        let page = Message(type: 12, text: #"{"action":2,"total_items":3,"items":[{"uuid":"x","offlineSize":4}]}"#)
        let inventory = try RecordingInventory(page)
        #expect(inventory.pending && inventory.total == 3 && inventory.bytes == nil)
        let busy = Message(type: 12, text: #"{"action":2,"total_items":0,"hasPendingData":true,"items":[]}"#)
        let partial = try RecordingInventory(busy)
        #expect(partial.pending && partial.bytes == nil)
    }

    @Test func startAndStopInterpretTheSameCodeDifferently() throws {
        let start = try RecordingStart(
            Message(
                type: 1, text: #"{"uuid":"a","sid":"s","type":1,"mode":2,"action":1,"version":"1.0"}"#))
        #expect(start.id == "a")
        let reply = try start.message(result: 1).object()
        #expect(reply["sid"] as? String == "s")
        #expect(reply["mode"] as? Int == 2)
        #expect(reply["action"] as? Int == 2)
        #expect(reply["code"] as? Int == 1)
        #expect(RecordingWire.startError(4).localizedCaseInsensitiveContains("hot"))
        #expect(RecordingWire.stopError(4)?.contains("time") == true)
        #expect(RecordingWire.stopError(2) == nil)
        #expect(RecordingWire.stopError(32)?.contains("Muse") == true)
        #expect(throws: WireError.self) { try RecordingStart(Message(type: 1, text: #"{"action":1}"#)) }
    }

    @Test func malformedControlFieldsCannotStartOrConfirmCapture() throws {
        for text in [
            #"{"action":true,"uuid":"g"}"#, #"{"action":1,"uuid":"g","type":true}"#,
            #"{"action":1,"uuid":"g","sid":12}"#, #"{"action":1,"uuid":"g","mode":false}"#,
            #"{"action":2,"uuid":"g","code":true}"#,
        ] {
            #expect(throws: WireError.self) { try RecordingStart(Message(type: 1, text: text)) }
        }
    }

    @Test func onlyKnownLiveTypesAreEligibleForSharingWhenThereIsABacklog() throws {
        func parse(_ json: String, pending: Bool) throws -> Bool {
            try RecordingData(Message(type: 3, text: json, data: opusSilence)).isLive(pending: pending)
        }
        #expect(try parse(#"{"dataType":1}"#, pending: true))
        #expect(try parse(#"{"dataType":" 3 "}"#, pending: true))
        #expect(try !parse(#"{"dataType":2}"#, pending: false))
        #expect(try !parse(#"{"dataType":"bad"}"#, pending: false))
        #expect(try !parse("", pending: true))
        #expect(try parse("", pending: false))
        #expect(throws: (any Error).self) { try parse("not json", pending: false) }
    }
}

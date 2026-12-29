import Foundation

/// Both lists share bus 22. An empty result may have no type, so only one
/// query can be outstanding across schedules and to-dos.
protocol GlassesEvent: Identifiable<Int64>, Sendable {
    static var eventType: Int { get }
    init(id: Int64, fields: [String: Any]) throws
}

struct GlassesEventReader<Item: GlassesEvent> {
    private var next = 1
    private var total: Int?
    private var items: [Item] = []
    private var ids = Set<Int64>()

    static var query: Message {
        Message(
            type: 15,
            text:
                #"{"queryType":0,"eventType":\#(Item.eventType),"lastSyncTime":0,"eventIDList":[],"needFullData":true}"#
        )
    }

    mutating func append(_ message: Message) throws -> [Item]? {
        let body = try message.object()
        let type = Item.eventType
        guard message.type == 16, body["eventType"] == nil || body.integer("eventType") == type,
            body.integer("batchNo") == next,
            let count = body.integer(type == 0 ? "scheduleTotal" : "todoTotal"), count >= 0,
            total == nil || total == count,
            let last = body.flag("isLastBatch"), body.flag("needFullData") == true,
            let data = body["dataList"] as? [[String: Any]], items.count + data.count <= count,
            last ? items.count + data.count == count : !data.isEmpty && items.count + data.count < count
        else { throw WireError.malformed }
        var newIDs = Set<Int64>()
        let additions = try data.map { fields in
            guard fields.integer("eventType") == type, let number = fields.integer("eventID"),
                !ids.contains(Int64(number)), newIDs.insert(Int64(number)).inserted
            else { throw WireError.malformed }
            return try Item(id: Int64(number), fields: fields)
        }
        items.append(contentsOf: additions)
        ids.formUnion(newIDs)
        total = count
        next += 1
        return last ? items : nil
    }
}

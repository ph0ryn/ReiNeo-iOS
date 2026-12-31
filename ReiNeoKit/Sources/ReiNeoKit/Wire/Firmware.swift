enum FirmwareEvent: Equatable, Sendable {
    case version(String)
    case battery(Int)
    case idle(Bool)
    case update

    init(_ message: Message) throws {
        guard message.version == 1, message.data.isEmpty else { throw WireError.malformed }
        let body = message.text.isEmpty ? [:] : try message.object()
        switch message.type {
        case 1:
            guard let value = body["OsVersion"] as? String, !value.isEmpty else { throw WireError.malformed }
            self = .version(value)
        case 2, 8:
            guard let value = body.integer(message.type == 2 ? "BatteryLevel" : "Progress"),
                (0...100).contains(value)
            else { throw WireError.malformed }
            self = message.type == 2 ? .battery(value) : .update
        case 3, 4, 11:
            guard let value = body.flag("Result") else { throw WireError.malformed }
            self = message.type == 11 ? .idle(value) : .update
        case 5, 9, 10:
            self = .update
        case 6:
            guard let version = body["OtaVersion"] as? String, !version.isEmpty else { throw WireError.malformed }
            self = .update
        case 7:
            guard let name = body["Name"] as? String, !name.isEmpty,
                let start = body.integer("Start"), start >= 0,
                let size = body.integer("Size"), size > 0
            else { throw WireError.malformed }
            self = .update
        default: throw WireError.unsupported
        }
    }
}

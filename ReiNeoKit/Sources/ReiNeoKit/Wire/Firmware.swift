enum FirmwareEvent: Equatable, Sendable {
    case version(String, confirmed: Bool?)
    case battery(Int)
    case idle(Bool)
    case storage(Bool)
    case started(Bool)
    case requestVersion
    case requestPackage(String)
    case slice(String, Int, Int)
    case progress(Int)
    case installing
    case failed(String?)

    init(_ message: Message) throws {
        guard message.version == 1, message.data.isEmpty else { throw WireError.malformed }
        let body = message.text.isEmpty ? [:] : try message.object()
        switch message.type {
        case 1:
            guard let value = body["OsVersion"] as? String, !value.isEmpty else { throw WireError.malformed }
            let confirmed = body.flag("OtaValidationConfirmed")
            guard body["OtaValidationConfirmed"] == nil || confirmed != nil else { throw WireError.malformed }
            self = .version(value, confirmed: confirmed)
        case 2, 8:
            guard let value = body.integer(message.type == 2 ? "BatteryLevel" : "Progress"),
                (0...100).contains(value)
            else { throw WireError.malformed }
            self = message.type == 2 ? .battery(value) : .progress(value)
        case 3, 4, 11:
            guard let value = body.flag("Result") else { throw WireError.malformed }
            switch message.type {
            case 3: self = .storage(value)
            case 4: self = .started(value)
            default: self = .idle(value)
            }
        case 5: self = .requestVersion
        case 6:
            guard let version = body["OtaVersion"] as? String, !version.isEmpty else { throw WireError.malformed }
            self = .requestPackage(version)
        case 7:
            guard let name = body["Name"] as? String, !name.isEmpty,
                let start = body.integer("Start"), start >= 0,
                let size = body.integer("Size"), size > 0
            else { throw WireError.malformed }
            self = .slice(name, start, size)
        case 9: self = .installing
        case 10: self = .failed(body["errcode"] as? String ?? body.integer("errcode").map(String.init))
        default: throw WireError.unsupported
        }
    }
}

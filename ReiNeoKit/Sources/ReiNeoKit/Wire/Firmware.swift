import Foundation

enum FirmwareEvent: Equatable, Sendable {
    enum Mode: Int, Sendable { case forced = 1, normal, silent, forcedUI }
    case version(String)
    case battery(Int)
    case space(Bool)
    case transfer(Bool)
    case target
    case manifest(String)
    case slice(String, Int, Int)
    case progress(Int)
    case installing
    case failed(String?)
    case idle(Bool)

    init(_ message: Message) throws {
        if message.type == 5 {
            self = .target
            return
        }
        if message.type == 9 {
            self = .installing
            return
        }
        let body = message.text.isEmpty ? [:] : try message.object()
        switch message.type {
        case 1:
            guard let value = body["OsVersion"] as? String, !value.isEmpty else { throw WireError.malformed }
            self = .version(value)
        case 2, 8:
            guard let value = body[message.type == 2 ? "BatteryLevel" : "Progress"] as? Int,
                (0...100).contains(value)
            else { throw WireError.malformed }
            self = message.type == 2 ? .battery(value) : .progress(value)
        case 3, 4, 11:
            guard let value = body.flag("Result") else { throw WireError.malformed }
            self = message.type == 11 ? .idle(value) : message.type == 4 ? .transfer(value) : .space(value)
        case 6:
            guard let version = body["OtaVersion"] as? String else { throw WireError.malformed }
            self = .manifest(version)
        case 7:
            guard let name = body["Name"] as? String, let start = body["Start"] as? Int,
                let size = body["Size"] as? Int, start >= 0, size > 0
            else { throw WireError.malformed }
            self = .slice(name, start, size)
        case 10: self = .failed(body["errcode"].map { String(describing: $0) })
        default: throw WireError.unsupported
        }
    }

    /// A transfer can only reference files in an already verified manifest, never a path supplied by a peer.
    func reply(files: [String: Data]) throws -> Message {
        guard case .slice(let name, let start, let size) = self,
            let file = files[name], start >= 0, start < file.count, size > 0
        else { throw WireError.malformed }
        guard min(size, file.count - start) <= 65531 else { throw WireError.tooLarge }
        let data = Data(file.dropFirst(start).prefix(size))
        let message = try Message(type: 7, object: ["Name": name, "Start": start, "Size": size], data: data)
        guard message.encoded.count <= 65531 else { throw WireError.tooLarge }
        return message
    }
}

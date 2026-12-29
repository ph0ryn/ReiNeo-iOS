import Foundation

enum Muse: Equatable, Sendable {
    case enabled(Bool), ready(Bool), readyAck
    case open(UInt32, UInt32, host: String, port: UInt16), close(UInt32, UInt32)
    case opened(UInt32, Bool), data(UInt32, UInt32, Data), ack(Data)
    case error(UInt32, UInt16?), reset(Data), status(enabled: Bool?, state: UInt8), getStatus, config(Data)
    case voice(UInt32, UInt32, flag: UInt8, audio: Data)
    case voiceText(UInt32, UInt8, part: UInt16, count: UInt16, text: String)
    case token(String), tokenResult(UInt8), pairingResult(UInt8), getTokenStatus
    case tokenStatus(UInt8,UInt8), pairing(Bool), offline, pairingStatus(UInt8), getPairingMode

    init(_ data: Data) throws {
        var bytes = data
        let type = try bytes.little(UInt8.self)
        let size = try bytes.little(UInt16.self)
        guard size == bytes.count, size <= 1032 else { throw WireError.malformed }
        switch type {
        case 1: self = .enabled(try bytes.little(UInt8.self) == 1)
        case 2: self = .ready(try bytes.little(UInt8.self) == 1)
        case 3:
            guard try bytes.little(UInt8.self) == 1 else { throw WireError.malformed }
            self = .readyAck
        case 4:
            let id = try bytes.little(UInt32.self)
            let seq = try bytes.little(UInt32.self)
            switch try bytes.little(UInt8.self) {
            case 0: self = .close(id, seq)
            case 1:
                let port = try bytes.little(UInt16.self)
                guard let host = String(data: bytes, encoding: .utf8), !host.isEmpty, port > 0 else {
                    throw WireError.malformed
                }
                self = .open(id, seq, host: host, port: port)
                return
            default: throw WireError.unsupported
            }
        case 5:
            let id = try bytes.little(UInt32.self)
            guard try bytes.little(UInt32.self) == 0 else { throw WireError.malformed }
            self = .opened(id, try bytes.little(UInt8.self) == 1)
        case 6:
            let id = try bytes.little(UInt32.self)
            let seq = try bytes.little(UInt32.self)
            guard seq > 0, !bytes.isEmpty else { throw WireError.malformed }
            self = .data(id, seq, Data(bytes))
            return
        case 7: self = .ack(Data(bytes)); return
        case 8:
            let id = try bytes.little(UInt32.self)
            if bytes.isEmpty { self = .error(id, nil); return }
            guard try bytes.little(UInt32.self) == 0 else { throw WireError.malformed }
            self = .error(id, try bytes.little())
        case 9: self = .reset(Data(bytes)); return
        case 11:
            let enabled = bytes.count == 2 ? try bytes.little(UInt8.self) == 1 : nil
            self = .status(enabled: enabled, state: try bytes.little())
        case 12: self = .getStatus
        case 13: self = .config(Data(bytes)); return
        case 14:
            let turn = try bytes.little(UInt32.self)
            let sequence = try bytes.little(UInt32.self)
            let flag = try bytes.little(UInt8.self)
            switch flag {
            case 0 where sequence > 0 && bytes.count == 240, 1 where sequence == 0 && bytes.count == 240,
                 2 where bytes.isEmpty, 4 where bytes.isEmpty:
                self = .voice(turn, sequence, flag: flag, audio: Data(bytes))
                return
            default: throw WireError.malformed
            }
        case 15:
            let turn = try bytes.little(UInt32.self)
            let status = try bytes.little(UInt8.self)
            let part = try bytes.little(UInt16.self)
            let count = try bytes.little(UInt16.self)
            guard part < count, let text = String(data: bytes, encoding: .utf8) else { throw WireError.malformed }
            self = .voiceText(turn, status, part: part, count: count, text: text)
            return
        case 16:
            guard let token = String(data: bytes, encoding: .utf8), (6...256).contains(bytes.count),
                  token.hasPrefix("mgst_"), token.utf8.dropFirst(5).allSatisfy({
                    (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
                  }) else { throw WireError.malformed }
            self = .token(token)
            return
        case 17: self = .tokenResult(try bytes.little())
        case 18: self = .pairingResult(try bytes.little())
        case 19: self = .getTokenStatus
        case 20: self = .tokenStatus(try bytes.little(), try bytes.little())
        case 21: self = .pairing(try bytes.little(UInt8.self) == 1)
        case 22: self = .offline
        case 23: self = .pairingStatus(try bytes.little())
        case 24: self = .getPairingMode
        default: throw WireError.unsupported
        }
        guard bytes.isEmpty else { throw WireError.malformed }
    }

    func encoded() throws -> Data {
        var body = Data()
        let type: UInt8
        switch self {
        case .enabled(let value): type = 1; body.append(value ? 1 : 0)
        case .ready(let value): type = 2; body.append(value ? 1 : 0)
        case .readyAck: type = 3; body.append(1)
        case .open(let id, let seq, let host, let port):
            guard port > 0, !host.isEmpty else { throw WireError.malformed }
            type = 4
            body.appendLE(id)
            body.appendLE(seq)
            body.append(1)
            body.appendLE(port)
            body.append(contentsOf: host.utf8)
        case .close(let id, let seq):
            type = 4
            body.appendLE(id)
            body.appendLE(seq)
            body.append(0)
        case .opened(let id, let accepted):
            type = 5
            body.appendLE(id)
            body.appendLE(UInt32(0))
            body.append(accepted ? 1 : 0)
        case .data(let id, let seq, let bytes):
            guard seq != 0, !bytes.isEmpty else { throw WireError.malformed }
            type = 6
            body.appendLE(id)
            body.appendLE(seq)
            body.append(bytes)
        case .ack(let bytes): type = 7; body = bytes
        case .error(let id, let code):
            type = 8
            body.appendLE(id)
            if let code { body.appendLE(UInt32(0)); body.appendLE(code) }
        case .reset(let data): type = 9; body = data
        case .status(let enabled, let state):
            type = 11
            if let enabled { body.append(enabled ? 1 : 0) }
            body.append(state)
        case .getStatus: type = 12
        case .config(let data): type = 13; body = data
        case .voice(let turn, let sequence, let flag, let audio):
            type = 14
            body.appendLE(turn)
            body.appendLE(sequence)
            body.append(flag)
            body.append(audio)
        case .voiceText(let turn, let status, let part, let count, let text):
            guard part < count else { throw WireError.malformed }
            type = 15
            body.appendLE(turn)
            body.append(status)
            body.appendLE(part)
            body.appendLE(count)
            body.append(contentsOf: text.utf8)
        case .token(let token): type = 16; body = Data(token.utf8)
        case .tokenResult(let code): type = 17; body.append(code)
        case .pairingResult(let code): type = 18; body.append(code)
        case .getTokenStatus: type = 19
        case .tokenStatus(let token, let pairing): type = 20; body.append(contentsOf: [token,pairing])
        case .pairing(let value): type = 21; body.append(value ? 1 : 0)
        case .offline: type = 22
        case .pairingStatus(let code): type = 23; body.append(code)
        case .getPairingMode: type = 24
        }
        guard body.count <= 1032 else { throw WireError.tooLarge }
        var bytes = Data([type])
        bytes.appendLE(UInt16(body.count))
        bytes.append(body)
        if type == 14 || type == 16 { _ = try Self(bytes) }
        return bytes
    }
}

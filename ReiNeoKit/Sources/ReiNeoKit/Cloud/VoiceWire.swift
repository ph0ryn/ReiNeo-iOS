import Foundation
import Network

extension Data {
    fileprivate mutating func channels(_ field: UInt64, stereo: Bool) {
        for (index, name) in (stereo ? ["host", "guest"] : ["guest"]).enumerated() {
            var channel = Data()
            channel.string(1, name)
            channel.append(contentsOf: [16, UInt8(index)])
            blob(field, channel)
        }
    }
}

struct TranslationEngine: Equatable, Sendable {
    enum Access: UInt32, Sendable {
        case direct = 1
        case backflow = 2
    }
    let vendor: String
    let access: Access
    let token: String
}

enum VoiceService: Equatable, Sendable {
    case translation(CaptionSettings, TranslationEngine)
    case rayClaw, recognition
    case answers(streaming: Bool)
    case lifeLog(String)
    case rewind(String)
    var number: UInt32 {
        switch self {
        case .translation: 6
        case .rayClaw: 10
        case .recognition, .answers: 1
        case .lifeLog: 9
        case .rewind: 12
        }
    }
    var prefix: String {
        switch self {
        case .translation: "TR_"
        case .rayClaw: "RC_"
        case .recognition, .answers: "SR_"
        case .lifeLog: "AW_"
        case .rewind: "RW_"
        }
    }
}

enum VoiceEvent: Sendable, Equatable {
    case ready
    case pong
    case caption(CaptionLine)
    case hint(AnswerHint)
    case transcript(String, final: Bool)
    case dictation(round: String, text: String, final: Bool)
    case answer(String, final: Bool)
    case speechBegan, speechEnded, thinking, responding, finished
}

enum VoiceFailure: LocalizedError, Equatable {
    case rejected, timedOut, disconnected, badReply, nonBinary, unsupportedAction, audioBacklog, unexpected
    case cloud(CloudError)

    init(_ error: Error) {
        switch error {
        case let failure as VoiceFailure: self = failure
        case let cloud as CloudError: self = .cloud(cloud)
        case is AudioFeed.FeedError: self = .audioBacklog
        case is WireError: self = .badReply
        case let url as URLError: self = url.code == .timedOut ? .timedOut : .disconnected
        case let posix as POSIXError: self = posix.code == .ETIMEDOUT ? .timedOut : .disconnected
        case is NWError: self = .disconnected
        default: self = .unexpected
        }
    }

    var errorDescription: String? {
        switch self {
        case .cloud(let error): error.localizedDescription
        case .audioBacklog: "The voice service couldn’t keep up with the microphone."
        case .unexpected: "The voice session failed unexpectedly."
        case .rejected: "The RayNeo service declined the session. Check your account and language settings."
        case .timedOut: "The RayNeo service didn’t respond in time."
        case .disconnected: "The voice connection was interrupted."
        case .badReply, .nonBinary: "The voice service sent an unsupported response."
        case .unsupportedAction: "ReiNeo can answer questions, but it can’t perform this action."
        }
    }
}

extension Data {
    fileprivate mutating func string(_ field: UInt64, _ value: String) { blob(field, Data(value.utf8)) }
}

struct VoiceWire: Sendable {
    let service: VoiceService
    let language: String
    let account: String
    let dialog: String
    let session = UUID().compact
    private let header: Data

    init(service: VoiceService, language: String, account: String) {
        self.service = service
        self.language = language
        self.account = account
        if case .lifeLog(let task) = service { dialog = task } else { dialog = UUID().compact }
        switch service {
        case .rewind: header = Self.header(dialog, account: account, language: nil)
        case .recognition, .answers: header = Self.header(dialog, account: account, language: language)
        default: header = Data()
        }
    }

    private static func header(_ dialog: String, account: String, language: String?) -> Data {
        var fields = Data()
        fields.string(1, dialog)
        fields.string(3, account)
        if let language { fields.string(4, language) }
        var prefix = Data()
        prefix.blob(1, fields)
        return prefix
    }

    private func packet(_ payload: Data, kind: String, index: Int) -> Data {
        var envelope = Data()
        envelope.integer(1, service.number)
        envelope.string(3, dialog)
        envelope.string(4, service.prefix + kind + String(format: "%05d", index))
        envelope.blob(7, payload)
        envelope.string(9, session)
        return envelope
    }

    func config() -> Data {
        var body = header
        var config = Data()
        switch service {
        case .rewind(let task):
            config.string(1, language)
            config.integer(3, UInt32(1))
            config.integer(4, UInt32(16000))
            config.channels(6, stereo: false)
            config.string(7, task)
            var request = Data()
            request.integer(1, UInt32(1))
            request.blob(2, config)
            body.blob(2, request)
        case .translation(let settings, let engine):
            config.string(1, settings.source)
            config.string(2, settings.target)
            config.integer(3, UInt32(1))
            config.integer(4, UInt32(16000))
            config.channels(6, stereo: settings.direction == .ahead)
            config.string(7, dialog)
            // The catalog selects the transcription engine. The socket rejects its REST mode name.
            config.integer(10, engine.access.rawValue)
            config.string(11, engine.token)
            config.string(12, engine.vendor)
            config.string(13, settings.interimText ? "partial" : "stable")
            // Field 15 is optional. Explicitly request one-way translation.
            config.append(contentsOf: [0x78, 0])
            body.integer(1, UInt32(1))
            body.blob(2, config)
        case .recognition, .answers:
            body.integer(2, UInt32(1))
            config.integer(1, UInt32(1))
            config.integer(2, UInt32(16000))
            config.integer(4, UInt32(16))
            config.string(5, language)
            if case .answers(let streaming) = service {
                config.integer(3, UInt32(2))
                config.string(6, "MEETING_ASSISTANT")
                config.channels(7, stereo: true)
                if streaming { config.integer(10, UInt32(1)) }
            } else {
                config.integer(3, UInt32(1))
                config.string(6, "TELEPROMPTER")
            }
            body.blob(3, config)
        case .rayClaw:
            // RayClaw uses the default request type (0) for configuration.
            config.integer(1, UInt32(1))
            config.integer(2, UInt32(16000))
            config.integer(3, UInt32(16000))
            config.string(5, "loongbella_v2")
            config.string(6, language)
            config.string(11, TimeZone.current.identifier)
            config.integer(13, UInt32(1))
            config.string(14, dialog)
            if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
                config.string(16, version)
            }
            body.blob(2, config)
        case .lifeLog(let task):
            config.string(1, language)
            config.integer(2, UInt32(1))
            config.integer(3, UInt32(16000))
            config.channels(4, stereo: false)
            config.string(5, task)
            config.integer(6, LifeLogWire.idleTimeoutSeconds)
            body.integer(1, UInt32(1))
            body.blob(2, config)
        }
        return packet(body, kind: "C", index: 0)
    }

    func audio(_ data: Data, index: Int, activity: VoiceActivity? = nil, last: Bool = false) -> Data {
        var body = header
        var input = Data()
        switch service {
        case .rewind:
            var request = Data()
            request.integer(1, UInt32(2))
            input.blob(1, data)
            input.integer(3, UInt64(index - 1))
            request.blob(3, input)
            if last { request.integer(4, UInt32(1)) }
            body.blob(2, request)
        case .translation:
            body.integer(1, UInt32(2))
            input.blob(1, data)
            body.blob(3, input)
        case .recognition, .answers:
            body.integer(2, UInt32(2))
            input.blob(2, data)
            body.blob(4, input)
        case .rayClaw:
            body.integer(1, UInt32(1))
            input.blob(1, data)
            body.blob(3, input)
        case .lifeLog:
            body.integer(1, UInt32(2))
            input.blob(1, data)
            input.integer(3, UInt32(activity?.vpu == true ? 1 : 2))
            if let activity { input.integer(4, UInt32(activity.vad ? 2 : 1)) }
            body.blob(3, input)
        }
        return packet(body, kind: "A", index: index)
    }

    func finish() -> Data? {
        var body = header
        switch service {
        case .translation, .lifeLog:
            body.integer(1, UInt32(3))
        case .recognition, .answers:
            body.integer(2, UInt32(3))
        case .rayClaw, .rewind: return nil
        }
        return packet(body, kind: "E", index: 0)
    }

    func events(_ bytes: Data) throws -> [VoiceEvent] {
        let packet = try Protobuf(bytes)
        guard try packet.unsigned(1, as: UInt32.self) == service.number else { return [] }
        let incoming = try packet.text(8)
        let conversation = try packet.text(2)
        guard incoming.isEmpty || incoming == session, conversation.isEmpty || conversation == dialog else {
            return []
        }
        let status = try packet.text(3)
        guard ["", "0", "200", "000000", "SUCCESS"].contains(status) else { throw VoiceFailure.rejected }
        let payload = try packet.bytes(6)
        let body = try Protobuf(payload)
        switch service {
        case .rewind:
            let response = try Protobuf(body.bytes(2))
            switch try response.unsigned(2, as: UInt32.self) {
            case 1:
                return try response.messages(3).map { item in
                    let round = try item.stringOrNumber(5)
                    guard !round.isEmpty else { throw VoiceFailure.badReply }
                    return try .dictation(
                        round: round, text: item.text(3), final: item.unsigned(4, as: UInt32.self) == 1)
                }
            case 3: return [.ready]
            case 5: return [.finished]
            default: return []
            }
        case .lifeLog:
            switch try body.unsigned(1, as: UInt32.self) {
            case 0: throw VoiceFailure.badReply
            case 1:
                return try body.messages(2).map { item in
                    let round = try item.stringOrNumber(4)
                    guard !round.isEmpty else { throw VoiceFailure.badReply }
                    return try .dictation(
                        round: round, text: item.text(2), final: item.unsigned(3, as: UInt32.self) == 1)
                }
            case 2:
                guard let event = try body.messages(3).last else { throw VoiceFailure.badReply }
                return try event.unsigned(1, as: UInt32.self) == 1 ? [.finished] : []
            case 3: return [.ready]
            default: return []
            }
        case .translation:
            switch try body.unsigned(2, as: UInt32.self) {
            case 1:
                return try body.messages(3).map { item in
                    let round = try item.stringOrNumber(5)
                    guard !round.isEmpty else { throw VoiceFailure.badReply }
                    return try .caption(
                        CaptionLine(
                            round: round, original: item.text(3), translation: item.text(6),
                            final: item.unsigned(4, as: UInt32.self) == 1,
                            label: item.stringOrNumber(1) == "host" ? 1 : 0))
                }
            case 3: return [.ready]
            default: return []
            }
        case .recognition, .answers:
            switch try body.unsigned(2, as: UInt32.self) {
            case 1 where service == .recognition: return try transcript(body.bytes(3))
            case 3: return [.ready]
            case 4: return [.finished]
            case 5 where service != .recognition: return try [.hint(AnswerHint.decode(Protobuf(body.bytes(3))))]
            default: return []
            }
        case .rayClaw:
            return try assistantEvents(body)
        }
    }

    private func assistantEvents(_ body: Protobuf) throws -> [VoiceEvent] {
        let type = try body.unsigned(1, as: UInt32.self)
        // A successful configuration response can omit every default-valued field.
        if type == 0 { return [.ready] }
        if type == 7 { return [.finished] }
        guard [1, 2, 4, 5].contains(type) else { return [] }
        let payloads = try body.messages(Int(type) + 2)
        guard payloads.count == 1, let item = payloads.first else { throw VoiceFailure.badReply }
        switch type {
        case 1: return try [.transcript(item.text(1), final: item.unsigned(2, as: UInt32.self) == 1)]
        case 2:
            switch try item.unsigned(1, as: UInt32.self) {
            case 1, 5:
                let text = try item.text(2)
                return text.isEmpty ? [] : [.answer(text, final: false)]
            case 4: throw VoiceFailure.unsupportedAction
            case 6: return [.answer("", final: true)]
            case 7, 8: throw VoiceFailure.rejected
            default: return []
            }
        case 4:
            switch try item.unsigned(1, as: UInt32.self) {
            case 1: return [.thinking]
            case 2: return [.responding]
            default: return []
            }
        case 5:
            return try item.unsigned(2, as: UInt32.self) == 0 ? [.speechBegan] : [.speechEnded]
        default: return []
        }
    }

    private func transcript(_ data: Data) throws -> [VoiceEvent] {
        let item = try Protobuf(data)
        return try [.transcript(item.text(1), final: item.unsigned(2, as: UInt32.self) == 1)]
    }
}

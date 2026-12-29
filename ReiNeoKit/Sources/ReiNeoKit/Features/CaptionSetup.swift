import Foundation

extension CaptionBusiness {
    var steps: [Int] { self == .translation ? [1, 2, 3, 4, 5] : [4, 5] }

    init(setup body: [String: Any]) throws {
        guard let name = (body["business"] ?? body["businessid"]) as? String,
            body["businessid"] == nil || body["businessid"] as? String == name,
            let value = Self(rawValue: name)
        else { throw WireError.malformed }
        self = value
    }
}

public struct CaptionSetup: Sendable, Equatable {
    private var requested = false
    private var completed: [CaptionBusiness: Bool] = [:]

    public func isComplete(captionsOnly: Bool) -> Bool? {
        completed[captionsOnly ? .transcription : .translation]
    }

    mutating func queries() throws -> [Message] {
        guard !requested else { return [] }
        let queries = try [CaptionBusiness.translation, .transcription].map {
            try Message(type: 161, object: ["version": 1, "business": $0.rawValue])
        }
        requested = true
        return queries
    }

    mutating func noteProgress(_ body: [String: Any], mode: CaptionBusiness) throws {
        let step = body["currentStep"] as? Int
        let info = try body.nested("completedInfo")
        guard step != nil || info != nil else { return }
        if let info, info["version"] as? Int == 1,
            let steps = info["stepSet"] as? [Int], Set(mode.steps).isSubset(of: steps)
        {
            completed[mode] = true
        } else if let step, step >= 0 {
            completed[mode] = step == 1000
        }
    }
}

extension GlassesRuntime {
    func checkCaptionSetup() throws {
        guard state.info.supportsTranslation else { return }
        for query in try state.speech.setup.queries() {
            send(19, query.encoded, needsAck: false)
        }
    }

    func receiveCaptionSetup(_ packet: Message, on link: Link) throws {
        let body = try packet.object()
        guard body["version"] as? Int == 1 else { return }
        let mode = try CaptionBusiness(setup: body)
        let captionsOnly = mode == .transcription
        let preferences = state.speech.preferences
        let configured =
            state.account.email != nil && preferences.permits(captionsOnly: captionsOnly)
            && (captionsOnly ? state.account.voice != nil : preferences.translation.valid)
        switch packet.type {
        case 161:
            var reply: [String: Any] = [
                "business": mode.rawValue, "version": 1, "stepSet": configured ? mode.steps : [],
                "currentStep": configured ? 1000 : 0,
            ]
            if let sid = body["sid"] as? String, !sid.isEmpty, sid.utf8.count <= 128 { reply["sid"] = sid }
            sendSpeech(19, on: link, try Message(type: 162, object: reply))
        case 162:
            try state.speech.setup.noteProgress(body, mode: mode)
        case 163:
            // A setup sync never authorizes microphone access or changes the iPhone's chosen languages.
            let matches: Bool
            if captionsOnly {
                matches = body["transcriptionSourceLanguage"] as? String == state.account.voice
            } else {
                matches =
                    body["sourceLanguage"] as? String == preferences.translation.source
                    && body["targetLanguage"] as? String == preferences.translation.target
            }
            let accepted =
                configured && matches && body["fontSize"] == nil && body["bilinguaModel"] == nil
                && (body["code"] == nil || body["code"] as? Int == 0 || body["code"] as? Int == 1)
                && body["currentStep"] as? Int != nil && body["stepSet"] as? [Int] != nil
            var result = body.filter {
                [
                    "currentStep", "stepSet", "completedInfo", "version", "sourceLanguage",
                    "targetLanguage", "transcriptionSourceLanguage", "fontSize", "bilinguaModel",
                ].contains($0.key)
            }
            result["business"] = mode.rawValue
            result["code"] = accepted ? 1 : 2
            sendSpeech(19, on: link, try Message(type: 164, object: result))
        case 164:
            if let code = body["code"] as? Int, code > 1 {
                log("Glasses declined \(mode.rawValue) setup (code \(code))")
            } else {
                try state.speech.setup.noteProgress(body, mode: mode)
            }
        default: throw WireError.unsupported
        }
    }
}

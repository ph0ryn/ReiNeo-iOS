import Foundation

/// Glasses settings use their own revision. It is independent of both audio revisions and frame ACKs.
struct CaptionControls {
    private struct Result {
        let id: String
        let field: String
        let value: String?
        let base: Int
        let revision: Int
        let response: Message
        var proposal: CaptionSettings?
        let deadline: ContinuousClock.Instant
    }

    private var latest: Result?
    private var revision: Int?

    mutating func receive(
        _ type: UInt32, _ body: [String: Any], sid: String, settings: inout CaptionSettings,
        now: ContinuousClock.Instant = .now
    ) throws -> Message? {
        guard let id = body["request_id"] as? String, !id.isEmpty, id.utf8.count <= 128 else { return nil }
        if let latest, latest.proposal != nil, now >= latest.deadline { self.latest = nil }
        if type == 20 {
            guard let current = latest, current.id == id, let proposal = current.proposal,
                body["revision"] as? Int == current.revision
            else { return nil }
            if body["code"] == nil || body["code"] as? Int == 1 {
                settings = proposal
                revision = current.revision
                latest?.proposal = nil
            } else {
                latest = nil
            }
            return nil
        }
        guard let base = body["base_revision"] as? Int, (0..<Int.max).contains(base) else {
            throw WireError.malformed
        }
        if type == 21 {
            guard let latest, latest.id == id, latest.base == base else { return nil }
            return latest.response
        }
        guard type == 13, let field = body["field"] as? String, !field.isEmpty, field.utf8.count <= 64 else {
            throw WireError.malformed
        }
        let value = body["value"] as? String
        func response(_ code: Int, _ effective: CaptionSettings, revision: Int) throws -> Message {
            try Message(
                type: 19,
                object: [
                    "sid": sid, "request_id": id, "business": effective.business.rawValue, "code": code,
                    "proposed_revision": revision, "effective": effective.json,
                ])
        }
        if let latest, latest.id == id {
            guard latest.base == base, latest.field == field, latest.value == value else {
                return try response(47, settings, revision: revision ?? base)
            }
            return latest.response
        }
        if latest?.proposal != nil { return try response(60, settings, revision: revision ?? base) }
        if let revision, revision != base { return try response(46, settings, revision: revision) }

        var effective = settings
        let code: Int
        switch field {
        case "source_language": code = 43
        case "audio_source": code = 52
        case "direction":
            if let value, let direction = PickupDirection(rawValue: value) {
                effective.direction = direction
                code = 1
            } else {
                code = 41
            }
        default: code = 41
        }
        let proposed = code == 1 ? base + 1 : base
        let result = try response(code, effective, revision: proposed)
        latest = Result(
            id: id, field: field, value: value, base: base, revision: proposed, response: result,
            proposal: code == 1 ? effective : nil, deadline: now.advanced(by: .seconds(10)))
        return result
    }
}

extension GlassesRuntime {
    func handleCaptionControl(_ message: Message, on link: Link) throws {
        let body = try message.object()
        guard let sid = body["sid"] as? String, !sid.isEmpty, sid.utf8.count <= 128 else {
            throw WireError.malformed
        }
        if message.type == 26 {
            guard let last = lastCaptionPackets, last.sid == sid, let total = body["opus_packet_count"] as? Int,
                total >= 0
            else { return }
            lastCaptionPackets = nil
            log("Caption audio received \(last.count) of \(total) reported packets")
            return
        }
        if message.type == 23,
            let pending = wakes.first(where: { $0.feature == .captions && $0.id == sid }),
            body["business"] as? String == (pending.captionsOnly ? "transcription" : "translation"),
            let status = body["state"] as? String, status == "paused" || status == "idle"
        {
            cancelWake(.captions, id: sid)
        }
        guard let session = captions, let audioSession = session.audio, session.id == sid,
            body["business"] as? String == session.settings.business.rawValue
        else { return }
        if message.type == 23 {
            switch body["state"] as? String {
            case "paused": pauseTranslation(fromPhone: false)
            case "idle": endTranslation(reason: nil)
            default: break
            }
            return
        }
        let previous = session.settings
        if let response = try session.controls.receive(message.type, body, sid: sid, settings: &session.settings) {
            sendSpeech(19, on: link, response)
        }
        guard previous != session.settings else { return }
        state.speech.translation?.settings = session.settings
        guard state.speech.translation?.phase != .paused, !session.endAfterAssistant else { return }
        audio?.stopListening(audioSession)
        audio?.listen(audioSession)
        state.speech.translation?.phase = .connecting
        state.speech.translation?.line = nil
        startVoice(.translation(session.settings), for: audioSession)
    }
}

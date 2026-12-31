import Foundation

struct AnswerHint: Sendable, Equatable {
    let id: String
    var question = ""
    var answer = ""
    var final = false

    static func decode(_ values: Protobuf) throws -> Self {
        let id = try values.stringOrNumber(4)
        let text = try values.text(1)
        let final = try values.unsigned(2, as: UInt32.self) == 1
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).first == "{" else {
            return Self(id: id, question: text, final: final)
        }
        guard let fields = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw VoiceFailure.badReply
        }
        let question = fields["question"] as? String
        let answer = fields["answer"] as? String
        guard question != nil || answer != nil else { throw VoiceFailure.badReply }
        return Self(id: id, question: question ?? "", answer: answer ?? "", final: final)
    }
}

struct AnswerPart: Equatable, Sendable {
    let question: String
    let answer: String
    let segment: String?
    let final: Bool
}

/// Responses can overlap on the socket. The display can append to only one answer at a time.
struct HintBuffer {
    private struct Pending {
        let id: String
        let segment: String
        var question = ""
        var answer = ""
        var expires: ContinuousClock.Instant
        var sent = false
        var final = false
    }
    let streaming: Bool
    private var pending: [Pending] = []
    private var completed: [String] = []

    var deadline: ContinuousClock.Instant? { pending.first?.expires }

    init(streaming: Bool) { self.streaming = streaming }

    mutating func receive(_ hint: AnswerHint, now: ContinuousClock.Instant = .now) throws -> [AnswerPart] {
        guard hint.id.utf8.count <= 128, hint.question.utf8.count <= 8192, hint.answer.utf8.count <= 32768
        else { throw WireError.tooLarge }
        if !streaming {
            guard !hint.question.isEmpty || !hint.answer.isEmpty else { return [] }
            return [AnswerPart(question: hint.question, answer: hint.answer, segment: nil, final: hint.final)]
        }
        // Expire the previous turn before a late delta can extend its lifetime.
        var parts: [AnswerPart] = []
        if let deadline, now >= deadline { parts = drain(now: now) }
        guard hint.id.isEmpty || !completed.contains(hint.id) else { return parts }
        let expires = now.advanced(by: .seconds(15))
        if !pending.contains(where: { $0.id == hint.id }) {
            guard pending.count < 64 else { throw WireError.tooLarge }
            pending.append(Pending(id: hint.id, segment: hint.id.isEmpty ? UUID().compact : hint.id, expires: expires))
        }
        guard let index = pending.firstIndex(where: { $0.id == hint.id }),
            !pending[index].final, now < pending[index].expires
        else { return parts }
        if !hint.question.isEmpty, !pending[index].sent { pending[index].question = hint.question }
        guard pending[index].answer.utf8.count + hint.answer.utf8.count <= 65536 else { throw WireError.tooLarge }
        pending[index].answer += hint.answer
        pending[index].final = hint.final
        pending[index].expires = expires
        return parts + drain(now: now)
    }

    mutating func drain(now: ContinuousClock.Instant) -> [AnswerPart] {
        var result: [AnswerPart] = []
        while let head = pending.first {
            let flush = head.final || now >= head.expires
            var answer = head.answer.unicodeScalars[...]
            var sent = head.sent
            while !answer.isEmpty {
                let chunk = answer.prefix(50)
                guard flush || chunk.count == 50 else { break }
                result.append(
                    AnswerPart(
                        question: sent ? "" : head.question, answer: String(chunk),
                        segment: head.segment, final: true))
                answer = answer[chunk.endIndex...]
                sent = true
            }
            if !flush {
                pending[0].answer = String(answer)
                pending[0].sent = sent
                break
            }
            if head.final && !sent && !head.question.isEmpty {
                result.append(AnswerPart(question: head.question, answer: "", segment: head.segment, final: true))
            }
            pending.removeFirst()
            if !head.id.isEmpty {
                completed.append(head.id)
                if completed.count > 64 { completed.removeFirst() }
            }
        }
        return result
    }
}

import Foundation

/// One finite operation that can outlive the last Bluetooth audio callback.
enum SpeechCompletion: Hashable, Sendable {
    enum Progress {
        case processing
        case delivery(UInt16)
    }

    case assistant(String)
    case lifeLog(UUID)
    case rewind(UUID)
    case muse(UUID)

    var name: String {
        switch self {
        case .assistant: "Deliver assistant answer"
        case .lifeLog: "Save final Life Log transcript"
        case .rewind: "Deliver Live Rewind transcript"
        case .muse: "Finish Muse voice input"
        }
    }
}

extension GlassesRuntime {
    func beginCompletion(_ job: SpeechCompletion) {
        guard completions[job] == nil else { return }
        completions[job] = .processing
        request(.beginCompletion(job))
    }

    func endCompletion(_ job: SpeechCompletion, after receipt: UInt16? = nil) {
        guard completions[job] != nil else { return }
        if let receipt, device?.awaitsAcknowledgment(receipt) == true {
            completions[job] = .delivery(receipt)
        } else {
            completions.removeValue(forKey: job)
            request(.endCompletion(job))
        }
    }

    func checkSpeechDelivery(_ device: DeviceSession) {
        for (job, progress) in completions {
            if case .delivery(let number) = progress, !device.awaitsAcknowledgment(number) {
                endCompletion(job)
            }
        }
    }

    func completionExpired(_ job: SpeechCompletion) {
        // UIKit already released this task. Foreground work and sent replies can continue normally.
        guard let progress = completions.removeValue(forKey: job), !active, case .processing = progress else {
            return
        }
        switch job {
        case .assistant(let round):
            guard let assistant, assistant.round == round else { return }
            failVoice(assistant.audio, "Background time ran out before the assistant could finish. Ask again.")
        case .lifeLog(let id):
            guard let lifeLog, lifeLog.audio.id == id else { return }
            failVoice(lifeLog.audio, "Background time ran out. Only confirmed text has been saved.")
        case .rewind(let id):
            if rewind?.token == id { endRewind(.timeout) }
        case .muse(let id):
            if museVoice?.session.id == id { endMuseVoice(.timeout) }
        }
    }
}

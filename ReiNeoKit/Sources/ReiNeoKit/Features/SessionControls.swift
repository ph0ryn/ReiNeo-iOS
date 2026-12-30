/// Actions available for a single session in the current glasses snapshot.
public enum SessionControls: Equatable, Sendable {
    case blocked(String), busy(String), start, pauseAndEnd, resumeAndEnd, endOnly, ending

    public var blocker: String? {
        switch self {
        case .blocked(let reason), .busy(let reason): reason
        default: nil
        }
    }
}

extension GlassesState {
    private func microphoneControls(for feature: AudioFeature) -> SessionControls {
        do {
            _ = try AudioPolicy.decide(
                feature, owner: microphoneOwner, sharing: nil, available: false, permitted: true,
                interrupted: microphoneInterrupted, approved: nil)
            return .start
        } catch .confirm {
            // Starting Conversation Assist presents the existing switch confirmation.
            return .start
        } catch .interrupted {
            return .busy("Wait until the call ends.")
        } catch {
            return .busy("The glasses microphone is in use.")
        }
    }

    public func translationControls(captionsOnly: Bool) -> SessionControls {
        if let live = speech.translation {
            guard live.settings.captionsOnly == captionsOnly else {
                return .busy(
                    captionsOnly ? "End translation to start Live Captions." : "End Live Captions to start translation.")
            }
            switch live.phase {
            case .waitingForGlasses, .unavailable: return .endOnly
            case .paused: return .resumeAndEnd
            case .connecting, .live, .reconnecting: return .pauseAndEnd
            }
        }

        let title = captionsOnly ? "Live Captions" : "Live Translation"
        guard account.email != nil else { return .blocked("Sign in to RayNeo to use \(title).") }
        guard connection.ready else { return .blocked("Connect your glasses to use \(title).") }
        if captionsOnly && account.voice == nil { return .blocked("Choose a voice language.") }
        guard speech.preferences.permits(captionsOnly: captionsOnly) else {
            return .blocked("Turn on Allow \(title) to get started.")
        }
        guard info.model != nil, info.supportsTranslation else {
            return .blocked("Waiting for \(title) support from your glasses.")
        }
        guard info.microphone == true else { return .blocked("Allow access to the glasses microphone.") }
        return microphoneControls(for: .captions)
    }

    public var answerControls: SessionControls {
        switch answers.phase {
        case .idle: break
        case .listening: return .pauseAndEnd
        case .paused: return .resumeAndEnd
        case .confirming, .waitingForGlasses, .connecting, .reconnecting, .checkingSession: return .endOnly
        }
        guard account.email != nil else { return .blocked("Sign in to RayNeo to get suggested answers.") }
        guard connection.ready else { return .blocked("Connect your glasses to start a conversation.") }
        guard answers.permitted else { return .blocked("Turn on Allow Conversation Assist.") }
        guard info.model != nil, info.supportsAnswers else {
            return .blocked("Waiting for your glasses to confirm support.")
        }
        guard info.microphone == true else { return .blocked("Allow access to the glasses microphone.") }
        return microphoneControls(for: .answers)
    }

    public var recordingControls: SessionControls {
        switch recording.phase {
        case .idle: break
        case .recording: return .pauseAndEnd
        case .paused: return .resumeAndEnd
        case .preparing, .starting, .pausing, .resuming: return .endOnly
        case .stopping: return .ending
        }
        guard connection.ready else { return .blocked("Connect your glasses to record.") }
        if info.microphone == false { return .blocked("Turn on the glasses microphone in Settings to record.") }
        guard info.microphone == true, info.apps.contains(where: { $0.split(separator: ".").last == "recorder" }) else {
            return .blocked("Waiting for the recorder and microphone settings.")
        }
        return microphoneControls(for: .recording)
    }

    public func scriptControls(for mode: PromptMode = .manual) -> SessionControls {
        switch prompt.phase {
        case .idle:
            guard connection.ready else { return .blocked("Connect your glasses to send this script.") }
            guard mode == .followSpeech else { return .start }
            if let reason = scriptVoiceRequirement { return .blocked(reason) }
            return microphoneControls(for: .teleprompter)
        case .playing: return .pauseAndEnd
        case .paused: return .resumeAndEnd
        case .checking, .opening, .transferring, .starting, .pausing, .resuming: return .endOnly
        case .stopping: return .ending
        }
    }

    var scriptVoiceRequirement: String? {
        guard account.email != nil, account.voice != nil else {
            return "Sign in and choose a voice language to follow speech."
        }
        guard info.microphone == true, info.model != nil else {
            return "Allow microphone access on your glasses."
        }
        return nil
    }
}

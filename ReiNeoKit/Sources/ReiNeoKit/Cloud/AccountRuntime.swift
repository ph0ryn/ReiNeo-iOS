import Foundation

public struct AccountState: Equatable, Sendable {
    public internal(set) var configured = false
    public internal(set) var email: String?
    public internal(set) var languages: [VoiceLanguage] = []
    public internal(set) var voiceOverride: String?
    public internal(set) var languageIssue: String?

    public var voiceOptions: [String] {
        languages.isEmpty ? ["en-US", "ja-JP", "zh-CN"] : languages.map(\.languageCode)
    }

    public var voice: String? {
        voiceOverride ?? languages.first(where: \.selected)?.languageCode
    }
}

extension GlassesRuntime {
    func restoreAccount() async {
        defer {
            restoringAccount = false
            drainWakes()
        }
        state.account.voiceOverride = defaults.string(forKey: "speech.voiceLanguage")
        do {
            try await cloud.restore()
            state.account.configured = await cloud.configured
            state.account.email = await cloud.email
            if state.account.email == nil { revokeCloudPermissions() }
            drainWakes()
            if !speechCapabilities.isEmpty { announceCapabilities() }
            publish()
            if state.account.email != nil { await refreshVoiceLanguages() }
        } catch {
            report("Couldn’t load the RayNeo account. " + error.localizedDescription)
        }
    }

    public func importClient(_ bytes: Data) async throws {
        try await cloud.install(bytes)
        state.account.configured = true
        publish()
    }

    public func login(email: String, password: String) async throws {
        try await cloud.login(email: email, password: password)
        revokeCloudPermissions()
        state.account.email = await cloud.email
        announceCapabilities()
        publish()
        Task { await refreshVoiceLanguages() }
    }

    private func revokeCloudPermissions() {
        wakes.removeAll { $0.feature != .recording }
        revokeSpeechPermission()
        if state.answers.permitted { allowAnswers(false) }
        if state.rewind.permitted { allowRewind(false) }
        if state.muse.voiceAllowed { allowMuseVoice(false) }
        if state.lifeLog.permitted { allowLifeLog(false) }
        stopCloudSpeech(notify: true)
    }

    public func logout() async throws {
        revokeCloudPermissions()
        try await cloud.logout()
        revokeCloudPermissions()
        state.account.email = nil
        state.account.languages = []
        state.account.languageIssue = nil
        announceCapabilities()
        publish()
    }

    public func refreshVoiceLanguages() async {
        guard let email = state.account.email else { return }
        do {
            let options = try await cloud.voiceLanguages()
            guard state.account.email == email else { return }
            state.account.languages = options
            state.account.languageIssue = nil
        } catch {
            guard state.account.email == email else { return }
            state.account.languageIssue = "Voice languages couldn’t be loaded. " + error.localizedDescription
        }
        publish()
    }

    public func selectVoice(_ choice: String?) {
        if let choice, !state.account.voiceOptions.contains(choice) {
            report("That voice language is unavailable.")
            return
        }
        state.account.voiceOverride = choice
        defaults.set(choice, forKey: "speech.voiceLanguage")
        publish()
    }
}

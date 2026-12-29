import Foundation

public struct LifeLogState: Sendable, Equatable {
    public enum Phase: Sendable, Equatable { case idle, connecting, transcribing, finishing }
    public internal(set) var permitted = false
    public internal(set) var pending: Bool?
    public internal(set) var phase: Phase = .idle
    public internal(set) var text = ""
    public internal(set) var issue: String?
    public internal(set) var delay = 2
}

extension GlassesRuntime {
    private static let lifeLogKey = "lifeLog.authorizedGlasses"

    func restoreLifeLog(for peer: UUID) {
        state.lifeLog.permitted = UserDefaults.standard.string(forKey: Self.lifeLogKey) == peer.uuidString
    }

    public func allowLifeLog(_ enabled: Bool) {
        if enabled {
            guard let peer = device?.peer.id, state.connection.ready, state.account.email != nil else {
                lifeLogIssue("Connect your glasses and sign in to RayNeo first.")
                return
            }
            UserDefaults.standard.set(peer.uuidString, forKey: Self.lifeLogKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.lifeLogKey)
            cancelWake(.lifeLog)
            if state.lifeLog.pending == true { cancelLifeLogChange() }
            endLifeLog(notify: true)
        }
        state.lifeLog.permitted = enabled
        state.lifeLog.issue = nil
        publish()
    }

    func lifeLogIssue(_ reason: String) {
        state.lifeLog.issue = reason
        log(reason)
        publish()
    }

    var lifeLogBlocker: String? {
        guard state.lifeLog.permitted else { return "Allow transcription in Life Log first." }
        guard state.account.email != nil else { return "Sign in to RayNeo for Life Log." }
        guard state.account.voice != nil else { return "Choose a voice language in Settings." }
        guard state.info.model != nil else { return "Wait for your glasses to report their settings." }
        guard state.info.microphone == true else { return "Allow microphone access on your glasses." }
        return nil
    }

    public func setLifeLog(_ enabled: Bool, delay: Int) {
        guard state.connection.ready, let device, state.lifeLog.pending == nil else { return }
        guard (1...60).contains(delay) else {
            lifeLogIssue("Choose a delay between 1 and 60 seconds.")
            return
        }
        if enabled, let reason = lifeLogBlocker {
            lifeLogIssue(reason)
            return
        }
        state.lifeLog.issue = nil
        state.lifeLog.delay = delay
        state.lifeLog.pending = enabled
        if enabled {
            do {
                guard let number = send(15, try LifeLogWire.guide().encoded) else { throw WireError.malformed }
                lifeLogGuide = number
            } catch {
                cancelLifeLogChange()
                lifeLogIssue("Couldn’t send the Life Log permission notice.")
                return
            }
        } else {
            endLifeLog(notify: true)
            sendLifeLogSwitch(false)
        }
        let id = device.id
        lifeLogCheck = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            await self?.expireLifeLogChange(id)
        }
        publish()
    }

    func acknowledgeGuide(_ number: UInt16) {
        guard lifeLogGuide == number, state.lifeLog.pending == true else { return }
        lifeLogGuide = nil
        if let reason = lifeLogBlocker {
            cancelLifeLogChange()
            lifeLogIssue(reason)
            return
        }
        sendLifeLogSwitch(true)
    }

    private func sendLifeLogSwitch(_ enabled: Bool) {
        do {
            let change = try LifeLogWire.change(enabled, delay: state.lifeLog.delay)
            guard send(15, change.encoded) != nil else { throw WireError.malformed }
        } catch {
            cancelLifeLogChange()
            lifeLogIssue("Couldn’t send the Life Log setting.")
        }
    }

    func receiveLifeLogSetting(_ message: Message) throws {
        let body = try message.object()
        guard let payload = try body.nested("payload") else { return }
        switch body["cmd"] as? String {
        case "life_log_switch":
            guard let enabled = payload.flag("value") else { throw WireError.malformed }
            if let pending = state.lifeLog.pending, pending == enabled || payload["mode"] as? Int == 1 {
                cancelLifeLogChange()
                if pending != enabled { lifeLogIssue("The switch changed on your glasses.") }
            }
            if !enabled { endLifeLog(notify: true) }
        case "life_log_switch_result":
            guard state.lifeLog.pending != nil, lifeLogGuide == nil, let code = payload["value"] as? Int, code != 0
            else {
                return
            }
            cancelLifeLogChange()
            lifeLogIssue(LifeLogWire.switchError(code))
        default: return
        }
    }

    private func expireLifeLogChange(_ id: UUID) {
        guard !Task.isCancelled, device?.id == id, state.lifeLog.pending != nil else { return }
        cancelLifeLogChange()
        lifeLogIssue("The glasses didn’t confirm the Life Log switch.")
    }

    func cancelLifeLogChange() {
        lifeLogCheck?.cancel()
        lifeLogCheck = nil
        lifeLogGuide = nil
        state.lifeLog.pending = nil
    }
}

import Foundation

public struct LifeLogState: Sendable, Equatable {
    public enum Phase: Sendable, Equatable { case idle, connecting, transcribing, finishing }
    public internal(set) var pending: Bool?
    public internal(set) var phase: Phase = .idle
    public internal(set) var text = ""
    public internal(set) var issue: String?
    public internal(set) var delay = 2
    var lastReportedEnabled = false
}

extension GlassesState {
    /// Display only. A previous connection's setting must not block a new session.
    public var lifeLogSwitchOn: Bool {
        lifeLog.phase != .idle || (info.lifeLog ?? lifeLog.lastReportedEnabled)
    }

    var lifeLogSwitchedOff: Bool { info.lifeLog == false || lifeLog.pending == false }

    public var lifeLogBlocker: String? {
        guard account.email != nil else { return "Sign in to RayNeo for Life Log." }
        guard account.voice != nil else { return "Choose a voice language in Settings." }
        guard info.model != nil else { return "Wait for your glasses to report their settings." }
        guard info.microphone == true else { return "Turn on the glasses microphone for Life Log." }
        return nil
    }
}

extension GlassesRuntime {
    static let lifeLogSwitchKey = "lifeLog.lastReportedEnabled"

    func lifeLogIssue(_ reason: String) {
        state.lifeLog.issue = reason
        log(reason)
        publish()
    }

    public func setLifeLog(_ enabled: Bool, delay: Int) {
        guard state.connection.ready, let device, state.lifeLog.pending == nil else { return }
        guard (1...60).contains(delay) else {
            lifeLogIssue("Choose a delay between 1 and 60 seconds.")
            return
        }
        if enabled, let reason = state.lifeLogBlocker {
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
                lifeLogIssue("Couldn’t send the Life Log setup message.")
                return
            }
        } else {
            stopLifeLog()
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
        if let reason = state.lifeLogBlocker {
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
            saveLifeLogSwitch(enabled)
            if let pending = state.lifeLog.pending, pending == enabled || payload["mode"] as? Int == 1 {
                cancelLifeLogChange()
                if pending != enabled { lifeLogIssue("The switch changed on your glasses.") }
            }
            if !enabled { stopLifeLog() }
        case "life_log_switch_result":
            guard let pending = state.lifeLog.pending, lifeLogGuide == nil, let code = payload.integer("value")
            else { return }
            cancelLifeLogChange()
            if code == 0 {
                state.info.lifeLog = pending
                saveLifeLogSwitch(pending)
            } else {
                lifeLogIssue(LifeLogWire.switchError(code))
            }
        default: return
        }
    }

    private func saveLifeLogSwitch(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.lifeLogSwitchKey)
        state.lifeLog.lastReportedEnabled = enabled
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

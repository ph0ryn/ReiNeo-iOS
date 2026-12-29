import Foundation

public struct MuseState: Equatable, Sendable {
    public enum Voice: Equatable, Sendable { case idle, listening, transcribing }
    public enum Pending: Equatable, Sendable {
        case token
        case pairing(Bool)
    }

    public internal(set) var allowed = false
    public internal(set) var voiceAllowed = false
    public internal(set) var voice: Voice = .idle
    public internal(set) var voiceIssue: String?
    public internal(set) var ready = false
    public internal(set) var status: UInt8?
    public internal(set) var tokenSaved: Bool?
    public internal(set) var paired: Bool?
    public internal(set) var pairingMode: Bool?
    public internal(set) var online: Bool?
    public internal(set) var pending: Pending?
    public internal(set) var openStreams = 0
    public internal(set) var issue: String?
}

extension GlassesInfo {
    public var supportsMuse: Bool { supports("small.muse.main", minimum: [1, 0, 0, 0]) }
}

final class MuseLink {
    let id = UUID()
    var network: Task<Void, Never>?
    var expiry: Task<Void, Never>?
    var streams: [UInt32: MuseTunnel] = [:]

    deinit {
        network?.cancel()
        expiry?.cancel()
        for pipe in streams.values { pipe.stop() }
    }
}

extension GlassesRuntime {
    private static let musePeerKey = "muse.authorizedGlasses"

    func restoreMuse(for peer: UUID) {
        state.muse.allowed = defaults.string(forKey: Self.musePeerKey) == peer.uuidString
        state.muse.voiceAllowed =
            state.muse.allowed && defaults.string(forKey: Self.museVoiceKey) == peer.uuidString
    }

    public func allowMuse(_ allowed: Bool) {
        defer { publish() }
        if allowed {
            guard let device, device.isReady, device.peer.id == registeredPeer, state.info.supportsMuse else {
                state.muse.issue = "Connect glasses that support Muse first."
                return
            }
            defaults.set(device.peer.id.uuidString, forKey: Self.musePeerKey)
            state.muse.allowed = true
            activateMuseIfAllowed()
        } else {
            defaults.removeObject(forKey: Self.musePeerKey)
            allowMuseVoice(false)
            if museLink != nil {
                if state.muse.pairingMode == true || state.muse.pending == .pairing(true) {
                    sendMuse(.pairing(false))
                }
                sendMuse(.enabled(false))
            }
            state.muse.allowed = false
            disconnectMuse()
        }
        announceCapabilities()
    }

    func activateMuseIfAllowed() {
        if museLink != nil && !state.info.supportsMuse {
            disconnectMuse()
            return
        }
        guard state.muse.allowed, state.info.supportsMuse, state.connection.ready,
            registeredPeer == device?.peer.id, museLink == nil
        else { return }
        let link = MuseLink()
        museLink = link
        state.muse.issue = nil
        sendMuse(.enabled(true))
        refreshMuse()
        if let pendingMuseReady { receiveMuse(.ready(true), on: pendingMuseReady) }
        link.network = Task { [weak self, id = link.id, changes = museConnector.network()] in
            for await online in changes {
                guard !Task.isCancelled, let self else { break }
                await self.updateMuseNetwork(online, id: id)
            }
        }
    }

    private func updateMuseNetwork(_ online: Bool, id: UUID) {
        guard museLink?.id == id, state.muse.online != online else { return }
        let old = state.muse.online
        state.muse.online = online
        if !online {
            endMuseVoice(.network)
            closeMuseStreams()
            state.muse.ready = false
            sendMuse(.offline)
        } else if old == false {
            sendMuse(.enabled(true))
            sendMuse(.getStatus)
        }
        publish()
    }

    public func refreshMuse() {
        guard museLink != nil, state.muse.pending == nil else { return }
        sendMuse(.getStatus)
        sendMuse(.getTokenStatus)
        sendMuse(.getPairingMode)
    }

    public func saveMuseToken(_ token: String) {
        guard active, let museLink, state.muse.pending == nil else { return }
        let packet = Muse.token(token.trimmingCharacters(in: .whitespacesAndNewlines))
        guard (try? packet.encoded()) != nil else {
            state.muse.issue = "Enter the full SDK token from Muse."
            publish()
            return
        }
        beginMuseChange(.token, sending: packet, link: museLink)
    }

    public func setMusePairing(_ enabled: Bool) {
        guard active, let museLink, state.muse.pending == nil else { return }
        guard !enabled || state.muse.tokenSaved == true else {
            state.muse.issue = "Save a Muse SDK token on the glasses first."
            publish()
            return
        }
        beginMuseChange(.pairing(enabled), sending: .pairing(enabled), link: museLink)
    }

    private func beginMuseChange(_ change: MuseState.Pending, sending message: Muse, link: MuseLink) {
        guard sendMuse(message) != nil else { return }
        state.muse.issue = nil
        state.muse.pending = change
        link.expiry = Task { [weak self, id = link.id] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            await self?.museChangeExpired(id)
        }
        publish()
    }

    private func museChangeExpired(_ id: UUID) {
        guard !Task.isCancelled, museLink?.id == id, state.muse.pending != nil else { return }
        finishMuseChange("The glasses didn’t confirm this change. Check their status before trying again.")
        refreshMuse()
        publish()
    }

    private func finishMuseChange(_ issue: String? = nil) {
        museLink?.expiry?.cancel()
        state.muse.pending = nil
        state.muse.issue = issue
    }

    func disconnectMuse() {
        pendingMuseReady = nil
        endMuseVoice()
        rejectedMuseVoice = nil
        closeMuseStreams()
        museLink = nil
        state.muse = MuseState(allowed: state.muse.allowed, voiceAllowed: state.muse.voiceAllowed)
    }

    var preferredMuseLink: Link { state.mfiVerified ? .mfi : .ble }

    @discardableResult
    func sendMuse(_ message: Muse, on route: Link? = nil, tracking: Bool = false) -> UInt16? {
        let link = route ?? preferredMuseLink
        do {
            return send(
                28, try message.encoded(), on: link, needsAck: tracking && link == .ble,
                trackAccessoryWrite: tracking && link == .mfi)
        } catch {
            state.muse.issue = "Couldn’t send a Muse message."
            return nil
        }
    }

    func receiveMuse(_ message: Muse, on link: Link) {
        guard state.muse.allowed else { return }
        guard museLink != nil else {
            if case .ready(let ready) = message { pendingMuseReady = ready ? link : nil }
            return
        }
        switch message {
        case .ready(let ready):
            pendingMuseReady = nil
            if ready && state.muse.online != false {
                state.muse.ready = sendMuse(.readyAck, on: link) != nil
            } else {
                state.muse.ready = false
                endMuseVoice()
                closeMuseStreams()
                if ready { sendMuse(.offline, on: link) }
            }
        case .status(let enabled, let status):
            state.muse.status = status
            if enabled == false {
                state.muse.ready = false
                endMuseVoice()
                closeMuseStreams()
            }
        case .tokenStatus(let token, let pairing):
            if state.muse.pending != .token { state.muse.tokenSaved = token == 0 }
            state.muse.paired = pairing == 0
        case .tokenResult(let code):
            guard state.muse.pending == .token else { return }
            if code != 3 { state.muse.tokenSaved = code == 0 }
            if code == 0 {
                finishMuseChange()
                sendMuse(.getTokenStatus)
            } else {
                finishMuseChange(
                    code == 1 ? "The glasses rejected the SDK token." : "Token storage wasn’t confirmed.")
            }
        case .pairingStatus(let code):
            guard code == 0 || code == 1 else { return }
            state.muse.pairingMode = code == 0
            if state.muse.pending == .pairing(code == 0) { finishMuseChange() }
        case .pairingResult(let code):
            if code <= 2 { state.muse.paired = code == 0 }
            if code == 0 {
                if case .pairing = state.muse.pending { finishMuseChange() }
                sendMuse(.getTokenStatus)
                sendMuse(.getPairingMode)
            } else {
                state.muse.issue = "Muse pairing wasn’t confirmed (code \(code))."
            }
        case .voice:
            receiveMuseVoice(message, legacy: false, on: link)
        case .reset:
            endMuseVoice()
        case .open, .close, .data, .error:
            handleMuseStream(message, on: link)
        default: break
        }
    }
}

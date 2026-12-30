import Foundation

public struct NavigationState: Sendable, Equatable {
    public internal(set) var id: UUID?
    public internal(set) var phase: NavigationPhase = .idle
    public internal(set) var route: WalkingRoute?
    public internal(set) var instruction: WalkInstruction?
    public internal(set) var arrived: UUID?
    public internal(set) var issue: String?
}

extension GlassesInfo {
    public var supportsNavigation: Bool {
        supports("small.navigation.main", minimum: [1, 0, 0, 0])
    }
}

enum WalkLocationEvent: Sendable {
    case ready
    case fix(WalkingFix)
    case unavailable(String)
}

/// Owned by the runtime. The walk and its location subscription survive a short transport outage.
/// Tile requests, on the other hand, are tied to exactly one authenticated transport session.
final class WalkSession {
    let id = UUID()
    let peer: UUID
    let route: WalkingRoute
    private let source: RouteTiles
    let scene: [Message]
    var handshake: NavigationHandshake
    var guidance: WalkingGuidance
    private var output = GuidanceOutput()
    private let deadline = SessionDeadline()
    private var updates: Task<Void, Never>?
    private var lastRefresh: ContinuousClock.Instant?
    private(set) var tiles: TileSession?

    init(route: WalkingRoute, peer: UUID) throws {
        self.peer = peer
        self.route = route
        let identity = try RouteIdentity(sid: id.uuidString)
        let area = Locale.current.region?.identifier ?? ""
        let region = area.wholeMatch(of: /[A-Z]{2}/) != nil ? area : "US"
        handshake = try NavigationHandshake(
            identity: identity, destination: route.name, locale: "en-\(region)", region: region)
        guidance = WalkingGuidance(route: route)
        source = RouteTiles(route: route)
        scene = try route.fragments(identity: identity)
    }

    func disconnect() {
        tiles = nil
        lastRefresh = nil
        handshake.disconnected()
    }

    func reconnect(at now: ContinuousClock.Instant) throws -> [Message] {
        guard let end = deadline.end, now < end else { return try handshake.expire() }
        return try handshake.reconnected()
    }

    func watchPhase(in runtime: GlassesRuntime) {
        deadline.cancel()
        updates?.cancel()
        updates = nil
        let phase = handshake.phase
        if phase == .guiding {
            updates = Task { [weak runtime, id] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let runtime else { return }
                    await runtime.checkWalk(id, phase: phase)
                }
            }
        } else if let timeout = phase.timeout {
            deadline.arm(after: timeout) { [weak runtime, id] in
                await runtime?.checkWalk(id, phase: phase)
            }
        }
    }

    func shouldRefresh(_ message: Message, at now: ContinuousClock.Instant = .now) throws -> Bool {
        guard handshake.phase == .guiding, message.type == 0x32 || message.type == 0x38,
            message.data.isEmpty, message.version == 1
        else { return false }
        let body = try message.object()
        guard body["sid"] as? String == handshake.sid, body["reason"] as? String == "GUIDANCE_STALE"
        else { return false }
        if let lastRefresh, now - lastRefresh < .seconds(1) { return false }
        lastRefresh = now
        return true
    }

    func directions(force: Bool) throws -> (WalkInstruction, [Message]) {
        let instruction = guidance.current(now: .now)
        let messages = try output.messages(
            instruction, profile: handshake.profile, instant: .now, force: force,
            reportOffRoute: handshake.offRouteSupported)
        return (instruction, messages)
    }

    func tileSession(for connection: UUID, in runtime: GlassesRuntime) -> TileSession {
        if let tiles, tiles.connection == connection { return tiles }
        let session = TileSession(walk: id, connection: connection, source: source, runtime: runtime)
        tiles = session
        return session
    }

    func close() {
        updates?.cancel()
        deadline.cancel()
        tiles = nil
    }

    deinit { updates?.cancel() }
}

extension GlassesRuntime {
    public func startWalk(_ route: WalkingRoute) {
        guard walk == nil else { return }
        defer { publish() }
        guard active, state.connection.ready, let device, state.info.supportsNavigation else {
            state.navigation = NavigationState(issue: "Connect compatible glasses and start the walk on iPhone.")
            return
        }
        do {
            let session = try WalkSession(route: route, peer: device.peer.id)
            walk = session
            state.navigation = NavigationState(id: session.id, phase: .authorizing, route: route)
            request(.startLocation(session.id))
        } catch {
            state.navigation = NavigationState(issue: "Couldn’t prepare this route for your glasses.")
        }
    }

    public func stopWalk() {
        guard let walk else { return }
        do { try sendNavigation(walk.handshake.stop()) } catch { log("Couldn’t send the end of navigation") }
        finishWalk()
        publish()
    }

    public func confirmWalk(_ proceed: Bool, id: UUID) {
        guard let walk, id == walk.id, case .confirming = state.navigation.phase else { return }
        do { try transition(walk, sending: walk.handshake.confirm(proceed)) } catch { abortWalk() }
        publish()
    }

    func receiveLocation(_ update: WalkLocationEvent, id: UUID) {
        guard let walk, walk.id == id else { return }
        do {
            switch update {
            case .ready:
                guard state.navigation.phase == .authorizing else { return }
                try transition(walk, sending: [walk.handshake.query()])
            case .fix(let fix):
                guard state.navigation.phase != .authorizing, walk.guidance.update(fix, now: .now) else { return }
                if walk.handshake.phase == .guiding { try guide(walk) }
            case .unavailable(let reason):
                abortWalk(issue: reason)
            }
        } catch { abortWalk() }
    }

    func receiveNavigation(_ message: Message) throws {
        guard let walk, state.navigation.phase != .authorizing, device?.peer.id == walk.peer else { return }
        if [0x67, 0x69, 0x6a, 0x6b].contains(message.type) {
            guard walk.handshake.phase == .guiding, let connection = device?.id else { return }
            try sendNavigation(walk.tileSession(for: connection, in: self).receive(message))
            return
        }
        let commands = try walk.handshake.receive(message)
        do {
            try transition(walk, sending: commands)
            if try walk.shouldRefresh(message) { try guide(walk, force: true) }
        } catch { abortWalk() }
    }

    func disconnectWalk() {
        guard let walk else { return }
        walk.disconnect()
        state.navigation.instruction = nil
        do { try transition(walk, sending: []) } catch { abortWalk() }
    }

    func reconnectWalk(to peer: UUID, at now: ContinuousClock.Instant = .now) {
        guard let walk, walk.handshake.phase == .reconnecting else { return }
        guard walk.peer == peer else {
            finishWalk(issue: "Another pair of glasses connected.")
            return
        }
        do { try transition(walk, sending: walk.reconnect(at: now)) } catch { abortWalk() }
    }

    func sendNavigation(_ messages: [Message]) throws {
        let link: Link = state.mfiVerified ? .mfi : .ble
        for message in messages {
            guard send(32, message.encoded, on: link, needsAck: false) != nil else { throw WireError.truncated }
        }
    }

    private func transition(_ walk: WalkSession, sending commands: [Message]) throws {
        let previous = state.navigation.phase
        let phase = walk.handshake.phase
        try sendNavigation(commands)
        guard phase != previous else { return }
        if case .confirming(let conflict) = previous, phase == .guiding || phase == .preparing {
            switch conflict {
            case 6: stopRecording()
            case 7: stopScript()
            case 8: stopAnswers()
            case 9: stopTranslation()
            case 54: endMuseVoice(.invalid)
            default: break
            }
        }
        state.navigation.phase = phase
        if phase == .idle {
            finishWalk(issue: walk.handshake.issue)
            return
        }
        walk.watchPhase(in: self)
        if phase == .guiding {
            try sendNavigation(walk.scene)
            try guide(walk, force: true)
        }
    }

    fileprivate func checkWalk(_ id: UUID, phase: NavigationPhase) {
        guard !Task.isCancelled, let walk, walk.id == id, walk.handshake.phase == phase else { return }
        let previous = state.navigation
        do {
            if phase == .guiding {
                try guide(walk)
            } else {
                try transition(walk, sending: walk.handshake.expire())
            }
        } catch { abortWalk() }
        if state.navigation != previous { publish() }
    }

    private func guide(_ walk: WalkSession, force: Bool = false) throws {
        let (instruction, messages) = try walk.directions(force: force)
        state.navigation.instruction = instruction
        try sendNavigation(messages)
        if instruction.state == .arrived {
            try sendNavigation(walk.handshake.stop(reason: 4))
            finishWalk()
            state.navigation.arrived = walk.route.id
        }
    }

    private func abortWalk(issue: String = "Couldn’t update navigation on the glasses.") {
        guard let walk else { return }
        do { try sendNavigation(walk.handshake.stop(reason: 5)) } catch {
            log("Couldn’t notify the glasses of a navigation error")
        }
        finishWalk(issue: issue)
    }

    private func finishWalk(issue: String? = nil) {
        guard let walk else { return }
        walk.close()
        request(.stopLocation(walk.id))
        self.walk = nil
        state.navigation = NavigationState(issue: issue)
    }
}

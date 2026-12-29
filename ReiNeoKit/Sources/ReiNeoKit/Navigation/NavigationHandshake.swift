import Foundation

public enum NavigationPhase: Equatable, Sendable {
    case idle, authorizing, checking, starting, preparing
    case confirming(Int)
    case guiding
    case reconnecting, checkingRecovery, verifying, recovering

    var timeout: Duration? {
        switch self {
        case .checking, .checkingRecovery: .seconds(2)
        case .starting, .preparing, .confirming, .verifying, .recovering: .seconds(20)
        case .reconnecting: .seconds(60)
        case .idle, .authorizing, .guiding: nil
        }
    }
}

struct NavigationHandshake {
    let profile: NavigationProfile
    let destination: String
    private(set) var phase = NavigationPhase.checking
    private(set) var offRouteSupported = false
    private(set) var issue: String?
    private var ready = false
    private var sameSession = false

    init(identity: RouteIdentity, destination: String, locale: String, region: String) throws {
        profile = try NavigationProfile(identity: identity, locale: locale, region: region)
        let name = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...96).contains(name.utf8.count) else { throw WalkingRouteError.name }
        self.destination = name
    }

    var sid: String { profile.identity.sid }
    func query() throws -> Message { try profile.query() }

    mutating func disconnected() {
        ready = false
        sameSession = false
        offRouteSupported = false
        switch phase {
        case .guiding, .verifying, .checkingRecovery, .recovering: phase = .reconnecting
        case .idle, .reconnecting: break
        default:
            phase = .idle
            issue = "Your glasses disconnected before the walk could start."
        }
    }

    mutating func reconnected() throws -> [Message] {
        guard phase == .reconnecting else { return [] }
        phase = .checkingRecovery
        return [try query()]
    }

    mutating func confirm(_ proceed: Bool) throws -> [Message] {
        guard case .confirming = phase else { return [] }
        phase = proceed ? (ready ? .guiding : .preparing) : .idle
        return [
            try Message(
                type: 0x25, object: ["sid": sid, "confirm_type": 1, "status": proceed ? "confirm" : "cancel"])
        ]
    }

    mutating func stop(reason: Int = 2) throws -> [Message] {
        if case .confirming = phase { return try confirm(false) }
        defer { phase = .idle }
        switch phase {
        case .starting, .preparing, .guiding, .recovering:
            return [try Message(type: 3, object: ["sid": sid, "reason_code": reason])]
        default: return []
        }
    }

    mutating func expire() throws -> [Message] {
        guard phase.timeout != nil else { return [] }
        issue = "The glasses didn’t confirm navigation in time."
        return try stop(reason: 5)
    }

    mutating func receive(_ message: Message) throws -> [Message] {
        guard phase != .idle, phase != .reconnecting, message.version == 1,
            message.mode <= 2, message.mode != 0 || message.sequence == 0, message.data.isEmpty
        else { return [] }
        let body = try message.object()
        if message.type == 0x31 {
            guard phase == .checking || phase == .checkingRecovery, profile.supported(body) else { return [] }
            offRouteSupported = body.flag("supports_off_route_status") == true
            if phase == .checking {
                phase = .starting
                return [try profile.start(destination: destination)]
            }
            phase = .verifying
            return try resumeIfReady()
        }
        if message.type == 0x32 { return try receiveStatus(body) }
        guard body["sid"] as? String == sid else { return [] }
        switch message.type {
        case 2 where phase == .starting:
            guard let code = body["code"] as? Int else { throw WireError.malformed }
            if [6, 7, 8, 9, 53, 54].contains(code) {
                phase = .confirming(code)
                return []
            }
            guard code == 0 else {
                issue = Self.rejection(code)
                phase = .idle
                return []
            }
            guard profile.matches(body, ready: false) else {
                issue = "Your glasses accepted a different map or travel mode."
                return try stop(reason: 5)
            }
            phase = ready ? .guiding : .preparing
        case 4:
            guard phase != .checking, profile.matches(body, ready: true) else { return [] }
            ready = true
            if phase == .preparing { phase = .guiding }
            return try resumeIfReady()
        case 0x25:
            guard body["confirm_type"] as? Int == 1,
                let value = body["status"] as? String, value == "confirm" || value == "cancel"
            else { return [] }
            return try confirm(value == "confirm")
        case 0x24 where phase == .recovering:
            guard message.mode == 0, message.sequence == 0, profile.identity.matches(body),
                body["engine_profile"] as? String == NavigationProfile.engine,
                body["recovery_profile"] as? String == NavigationProfile.recovery,
                let code = body["code"] as? Int
            else { return [] }
            if code != 0 {
                phase = .idle
                issue = "The glasses couldn’t resume this route."
            } else if let flag = body["new_frame_required"] as? NSNumber,
                CFGetTypeID(flag) == CFBooleanGetTypeID()
            {
                phase = .guiding
            }
        case 3:
            phase = .idle
        case 0x40:
            guard let code = body["code"] as? Int, let failed = body["failed_type"] as? Int,
                [0x01, 0x23, 0x3c, 0x34].contains(failed)
            else { return [] }
            issue = "The glasses rejected a navigation update (code \(code))."
            return try stop(reason: 5)
        default: break
        }
        return []
    }

    private mutating func resumeIfReady() throws -> [Message] {
        guard ready, sameSession, phase == .verifying else { return [] }
        phase = .recovering
        return [try profile.resume()]
    }

    private mutating func receiveStatus(_ body: [String: Any]) throws -> [Message] {
        let reason = body["reason"] as? String
        if reason == "GLASSES_REBOOTED" {
            phase = .idle
            issue = "Your glasses restarted. Start the walk again."
            return []
        }
        guard reason != "ROUTE_CHANGED" && reason != "ROUTE_CHANGE_READY" else { return [] }
        let id = body["sid"] as? String
        switch body["state"] as? String {
        case "NAVIGATING", "RECOVERING":
            guard let id, !id.isEmpty else { return [] }
            if id != sid {
                if phase != .guiding {
                    phase = .idle
                    issue = "Another route is open on your glasses."
                }
                return []
            }
            sameSession = true
            return try resumeIfReady()
        case "STOPPED", "IDLE":
            if phase == .guiding || phase == .recovering || phase == .verifying || phase == .checkingRecovery,
                id == nil || id == "" || id == sid
            {
                phase = .idle
            }
        default: break
        }
        return []
    }

    private static func rejection(_ code: Int) -> String {
        switch code {
        case 2: "Charge your glasses before starting a walk."
        case 4: "Open the temples of your glasses to start the walk."
        case 5: "Turn off Focus on your glasses first."
        case 10: "Another route is open on your glasses."
        case 12: "Wait for the glasses update to finish."
        case 36: "Your glasses don’t support this navigation format."
        default: "Your glasses couldn’t start navigation (code \(code))."
        }
    }
}

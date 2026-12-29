import Foundation

struct GuidanceOutput {
    private var guidanceSequence = 0
    private var positionSequence = 0
    private var statusSequence = 0
    private var previous: WalkInstruction?
    private var lastSent: ContinuousClock.Instant?
    private var lastOffRoute: Bool?

    mutating func messages(
        _ current: WalkInstruction, profile: NavigationProfile, instant: ContinuousClock.Instant,
        force: Bool = false, reportOffRoute: Bool = false
    ) throws -> [Message] {
        let changed =
            previous?.state != current.state || previous?.turn != current.turn || previous?.next != current.next
        if !force, !changed, let lastSent, instant - lastSent < .seconds(1) { return [] }
        let identity = profile.identity
        let arriving = current.state == .arrived
        let matched = current.state == .following || arriving
        let weak = current.state == .waiting || current.state == .weak
        var body = identity.json.merging(profile.presentation) { existing, _ in existing }
        body["guidance_seq"] = guidanceSequence + 1
        body["nav_state"] = arriving ? 4 : matched ? 1 : 0
        body["maneuver"] = current.turn.rawValue
        body["next_maneuver"] = current.next.rawValue
        body["roundabout_exit"] = 0
        body["speed_mps_x100"] = current.speedHundredths
        body["next_action_distance_m"] = current.toTurn
        body["route_remain_distance_m"] = current.remaining
        body["eta_seconds"] = current.eta
        body["current_road_name"] = ""
        body["next_road_name"] = ""
        body["instruction"] = current.instruction
        body["gps_signal_weak"] = weak
        body["arrival"] = arriving
        body["valid_for_ms"] = 3000
        var result = [try Message(type: 0x34, object: body)]
        if let point = current.point {
            var location = identity.json
            location["position_seq"] = positionSequence + 1
            location["latitude_e6"] = point.latitudeE6
            location["longitude_e6"] = point.longitudeE6
            location["heading_deg_x100"] = current.headingHundredths
            location["speed_mps_x100"] = current.speedHundredths
            location["accuracy_cm"] = current.accuracyCM
            location["matched_to_route"] = matched
            location["valid_for_ms"] = 3000
            result.append(try Message(type: 0x3f, object: location))
            positionSequence += 1
        }
        if reportOffRoute, !weak, !arriving, force || lastOffRoute != !matched {
            statusSequence += 1
            result.append(
                try Message(
                    type: 0x33,
                    object: [
                        "sid": identity.sid, "scope": "NAVIGATION_STATUS",
                        "state": matched ? "ON_ROUTE" : "OFF_ROUTE", "status_seq": statusSequence,
                    ]))
            lastOffRoute = !matched
        }
        guidanceSequence += 1
        previous = current
        lastSent = instant
        return result
    }
}

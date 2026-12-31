import Foundation

struct WalkingFix: Equatable, Sendable {
    let position: WalkingPosition
    var point: GeoPoint { position.point }
    let time: Date
    let accuracy: Double
    let speed: Double?
    let course: Double?

    init(point: GeoPoint, time: Date, accuracy: Double, speed: Double? = nil, course: Double? = nil) {
        position = WalkingPosition(point)
        self.time = time
        self.accuracy = accuracy
        self.speed = speed
        self.course = course
    }
}

public struct WalkInstruction: Sendable, Equatable {
    public enum State: Equatable, Sendable {
        case waiting, weak, offRoute, following, arrived
    }
    public let state: State
    public internal(set) var point: GeoPoint?
    public internal(set) var turn: WalkingTurn = .unknown
    public internal(set) var next: WalkingTurn = .unknown
    public internal(set) var toTurn = -1
    public internal(set) var remaining = -1
    public internal(set) var eta = -1
    var headingHundredths = -1
    var speedHundredths = -1
    var accuracyCM = -1

    public var instruction: String {
        switch state {
        case .waiting: "Waiting for GPS"
        case .weak: "GPS signal weak"
        case .offRoute: "Off route"
        case .following: turn.text
        case .arrived: "You’ve arrived"
        }
    }
}

struct WalkingGuidance {
    let geometry: WalkingGeometry
    private var previous: WalkingFix?
    private var progress: Double?
    private var approaching: Date?
    private var reading = WalkInstruction(state: .waiting)

    init(route: WalkingRoute) { geometry = WalkingGeometry(route) }

    func current(now: Date) -> WalkInstruction {
        if reading.state == .arrived { return reading }
        guard let last = previous else { return reading }
        guard Self.fresh(last, now: now) else { return WalkInstruction(state: .weak) }
        return reading
    }

    private static func fresh(_ fix: WalkingFix, now: Date) -> Bool {
        (-1...5).contains(now.timeIntervalSince(fix.time))
    }

    private func motion(_ fix: WalkingFix) -> (speed: Double?, course: Double?) {
        var speed = fix.speed.flatMap { (0...200).contains($0) ? $0 : nil }
        var course = fix.course.flatMap { (0..<360).contains($0) ? $0 : nil }
        if let previous, previous.accuracy <= 40 {
            let delta = previous.position.distance(from: fix.point)
            let elapsed = fix.time.timeIntervalSince(previous.time)
            if delta > 0.5, delta < 150, elapsed > 0, elapsed <= 5 {
                if speed == nil, delta / elapsed <= 200 { speed = delta / elapsed }
                if course == nil, delta > max(previous.accuracy, fix.accuracy) {
                    course = previous.position.bearing(to: fix.position)
                }
            }
        }
        return (speed, course)
    }

    @discardableResult
    mutating func update(_ fix: WalkingFix, now: Date) -> Bool {
        guard reading.state != .arrived, fix.accuracy.isFinite, fix.accuracy >= 0, Self.fresh(fix, now: now)
        else { return false }
        if let previous, fix.time <= previous.time { return false }
        defer { previous = fix }
        guard fix.accuracy <= 40 else {
            reading = WalkInstruction(state: .weak)
            approaching = nil
            return true
        }
        let movement = motion(fix)
        let match = geometry.nearest(to: fix, previous: progress, course: movement.course)
        let remaining = max(0, geometry.length - match.along)
        let onPath = match.distance <= max(20, fix.accuracy * 1.5)
        let near =
            onPath && remaining <= 12 && fix.accuracy <= 15
            && geometry.destination.distance(from: fix.point) <= 12
        // The destination icon is also the next maneuver throughout the final leg.
        // Require separate, recent, accurate fixes near the end before closing a walk.
        if !near {
            approaching = nil
        } else if let approaching, (1...5).contains(fix.time.timeIntervalSince(approaching)) {
            reading = WalkInstruction(
                state: .arrived, point: fix.point, turn: .destination, toTurn: 0, remaining: 0, eta: 0)
            return true
        } else if approaching.map({ fix.time.timeIntervalSince($0) > 5 }) ?? true {
            approaching = fix.time
        }
        var result = WalkInstruction(state: onPath ? .following : .offRoute, point: fix.point)
        result.speedHundredths = movement.speed.map { Int(($0 * 100).rounded()) } ?? -1
        result.headingHundredths = movement.course.map { min(35999, Int(($0 * 100).rounded())) } ?? -1
        result.accuracyCM = Int((fix.accuracy * 100).rounded())
        if onPath,
            let index = geometry.steps.firstIndex(where: {
                $0.along > match.along + 2 || $0.turn == .destination
            })
        {
            progress = match.along
            let step = geometry.steps[index]
            result.turn = step.turn
            if index + 1 < geometry.steps.count { result.next = geometry.steps[index + 1].turn }
            result.toTurn = Self.rounded(max(0, step.along - match.along), limit: 2_000_000)
            result.remaining = Self.rounded(remaining, limit: 2_000_000)
            if let speed = movement.speed, (0.4...4).contains(speed) {
                result.eta = Self.rounded(remaining / speed, limit: 604800)
            }
        }
        reading = result
        return true
    }

    private static func rounded(_ value: Double, limit: Double) -> Int {
        (0...limit).contains(value) ? Int(value.rounded()) : -1
    }
}

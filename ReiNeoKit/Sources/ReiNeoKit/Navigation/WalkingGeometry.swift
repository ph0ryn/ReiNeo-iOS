import Foundation

extension GeoPoint {
    private static let radians = Double.pi / 180
    private static let radius = 6_371_000.0

    private func longitudeChange(to other: Self) -> Double {
        let change = other.longitude - longitude
        return (change > 180 ? change - 360 : change < -180 ? change + 360 : change) * Self.radians
    }

    func offset(to other: Self) -> (east: Double, north: Double) {
        (
            longitudeChange(to: other) * cos(other.latitude * Self.radians) * Self.radius,
            (other.latitude - latitude) * Self.radians * Self.radius
        )
    }

    func distance(to other: Self) -> Double {
        let d = offset(to: other)
        return hypot(d.east, d.north)
    }

    func bearing(to other: Self) -> Double {
        let a = latitude * Self.radians
        let b = other.latitude * Self.radians
        let delta = longitudeChange(to: other)
        let y = sin(delta) * cos(b)
        let x = cos(a) * sin(b) - sin(a) * cos(b) * cos(delta)
        return (atan2(y, x) / Self.radians + 360).truncatingRemainder(dividingBy: 360)
    }
}

public enum WalkingTurn: Int, Sendable {
    case unknown = 0
    case depart = 1
    case straight = 2
    case slightLeft = 3
    case left = 4
    case sharpLeft = 5
    case slightRight = 6
    case right = 7
    case sharpRight = 8
    case turnBackLeft = 9
    case turnBackRight = 10
    case destination = 23

    var text: String {
        switch self {
        case .unknown: ""
        case .depart: "Follow the path"
        case .straight: "Continue straight"
        case .slightLeft: "Bear left"
        case .left: "Turn left"
        case .sharpLeft: "Sharp left"
        case .slightRight: "Bear right"
        case .right: "Turn right"
        case .sharpRight: "Sharp right"
        case .turnBackLeft, .turnBackRight: "Turn back"
        case .destination: "Destination ahead"
        }
    }

    init(angle: Double) {
        switch abs(angle) {
        case ..<30: self = .straight
        case ..<60: self = angle < 0 ? .slightLeft : .slightRight
        case ..<120: self = angle < 0 ? .left : .right
        case ..<155: self = angle < 0 ? .sharpLeft : .sharpRight
        default: self = angle < 0 ? .turnBackLeft : .turnBackRight
        }
    }
}

struct WalkingGeometry {
    struct Step {
        let along: Double
        let turn: WalkingTurn
    }
    struct Match {
        let distance: Double
        let along: Double
    }
    let points: [GeoPoint]
    let distances: [Double]
    let steps: [Step]
    var length: Double { distances[distances.count - 1] }

    init(_ route: WalkingRoute) {
        let p = route.points
        var cumulative = [0.0]
        for i in p.indices.dropFirst() {
            cumulative.append(cumulative[i - 1] + p[i - 1].distance(to: p[i]))
        }
        points = p
        distances = cumulative
        // Use a short baseline on both sides of a bend so dense GPX samples do not create a turn per point.
        var steps: [Step] = []
        var before = 0
        var after = 1
        var previousAngle = 0.0
        for i in 1..<(p.count - 1) {
            while before + 1 < i && cumulative[i] - cumulative[before + 1] >= 8 { before += 1 }
            after = max(i + 1, after)
            while after < p.count - 1 && cumulative[after] - cumulative[i] < 8 { after += 1 }
            let difference = p[i].bearing(to: p[after]) - p[before].bearing(to: p[i])
            let angle = (difference + 540).truncatingRemainder(dividingBy: 360) - 180
            let turn = WalkingTurn(angle: angle)
            guard turn != .straight else { continue }
            if let last = steps.last, cumulative[i] - last.along < 10, angle.sign == previousAngle.sign {
                guard abs(angle) > abs(previousAngle) else { continue }
                steps.removeLast()
            }
            steps.append(Step(along: cumulative[i], turn: turn))
            previousAngle = angle
        }
        steps.append(Step(along: cumulative[p.count - 1], turn: .destination))
        self.steps = steps
    }

    func nearest(to fix: WalkingFix, previous: Double?, course: Double?) -> Match {
        let tolerance = 2.0
        var nearest = Double.infinity
        var candidates: [(segment: Int, along: Double, distance: Double)] = []
        for i in points.indices.dropFirst() {
            let a = points[i - 1]
            let d = a.offset(to: points[i])
            let q = a.offset(to: fix.point)
            let square = d.east * d.east + d.north * d.north
            guard square > 0 else { continue }
            let t = max(0, min(1, (q.east * d.east + q.north * d.north) / square))
            let distance = hypot(q.east - t * d.east, q.north - t * d.north)
            nearest = min(nearest, distance)
            guard distance <= nearest + tolerance else { continue }
            let along = distances[i - 1] + t * (distances[i] - distances[i - 1])
            candidates.append((i, along, distance))
        }

        // Only resolve overlaps within two metres of the closest point. A heading can
        // move the match by one GPS accuracy radius either side of a missed turn.
        var best = Match(distance: nearest, along: 0)
        var bestScore = Double.infinity
        for (i, along, distance) in candidates where distance <= nearest + tolerance {
            let change = along - (previous ?? 0)
            var score = abs(change)
            if let course, previous != nil {
                let bearing = points[i - 1].bearing(to: points[i])
                score -= fix.accuracy * cos((bearing - course) * .pi / 180)
            } else if change < 0 {
                // Opposite projections can differ slightly even on the same path.
                score += tolerance
            }
            if score < bestScore {
                best = Match(distance: nearest, along: along)
                bestScore = score
            }
        }
        return best
    }
}

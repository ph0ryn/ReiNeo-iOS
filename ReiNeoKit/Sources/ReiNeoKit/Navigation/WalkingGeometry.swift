import Foundation

extension GeoPoint {
    func distance(to other: Self) -> Double {
        WalkingPosition(other).distance(from: self)
    }
}

/// Use the destination latitude for each projection, including the position of a GPS fix.
struct WalkingPosition: Equatable, Sendable {
    private static let radians = Double.pi / 180
    private static let radius = 6_371_000.0
    let point: GeoPoint
    private let cosine: Double

    init(_ point: GeoPoint) {
        self.point = point
        cosine = cos(point.latitude * Self.radians)
    }

    private func longitudeChange(from origin: GeoPoint) -> Double {
        let change = point.longitude - origin.longitude
        return (change > 180 ? change - 360 : change < -180 ? change + 360 : change) * Self.radians
    }

    fileprivate func offset(from origin: GeoPoint) -> (east: Double, north: Double) {
        (
            longitudeChange(from: origin) * cosine * Self.radius,
            (point.latitude - origin.latitude) * Self.radians * Self.radius
        )
    }

    func distance(from origin: GeoPoint) -> Double {
        let d = offset(from: origin)
        return hypot(d.east, d.north)
    }

    func bearing(to other: Self) -> Double {
        let a = point.latitude * Self.radians
        let b = other.point.latitude * Self.radians
        let delta = other.longitudeChange(from: point)
        let y = sin(delta) * other.cosine
        let x = cosine * sin(b) - sin(a) * other.cosine * cos(delta)
        return (atan2(y, x) / Self.radians + 360).truncatingRemainder(dividingBy: 360)
    }
}

public enum WalkingTurn: Int, Sendable {
    case unknown = 0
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

    init?(angle: Double) {
        switch abs(angle) {
        case ..<30: return nil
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
    private struct Segment {
        let east: Double
        let north: Double
        let square: Double
        let bearing: Double
    }

    private let points: [GeoPoint]
    let destination: WalkingPosition
    private let segments: [Segment]
    private let distances: [Double]
    let steps: [Step]
    var length: Double { distances[distances.count - 1] }

    init(_ route: WalkingRoute) {
        let p = route.points.map(WalkingPosition.init)
        var cumulative = [0.0]
        var segments: [Segment] = []
        segments.reserveCapacity(p.count - 1)
        for i in p.indices.dropFirst() {
            let d = p[i].offset(from: p[i - 1].point)
            segments.append(Segment(
                east: d.east, north: d.north, square: d.east * d.east + d.north * d.north,
                bearing: p[i - 1].bearing(to: p[i])))
            cumulative.append(cumulative[i - 1] + hypot(d.east, d.north))
        }
        self.segments = segments
        points = route.points
        destination = p[p.count - 1]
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
            guard let turn = WalkingTurn(angle: angle) else { continue }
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
        for (i, d) in segments.enumerated() {
            guard d.square > 0 else { continue }
            let q = fix.position.offset(from: points[i])
            let t = max(0, min(1, (q.east * d.east + q.north * d.north) / d.square))
            let distance = hypot(q.east - t * d.east, q.north - t * d.north)
            nearest = min(nearest, distance)
            guard distance <= nearest + tolerance else { continue }
            let along = distances[i] + t * (distances[i + 1] - distances[i])
            candidates.append((i, along, distance))
        }

        // Allow for a missed turn by up to five metres on each leg. Poorer
        // position accuracy must not give the heading more weight.
        let headingWeight = 5.0
        var best = Match(distance: nearest, along: 0)
        var bestScore = Double.infinity
        for (i, along, distance) in candidates where distance <= nearest + tolerance {
            let change = along - (previous ?? 0)
            var score = abs(change)
            if let course, previous != nil {
                let bearing = segments[i].bearing
                score -= headingWeight * cos((bearing - course) * .pi / 180)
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

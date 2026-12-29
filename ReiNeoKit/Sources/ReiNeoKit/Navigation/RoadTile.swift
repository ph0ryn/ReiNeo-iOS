import Foundation

struct TileAddress: Hashable, Sendable {
    let z: Int
    let x: Int
    let y: Int

    init(z: Int, x: Int, y: Int) throws {
        guard (0...16).contains(z), (0..<(1 << z)).contains(x), (0..<(1 << z)).contains(y) else {
            throw WireError.malformed
        }
        self.z = z
        self.x = x
        self.y = y
    }

    init(_ body: [String: Any]) throws {
        guard let z = body["z"] as? Int, let x = body["x"] as? Int, let y = body["y"] as? Int else {
            throw WireError.malformed
        }
        try self.init(z: z, x: x, y: y)
    }
}

struct TilePoint: Equatable, Sendable {
    let x: Int
    let y: Int

    init(_ x: Int, _ y: Int) {
        self.x = x
        self.y = y
    }
}

struct RoadLine: Sendable {
    let kind: Int
    let points: [TilePoint]
}

enum RoadTile {
    static func encode(_ lines: [RoadLine]) throws -> Data {
        let count = lines.reduce(0) { $0 + $1.points.count }
        guard lines.count <= 1024, count <= 8192 else { throw WireError.tooLarge }
        var data = Data("RVT1".utf8)
        for value in [1, 4096, lines.count, count] { data.appendVarint(UInt64(value)) }
        for line in lines {
            guard (0...5).contains(line.kind), line.points.count >= 2 else { throw WireError.malformed }
            data.appendVarint(UInt64(line.kind))
            data.appendVarint(UInt64(line.points.count))
            var previous: TilePoint?
            for point in line.points {
                guard (0...4096).contains(point.x), (0...4096).contains(point.y) else { throw WireError.malformed }
                if let previous {
                    for delta in [point.x - previous.x, point.y - previous.y] {
                        data.appendVarint(UInt64(delta < 0 ? -2 * delta - 1 : 2 * delta))
                    }
                } else {
                    data.appendVarint(UInt64(point.x))
                    data.appendVarint(UInt64(point.y))
                }
                previous = point
            }
        }
        return data
    }
}

/// Build a path layer from the user's walk. No map image, search result or third-party tile leaves the phone.
struct RouteTiles: Sendable {
    private struct Point: Sendable {
        var x: Double
        let y: Double
    }
    private let points: [Point]

    init(route: WalkingRoute) {
        points = route.points.map { point in
            let lat = min(85.05112878, max(-85.05112878, point.latitude)) * .pi / 180
            return Point(x: (point.longitude + 180) / 360, y: (1 - asinh(tan(lat)) / .pi) / 2)
        }
    }

    func encode(_ tile: TileAddress) throws -> Data {
        let scale = Double(1 << tile.z)
        let left = Double(tile.x)
        let top = Double(tile.y)
        var lines: [RoadLine] = []
        var current: [TilePoint] = []
        func finish() {
            if current.count > 1 { lines.append(RoadLine(kind: 4, points: current)) }
            current = []
        }
        func segment(_ a: Point, _ b: Point, offset: Double = 0) {
            let start = Point(x: (a.x + offset) * scale - left, y: a.y * scale - top)
            let end = Point(x: (b.x + offset) * scale - left, y: b.y * scale - top)
            guard let (entry, exit) = Self.clip(start, end) else {
                finish()
                return
            }
            if current.last != entry {
                finish()
                current.append(entry)
            }
            if entry != exit { current.append(exit) }
        }
        for (first, second) in zip(points, points.dropFirst()) {
            if abs(first.x - second.x) <= 0.5 {
                segment(first, second)
            } else {
                // Split across the antimeridian on the two adjacent copies of the world.
                var a = first
                var b = second
                if a.x < b.x { a.x += 1 } else { b.x += 1 }
                segment(a, b)
                segment(a, b, offset: -1)
            }
        }
        finish()
        return try RoadTile.encode(lines)
    }

    /// Intersect the parametric segment with the two unit intervals before rounding.
    private static func clip(_ a: Point, _ b: Point) -> (TilePoint, TilePoint)? {
        var start = 0.0
        var end = 1.0
        let dx = b.x - a.x
        let dy = b.y - a.y
        func intersect(_ origin: Double, _ delta: Double) -> Bool {
            if delta == 0 { return (0...1).contains(origin) }
            let p = -origin / delta
            let q = (1 - origin) / delta
            start = max(start, min(p, q))
            end = min(end, max(p, q))
            return start <= end
        }
        guard intersect(a.x, dx), intersect(a.y, dy) else { return nil }
        func point(_ distance: Double) -> TilePoint {
            TilePoint(Int(((a.x + distance * dx) * 4096).rounded()), Int(((a.y + distance * dy) * 4096).rounded()))
        }
        return (point(start), point(end))
    }
}

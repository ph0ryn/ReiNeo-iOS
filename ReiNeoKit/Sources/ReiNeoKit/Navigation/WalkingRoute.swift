import Foundation

public enum WalkingRouteError: LocalizedError, Sendable {
    case coordinate, name, shape, tooLong, invalidGPX, largeGPX, inconsistent

    public var errorDescription: String? {
        switch self {
        case .coordinate: "This route has a location outside the map."
        case .name: "Give this walk a short name (up to 96 UTF-8 bytes)."
        case .shape: "Choose at least two different points."
        case .tooLong: "Choose a shorter route with up to 4,096 points."
        case .invalidGPX: "Choose a GPX file containing a route or track."
        case .largeGPX: "Choose a GPX file of up to 4 MB with up to 256 routes or track sections."
        case .inconsistent: "The saved route didn’t match its file."
        }
    }
}

public struct GeoPoint: Hashable, Sendable {
    public let latitudeE6: Int
    public let longitudeE6: Int
    public var latitude: Double { Double(latitudeE6) / 1_000_000 }
    public var longitude: Double { Double(longitudeE6) / 1_000_000 }

    public init(latitude: Double, longitude: Double) throws {
        guard (-90...90).contains(latitude), (-180...180).contains(longitude) else {
            throw WalkingRouteError.coordinate
        }
        latitudeE6 = Int((latitude * 1_000_000).rounded())
        longitudeE6 = Int((longitude * 1_000_000).rounded())
    }
}

public struct WalkingRoute: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let name: String
    public let points: [GeoPoint]
    public let distance: Double
    let polyline: String
    let hashString: String
    private let bounds: [String: Int]

    public init(id: UUID = UUID(), name: String, points: [GeoPoint]) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...96).contains(name.utf8.count) else { throw WalkingRouteError.name }
        var unique: [GeoPoint] = []
        for point in points where point != unique.last { unique.append(point) }
        guard unique.count > 1 else { throw WalkingRouteError.shape }
        guard unique.count <= 4096 else { throw WalkingRouteError.tooLong }
        self.id = id
        self.name = name
        self.points = unique
        distance = zip(unique, unique.dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) }
        self.polyline = Self.encode(unique)
        self.hashString = String(format: "%08x", NavigationFragments.crc32(Data("2\n\(polyline)".utf8)))
        var south = unique[0].latitudeE6
        var north = south
        var west = unique[0].longitudeE6
        var east = west
        for point in unique.dropFirst() {
            south = min(south, point.latitudeE6)
            north = max(north, point.latitudeE6)
            west = min(west, point.longitudeE6)
            east = max(east, point.longitudeE6)
        }
        bounds = ["south_e6": south, "north_e6": north, "west_e6": west, "east_e6": east]
    }

    private static func encode(_ points: [GeoPoint]) -> String {
        var bytes: [UInt8] = []
        func append(_ delta: Int) {
            var value = delta < 0 ? -2 * delta - 1 : 2 * delta
            while value >= 32 {
                bytes.append(UInt8(95 + (value & 31)))
                value >>= 5
            }
            bytes.append(UInt8(63 + value))
        }
        var lat = 0
        var lon = 0
        for point in points {
            append(point.latitudeE6 - lat)
            append(point.longitudeE6 - lon)
            lat = point.latitudeE6
            lon = point.longitudeE6
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    func fragments(identity: RouteIdentity) throws -> [Message] {
        var fields = identity.json
        fields["scene_id"] = "route-\(identity.generation)"
        fields["route_hash"] = hashString
        var body = fields
        body["profile"] = NavigationProfile.scene
        body["travel_mode"] = 2
        body["overview_polyline6"] = polyline
        body["local_polyline6"] = polyline
        body["overview_bounds"] = bounds
        body["local_bounds"] = bounds
        return try NavigationFragments.split(Data(Message.json(body).utf8), type: 0x3c, header: fields)
    }
}

struct RouteIdentity: Equatable, Sendable {
    let sid: String
    let token: String
    let revision: Int
    let generation: Int

    init(sid: String = UUID().uuidString, token: String = UUID().uuidString, revision: Int = 1, generation: Int = 1)
        throws
    {
        let compact =
            sid.utf8.count == 32
            && sid.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
        guard compact || UUID(uuidString: sid) != nil, (1...128).contains(token.utf8.count),
            revision > 0, generation > 0
        else { throw WireError.malformed }
        self.sid = sid
        self.token = token
        self.revision = revision
        self.generation = generation
    }

    var json: [String: Any] {
        ["sid": sid, "route_token": token, "route_revision": revision, "route_generation": generation]
    }

    func matches(_ body: [String: Any]) -> Bool {
        body["sid"] as? String == sid && body["route_token"] as? String == token
            && body["route_generation"] as? Int == generation && body["route_revision"] as? Int == revision
    }
}

extension GeoPoint: Codable {
    private enum CodingKeys: CodingKey { case latitudeE6, longitudeE6 }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            latitude: Double(values.decode(Int.self, forKey: .latitudeE6)) / 1_000_000,
            longitude: Double(values.decode(Int.self, forKey: .longitudeE6)) / 1_000_000)
    }
}

extension WalkingRoute: Codable {
    private enum CodingKeys: CodingKey { case id, name, points }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            id: values.decode(UUID.self, forKey: .id), name: values.decode(String.self, forKey: .name),
            points: values.decode([GeoPoint].self, forKey: .points))
    }
}

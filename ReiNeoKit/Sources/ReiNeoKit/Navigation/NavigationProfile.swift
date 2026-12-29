import Foundation

struct NavigationProfile: Sendable {
    static let engine = "PHONE_GUIDANCE_V1"
    static let map = "REMOTE_VECTOR_TILE_V1"
    static let scene = "ROUTE_SCENE_V1"
    static let recovery = "CURRENT_TRUTH_V1"

    let identity: RouteIdentity
    let locale: String
    let region: String
    var unitSystem: Int { region == "US" ? 2 : 1 }
    var drivingSide: Int { ["GB", "AU", "JP", "NZ", "SG", "HK", "MO"].contains(region) ? 2 : 1 }
    var request: String { "capability-\(identity.sid)" }

    init(identity: RouteIdentity, locale: String, region: String) throws {
        let tag = locale.replacingOccurrences(of: "_", with: "-")
        let region = region.uppercased()
        guard (2...35).contains(tag.utf8.count),
            tag.wholeMatch(of: /[A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8})*/) != nil,
            region.wholeMatch(of: /[A-Z]{2}/) != nil
        else { throw WireError.malformed }
        self.locale = tag
        self.region = region
        self.identity = identity
    }

    var vectorMap: [String: Any] {
        [
            "format_version": 1, "dataset": "reineo-walk", "content_version": identity.sid,
            "conversion_version": "path-1", "attribution": "ReiNeo", "min_zoom": 0, "max_zoom": 16,
        ]
    }

    func query() throws -> Message {
        try Message(
            type: 0x30,
            object: [
                "request_id": request, "required_protocol_version": 1,
                "requested_engine_profiles": [Self.engine], "requested_map_profiles": [Self.map],
                "requested_route_scene_profiles": [Self.scene],
            ], sequence: 1, mode: 1)
    }

    func supported(_ body: [String: Any]) -> Bool {
        (body["request_id"] == nil || body["request_id"] as? String == request)
            && (body["supported_engine_profiles"] as? [String])?.contains(Self.engine) == true
            && (body["supported_map_profiles"] as? [String])?.contains(Self.map) == true
            && (body["supported_route_scene_profiles"] as? [String])?.contains(Self.scene) == true
    }

    var presentation: [String: Any] {
        [
            "engine_profile": Self.engine, "travel_mode": 2, "locale": locale, "unit_system": unitSystem,
            "driving_side": drivingSide,
        ]
    }

    private var parameters: [String: Any] {
        var body = presentation
        body["map_profile"] = Self.map
        body["route_scene_profile"] = Self.scene
        body["vector_map"] = vectorMap
        body["region"] = region
        return body
    }

    func start(destination: String) throws -> Message {
        var body = parameters
        body["sid"] = identity.sid
        body["trigger"] = 1
        body["code"] = 0
        body["destination_name"] = destination
        return try Message(type: 1, object: body)
    }

    func matches(_ body: [String: Any], ready: Bool) -> Bool {
        if ready {
            guard let version = body["runtime_version"] as? String, !version.isEmpty else { return false }
            for key in ["mini_map_width", "mini_map_height", "overview_map_width", "overview_map_height"] {
                guard let size = body[key] as? Int, size > 0 else { return false }
            }
        }
        for (field, expected) in parameters {
            if ready && !field.hasSuffix("_profile") && body[field] == nil { continue }
            guard let actual = body[field] as? NSObject, actual.isEqual(expected) else { return false }
        }
        return true
    }

    func resume() throws -> Message {
        var body = identity.json
        body["engine_profile"] = Self.engine
        body["recovery_profile"] = Self.recovery
        body["vector_map"] = vectorMap
        return try Message(type: 0x23, object: body)
    }
}

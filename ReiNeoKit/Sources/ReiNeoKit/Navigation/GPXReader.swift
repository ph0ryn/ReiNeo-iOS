import Foundation

extension WalkingRoute {
    static let maximumGPXBytes = 4 * 1024 * 1024

    static func readGPX(_ bytes: Data) throws -> [WalkingRoute] {
        guard bytes.count <= maximumGPXBytes else { throw WalkingRouteError.largeGPX }
        // Only UTF-8 input. Neither GPX version needs a DTD, custom entities, or external resources.
        guard !bytes.contains(0), String(data: bytes, encoding: .utf8) != nil,
            bytes.range(of: Data("<!DOCTYPE".utf8)) == nil
        else { throw WalkingRouteError.invalidGPX }
        let parser = XMLParser(data: bytes)
        let reader = GPXReader()
        parser.delegate = reader
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        let success = parser.parse()
        if let issue = reader.issue { throw issue }
        guard success, parser.parserError == nil, !reader.routes.isEmpty else { throw WalkingRouteError.invalidGPX }
        return reader.routes
    }
}

private final class GPXReader: NSObject, XMLParserDelegate {
    private(set) var routes: [WalkingRoute] = []
    private(set) var issue: WalkingRouteError?
    private var namespace = ""
    private var path: [String] = []
    private var name = ""
    private var segments: [[GeoPoint]] = []
    private var routeIndex = 0
    private var trackIndex = 0

    private func reject(_ parser: XMLParser, _ reason: WalkingRouteError) {
        issue = reason
        parser.abortParsing()
    }

    func parser(
        _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
        qualifiedName qName: String?, attributes values: [String: String] = [:]
    ) {
        let uri = namespaceURI ?? ""
        if path.isEmpty {
            guard elementName == "gpx",
                ["", "http://www.topografix.com/GPX/1/0", "http://www.topografix.com/GPX/1/1"].contains(uri)
            else { return reject(parser, .invalidGPX) }
            namespace = uri
        }
        guard path.count < 64 else { return reject(parser, .invalidGPX) }
        path.append(uri == namespace ? elementName : "")
        switch path {
        case ["gpx", "rte"], ["gpx", "trk"]:
            name = ""
            if elementName == "rte" {
                segments = [[]]
                routeIndex += 1
            } else {
                segments = []
                trackIndex += 1
            }
        case ["gpx", "trk", "trkseg"]:
            guard routes.count + segments.count < 256 else { return reject(parser, .largeGPX) }
            segments.append([])
        case ["gpx", "rte", "rtept"], ["gpx", "trk", "trkseg", "trkpt"]:
            guard let rawLat = values["lat"], let lat = Double(rawLat),
                let rawLon = values["lon"], let lon = Double(rawLon)
            else { return reject(parser, .coordinate) }
            guard let point = try? GeoPoint(latitude: lat, longitude: lon) else {
                return reject(parser, .coordinate)
            }
            let index = segments.count - 1
            guard segments[index].last != point else { return }
            guard segments[index].count < 4096 else { return reject(parser, .tooLong) }
            segments[index].append(point)
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard path == ["gpx", "rte", "name"] || path == ["gpx", "trk", "name"] else { return }
        name.append(string)
        if name.utf8.count > 1024 { reject(parser, .name) }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        guard let string = String(data: data, encoding: .utf8) else { return reject(parser, .invalidGPX) }
        self.parser(parser, foundCharacters: string)
    }

    func parser(
        _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?
    ) {
        defer { path.removeLast() }
        guard path == ["gpx", "rte"] || path == ["gpx", "trk"] else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = elementName == "rte" ? "Route \(routeIndex)" : "Track \(trackIndex)"
        let base = trimmed.isEmpty ? fallback : trimmed
        for (index, segment) in segments.enumerated() {
            guard routes.count < 256 else { return reject(parser, .largeGPX) }
            let title = segments.count > 1 ? "\(base) · \(index + 1)" : base
            do { routes.append(try WalkingRoute(name: title, points: segment)) } catch let error
                as WalkingRouteError
            { return reject(parser, error) } catch { return reject(parser, .invalidGPX) }
        }
    }
}

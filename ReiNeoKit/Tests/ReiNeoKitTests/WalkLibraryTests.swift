import Foundation
import Testing

@testable import ReiNeoKit

struct WalkLibraryTests {
    let source = """
        <?xml version="1.0"?>
        <gpx version="1.1" xmlns="http://www.topografix.com/GPX/1/1" xmlns:other="urn:extension">
          <metadata><name>Not a path</name></metadata>
          <wpt lat="1.0" lon="2.0"/>
          <rte><name>River &amp; Bay</name>
            <rtept lat="35.0000001" lon="139.002"><name>First</name></rtept>
            <rtept lat="35.001" lon="139.002"/>
            <rtept lat="35.001" lon="139.001"/>
          </rte>
          <trk><name><![CDATA[Hill & Park]]></name>
            <trkseg><trkpt lat="35" lon="139"/><trkpt lat="35.001" lon="139.002"/></trkseg>
            <trkseg><trkpt lat="38" lon="130"/><trkpt lat="38.001" lon="130.002"/></trkseg>
            <extensions><trkseg><trkpt lat="1" lon="1"/></trkseg></extensions>
          </trk>
          <other:rte><other:rtept lat="1" lon="2"/><other:rtept lat="1" lon="3"/></other:rte>
        </gpx>
        """

    @Test func importRespectsGPXNamespacesPointNamesAndGapsBetweenTrackSegments() throws {
        let routes = try WalkingRoute.readGPX(Data(source.utf8))
        try #require(routes.count == 3)
        #expect(routes.map(\.name) == ["River & Bay", "Hill & Park · 1", "Hill & Park · 2"])
        #expect(routes[0].points == (try NavigationShapeTests().path().points))
        #expect(Int(routes[0].distance.rounded()) == 202)
        #expect(routes[1].points.count == 2 && routes[2].points.count == 2)
        #expect(routes[2].points.first?.latitude == 38)
        #expect(Set(routes.map(\.id)).count == 3)
    }

    @Test func acceptPrefixedFilesAndDoNotMergeTheReturnTripWithTheOutboundPath() throws {
        let xml = """
            <g:gpx xmlns:g="http://www.topografix.com/GPX/1/0">
              <g:rte><g:rtept lat="1" lon="-1"/><g:rtept lat="1" lon="-2"/></g:rte>
              <g:rte><g:rtept lat="1" lon="-2"/><g:rtept lat="1" lon="-1"/></g:rte>
            </g:gpx>
            """
        let paths = try WalkingRoute.readGPX(Data(xml.utf8))
        #expect(paths.map(\.name) == ["Route 1", "Route 2"])
        #expect(paths.first?.points.first == paths.last?.points.last)
    }

    @Test func rejectInvalidCoordinatesUntrustedDeclarationsAndExcessiveDocuments() throws {
        let simple = "<gpx><rte><rtept lat=\"1\" lon=\"2\"/><rtept lat=\"1\" lon=\"3\"/></rte></gpx>"
        #expect(try WalkingRoute.readGPX(Data(simple.utf8)).count == 1)
        for document in [
            "<gpx/>", "<gpx><rte>", "<xml>" + simple + "</xml>", simple + "<unclosed>",
            simple.replacingOccurrences(of: "lat=\"1\"", with: "lat=\"NaN\""),
            simple.replacingOccurrences(of: "lon=\"2\"", with: "lon=\"181\""),
            simple.replacingOccurrences(of: "lon=\"3\"", with: "lon=\"2\""),
            "<!DOCTYPE gpx [<!ENTITY a 'unsafe'>]>" + simple,
            "<!DOCTYPE gpx SYSTEM 'https://example.invalid/example.dtd'>" + simple,
        ] {
            #expect(throws: WalkingRouteError.self) { try WalkingRoute.readGPX(Data(document.utf8)) }
        }
        let excess = Data(repeating: 32, count: 4 * 1024 * 1024 + 1)
        #expect(throws: WalkingRouteError.self) { try WalkingRoute.readGPX(excess) }
    }

    @Test func saveReopenEditAndRemoveAnImportedWalkByIDWithoutChangingTheInputFile() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = WalkLibrary(directory: folder.appending(path: "Walks"))
        let file = folder.appending(path: "Test.gpx")
        let bytes = Data(source.utf8)
        try bytes.write(to: file)
        let options = try await library.importGPX(file)
        #expect(try await library.list().isEmpty)
        let selected = try #require(options.first)
        try await library.save(selected)
        let other = WalkLibrary(directory: folder.appending(path: "Walks"))
        #expect(try await other.list() == [selected])
        let changed = try WalkingRoute(id: selected.id, name: "Return", points: selected.points.reversed())
        try await other.save(changed)
        #expect(try await library.list() == [changed])
        try await library.delete(changed.id)
        #expect(try await library.list().isEmpty)
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func invalidSavedLocationsAndMismatchedFileNamesCannotBypassValidation() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = WalkLibrary(directory: folder)
        let path = try NavigationShapeTests().path()
        try await library.save(path)
        let file = folder.appending(path: path.id.compact + ".json")
        let other = folder.appending(path: UUID().compact + ".json")
        try FileManager.default.copyItem(at: file, to: other)
        await #expect(throws: WalkingRouteError.self) { try await library.list() }
        try FileManager.default.removeItem(at: other)
        let raw = try String(contentsOf: file, encoding: .utf8)
        #expect(!raw.contains("hashString") && !raw.contains("polyline"))
        let invalid = raw.replacingOccurrences(of: "35000000", with: "135000000")
        try Data(invalid.utf8).write(to: file)
        await #expect(throws: WalkingRouteError.self) { try await library.list() }
    }
}

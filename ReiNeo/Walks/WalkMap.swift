import MapKit
import ReiNeoKit
import SwiftUI

extension GeoPoint {
    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

struct WalkMap: View {
    let points: [GeoPoint]
    var user: GeoPoint?
    @Binding var camera: MapCameraPosition
    var add: ((GeoPoint) -> Void)?
    @State private var viewport: MKMapRect?

    var body: some View {
        MapReader { reader in
            Map(position: $camera, interactionModes: [.pan, .zoom]) {
                if points.count > 1 {
                    let coordinates = points.map(\.coordinate)
                    MapPolyline(coordinates: coordinates)
                        .stroke(
                            .white.opacity(0.85),
                            style: StrokeStyle(lineWidth: 8, lineCap: .round, lineJoin: .round))
                    MapPolyline(coordinates: coordinates)
                        .stroke(.blue, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                }
                if let first = points.first {
                    Marker("Start", systemImage: "figure.walk", coordinate: first.coordinate)
                        .tint(.green).annotationTitles(.hidden)
                }
                if let last = points.last, points.count > 1 {
                    Marker("Finish", systemImage: "flag.checkered", coordinate: last.coordinate)
                        .tint(.red).annotationTitles(.hidden)
                }
                if let user {
                    Annotation("Your Position", coordinate: user.coordinate) {
                        Circle().fill(.blue)
                            .overlay(Circle().stroke(.white, lineWidth: 3))
                            .frame(width: 20, height: 20)
                            .shadow(color: .black.opacity(0.3), radius: 3)
                    }.annotationTitles(.hidden)
                }
            }
            .mapStyle(.standard(elevation: .flat, emphasis: .muted))
            .mapControls { MapScaleView() }
            .onMapCameraChange { context in viewport = context.rect }
            .onTapGesture { position in
                guard let add, let coordinate = reader.convert(position, from: .local),
                    let point = try? GeoPoint(latitude: coordinate.latitude, longitude: coordinate.longitude)
                else { return }
                if let viewport { camera = .rect(viewport) }
                add(point)
            }
        }
    }
}

#if os(iOS)
import CoreLocation
import Foundation
import UIKit

@MainActor
final class WalkLocationSource: NSObject, @MainActor CLLocationManagerDelegate {
    let id: UUID
    private let events: AsyncStream<LinkEvent>.Continuation
    private let manager = CLLocationManager()
    private var updating = false

    init(id: UUID, events: AsyncStream<LinkEvent>.Continuation) {
        self.id = id
        self.events = events
    }

    func start() {
        guard UIApplication.shared.applicationState == .active else {
            fail("Open ReiNeo to start this walk.")
            return
        }
        manager.delegate = self
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        } else {
            locationManagerDidChangeAuthorization(manager)
        }
    }

    func stop() {
        manager.delegate = nil
        manager.stopUpdatingLocation()
        updating = false
    }

    private func fail(_ reason: String) {
        stop()
        events.yield(.location(id, .unavailable(reason)))
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            guard manager.accuracyAuthorization == .fullAccuracy else {
                fail("Turn on Precise Location in Settings to follow this route.")
                return
            }
            guard !updating else { return }
            guard UIApplication.shared.applicationState != .background else {
                fail("Return to ReiNeo and start this walk again.")
                return
            }
            manager.activityType = .fitness
            manager.desiredAccuracy = kCLLocationAccuracyBest
            manager.distanceFilter = kCLDistanceFilterNone
            manager.allowsBackgroundLocationUpdates = true
            manager.showsBackgroundLocationIndicator = true
            manager.pausesLocationUpdatesAutomatically = false
            updating = true
            manager.startUpdatingLocation()
            events.yield(.location(id, .ready))
        case .notDetermined:
            if updating { fail("Location access is no longer available.") }
        case .denied, .restricted:
            fail("Allow Location While Using the App in Settings to follow this route.")
        @unknown default:
            fail("Location access is unavailable.")
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard updating, let latest = locations.last,
            latest.horizontalAccuracy >= 0, CLLocationCoordinate2DIsValid(latest.coordinate)
        else { return }
        do {
            let point = try GeoPoint(latitude: latest.coordinate.latitude, longitude: latest.coordinate.longitude)
            let fix = WalkingFix(
                point: point, time: latest.timestamp, accuracy: latest.horizontalAccuracy,
                speed: latest.speed >= 0 ? latest.speed : nil, course: latest.course >= 0 ? latest.course : nil)
            events.yield(.location(id, .fix(fix)))
        } catch { fail("iPhone reported an invalid location.") }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if let cause = error as? CLError, cause.code == .locationUnknown { return }
        fail("iPhone couldn’t continue location updates. Check Location Services and start again.")
    }
}
#endif

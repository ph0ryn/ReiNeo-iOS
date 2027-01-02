#if os(iOS)
import CoreLocation
import UIKit

@MainActor
final class WeatherLocationSource: NSObject, @MainActor CLLocationManagerDelegate {
    let id: UUID
    private let events: AsyncStream<LinkEvent>.Continuation
    private let deadline: ContinuousClock.Instant
    private var cached: WeatherLocation?
    private let manager = CLLocationManager()
    private var requested = false

    init(
        id: UUID, events: AsyncStream<LinkEvent>.Continuation, cached: WeatherLocation?,
        deadline: ContinuousClock.Instant
    ) {
        self.id = id
        self.events = events
        self.cached = cached
        self.deadline = deadline
    }

    func start() {
        guard .now < deadline else { return }
        manager.desiredAccuracy = kCLLocationAccuracyReduced
        manager.delegate = self
        guard manager.authorizationStatus == .notDetermined else {
            locationManagerDidChangeAuthorization(manager)
            return
        }
        cached = nil
        events.yield(.weatherLocation(id, .needsPermission))
        if UIApplication.shared.applicationState == .active {
            manager.requestWhenInUseAuthorization()
        } else {
            NotificationCenter.default.addObserver(
                self, selector: #selector(becameActive(_:)), name: UIApplication.didBecomeActiveNotification, object: nil)
        }
    }

    @objc private func becameActive(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self)
        if .now < deadline, manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
    }

    func stop() {
        NotificationCenter.default.removeObserver(self)
        manager.delegate = nil
        manager.stopUpdatingLocation()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            guard !requested, .now < deadline else { return }
            requested = true
            if let cached, cached.isCurrent(at: .now) {
                events.yield(.weatherLocation(id, .fix(cached)))
            } else {
                events.yield(.weatherLocation(id, .locating))
                manager.requestLocation()
            }
        case .notDetermined where !requested: break
        default:
            events.yield(.weatherLocation(id, .denied))
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last, location.horizontalAccuracy >= 0,
            let point = try? GeoPoint(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)
        else {
            events.yield(.weatherLocation(id, .unavailable))
            return
        }
        let fix = WeatherLocation(point: point, time: location.timestamp)
        events.yield(.weatherLocation(id, .fix(fix)))
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways: events.yield(.weatherLocation(id, .unavailable))
        default: events.yield(.weatherLocation(id, .denied))
        }
    }
}
#endif

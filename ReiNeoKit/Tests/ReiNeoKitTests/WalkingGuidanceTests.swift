import Foundation
import Testing

@testable import ReiNeoKit

struct WalkingGuidanceTests {
    let sample = NavigationShapeTests()
    let now = Date(timeIntervalSinceReferenceDate: 1000)

    func fix(
        _ point: GeoPoint, after seconds: Double = 0, accuracy: Double = 5, speed: Double? = nil,
        course: Double? = nil
    ) -> WalkingFix {
        WalkingFix(
            point: point, time: now.addingTimeInterval(seconds), accuracy: accuracy, speed: speed, course: course)
    }

    @Test func firstAndSecondGuidanceUseTheRouteAndDoNotInferArrivalFromTheDestinationIcon() throws {
        let route = try sample.path()
        var path = WalkingGuidance(route: route)
        let origin = fix(route.points[0], speed: 1.4, course: 0)
        #expect(path.update(origin, now: now) == true)
        let first = path.current(now: now)
        #expect(first.state == .following)
        #expect(first.turn == .left && first.next == .destination)
        #expect(first.toTurn == 111 && first.remaining == 202 && first.eta == 144)
        let profile = try NavigationHandshakeTests().make().profile
        var output = GuidanceOutput()
        let messages = try output.messages(first, profile: profile, instant: .now)
        #expect(messages.map(\.type) == [0x34, 0x3f])
        let info = try messages[0].object()
        #expect(info.count == 24)
        #expect(info["maneuver"] as? Int == 4 && info["next_maneuver"] as? Int == 23)
        #expect(info["speed_mps_x100"] as? Int == 140)
        #expect(info["guidance_seq"] as? Int == 1)
        #expect(info["arrival"] as? Bool == false && info["gps_signal_weak"] as? Bool == false)
        let position = try messages[1].object()
        #expect(position["position_seq"] as? Int == 1)
        #expect(position["latitude_e6"] as? Int == 35_000_000 && position["longitude_e6"] as? Int == 139_002_000)
        #expect(position["heading_deg_x100"] as? Int == 0 && position["accuracy_cm"] as? Int == 500)
        let next = now.addingTimeInterval(80)
        #expect(path.update(fix(route.points[1], after: 80, speed: 1.4, course: 270), now: next) == true)
        let second = path.current(now: next)
        #expect(second.state == .following && second.turn == .destination)
        #expect(second.toTurn == 91 && second.remaining == 91)
        let afterTurn = try output.messages(second, profile: profile, instant: .now)
        #expect(try afterTurn.first?.object()["guidance_seq"] as? Int == 2)
        #expect(try afterTurn.first?.object()["arrival"] as? Bool == false)
    }

    @Test func headingAndSpeedAreCalculatedOnlyForPlausibleMotion() throws {
        let route = try sample.path()
        for (lat, lon, heading, speed) in [
            (0.000010, 0.0, 0, 111), (0.0, 0.000010, 9000, 91), (0.000010, 0.000010, 3932, 144),
            (0.000004, 0.0, -1, -1), (0, 0.002, -1, -1),
        ] {
            var path = WalkingGuidance(route: route)
            _ = path.update(fix(route.points[0]), now: now)
            let point = try GeoPoint(latitude: 35 + lat, longitude: 139.002 + lon)
            let sampleTime = now.addingTimeInterval(1)
            #expect(path.update(fix(point, after: 1), now: sampleTime) == true)
            let reading = path.current(now: sampleTime)
            #expect(reading.headingHundredths == heading)
            #expect(reading.speedHundredths == speed)
        }
    }

    @Test func staleWeakAndOffPathPositionsCannotGuideOrCompleteAWalk() throws {
        let route = try sample.path()
        var path = WalkingGuidance(route: route)
        #expect(path.update(fix(route.points[0], after: -45), now: now) == false)
        #expect(path.current(now: now).state == .waiting)
        #expect(path.update(fix(route.points[0]), now: now) == true)
        #expect(path.update(fix(route.points[1], after: -1), now: now) == false)
        let old = path.current(now: now.addingTimeInterval(12))
        #expect(old.point == nil && old.state == .weak && old.turn == .unknown)
        let away = try GeoPoint(latitude: 35.05, longitude: 139.0)
        _ = path.update(fix(away, after: 15), now: now.addingTimeInterval(15))
        let lost = path.current(now: now.addingTimeInterval(15))
        #expect(lost.state == .offRoute && lost.remaining == -1 && lost.turn == .unknown)
        _ = path.update(fix(route.points[2], after: 16, accuracy: 400), now: now.addingTimeInterval(16))
        #expect(path.current(now: now.addingTimeInterval(16)).state == .weak)
        let finish = fix(route.points[2], after: 160)
        #expect(path.update(finish, now: finish.time) == true)
        #expect(path.current(now: finish.time).state != .arrived)
        #expect(path.update(finish, now: finish.time.addingTimeInterval(2)) == false)
        let confirmed = fix(route.points[2], after: 162)
        #expect(path.update(confirmed, now: confirmed.time) == true)
        #expect(path.current(now: confirmed.time).state == .arrived)
    }

    @Test func distanceUpdatesAreCoalescedButAChangeInGuidanceIsImmediate() throws {
        let route = try sample.path()
        var path = WalkingGuidance(route: route)
        let profile = try NavigationHandshakeTests().make().profile
        var output = GuidanceOutput()
        let start = ContinuousClock.now
        _ = path.update(fix(route.points[0]), now: now)
        let reading = path.current(now: now)
        #expect(try output.messages(reading, profile: profile, instant: start).count == 2)
        #expect(
            try output.messages(reading, profile: profile, instant: start.advanced(by: .milliseconds(999))).isEmpty)
        #expect(try output.messages(reading, profile: profile, instant: start.advanced(by: .seconds(1))).count == 2)
        let weak = path.current(now: now.addingTimeInterval(15))
        let lost = try output.messages(weak, profile: profile, instant: start.advanced(by: .milliseconds(1200)))
        #expect(lost.map(\.type) == [0x34])
        #expect(try lost.first?.object()["gps_signal_weak"] as? Bool == true)
    }
}

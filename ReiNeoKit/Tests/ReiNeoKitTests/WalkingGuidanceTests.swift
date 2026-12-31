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

    private func checkArrival(on route: WalkingRoute, at points: [GeoPoint], remaining: [Int]) {
        var guidance = WalkingGuidance(route: route)
        for (index, point) in points.enumerated() {
            let location = fix(point, after: Double(index))
            #expect(guidance.update(location, now: location.time) == true)
            let reading = guidance.current(now: location.time)
            #expect(reading.remaining == remaining[index])
            #expect(reading.state == (index == points.count - 1 ? .arrived : .following))
        }
    }

    @Test(arguments: [1.0, -1.0])
    func highLatitudeRouteCrossesTheDateLineOnTheShortArc(direction: Double) throws {
        let start = try GeoPoint(latitude: 60, longitude: direction * 179.999)
        let middle = try GeoPoint(latitude: 60, longitude: direction * 180)
        let end = try GeoPoint(latitude: 60, longitude: direction * -179.999)
        let route = try WalkingRoute(name: "Date line", points: [start, end])
        checkArrival(on: route, at: [start, middle, end, end], remaining: [111, 56, 0, 0])
    }

    @Test func outAndBackUsesMotionAtTheTurnAndConfirmsArrivalOnlyOnReturn() throws {
        let a = try GeoPoint(latitude: 0, longitude: 0)
        let b = try GeoPoint(latitude: 0.001, longitude: 0)
        let middle = try GeoPoint(latitude: 0.0005, longitude: 0)
        let route = try WalkingRoute(name: "Return", points: [a, b, a])
        checkArrival(on: route, at: [a, a, middle, b, middle, a, a], remaining: [222, 222, 167, 111, 56, 0, 0])
    }

    @Test(arguments: [false, true])
    func backwardJitterBeforeTheTurnaroundKeepsTheOutboundLeg(hasCourse: Bool) throws {
        let start = try GeoPoint(latitude: 0, longitude: 0)
        let turn = try GeoPoint(latitude: 0.000270, longitude: 0)
        let outbound = try GeoPoint(latitude: 0.000090, longitude: 0)
        let jitter = try GeoPoint(latitude: 0.000081, longitude: 0)
        var guidance = WalkingGuidance(route: try WalkingRoute(name: "Return", points: [start, turn, start]))
        let noisy = fix(jitter, after: 9, accuracy: 25, course: hasCourse ? 180 : nil)
        for (sample, remaining, heading) in [
            (fix(start), 60, -1), (fix(outbound, after: 8), 50, -1), (noisy, 51, hasCourse ? 18000 : -1),
            (fix(jitter, after: 10), 51, -1), (fix(jitter, after: 11), 51, -1),
        ] {
            #expect(guidance.update(sample, now: sample.time) == true)
            let reading = guidance.current(now: sample.time)
            #expect(reading.state == .following)
            #expect(reading.remaining == remaining)
            #expect(reading.headingHundredths == heading)
        }
    }

    @Test func sparseFixesAfterATurnaroundStillFollowTheReturnLegWithoutACourse() throws {
        let a = try GeoPoint(latitude: 35, longitude: 139)
        let b = try GeoPoint(latitude: 35.001, longitude: 139.001)
        let middle = try GeoPoint(latitude: 35.0005, longitude: 139.0005)
        var guidance = WalkingGuidance(route: try WalkingRoute(name: "Return", points: [a, b, a]))
        for sample in [fix(a), fix(b, after: 100), fix(middle, after: 150)] {
            #expect(guidance.update(sample, now: sample.time) == true)
        }
        #expect(guidance.current(now: now.addingTimeInterval(150)).remaining == 72)
    }

    @Test func courseResolvesANearOverlapWhenGPSMissesTheTurn() throws {
        let a = try GeoPoint(latitude: 0, longitude: 0)
        let b = try GeoPoint(latitude: 0.001, longitude: 0)
        let c = try GeoPoint(latitude: 0, longitude: 0.000012)
        let route = try WalkingRoute(name: "Parallel", points: [a, b, c])
        var guidance = WalkingGuidance(route: route)
        let nearTurn = try GeoPoint(latitude: 0.00097, longitude: 0)
        let middle = try GeoPoint(latitude: 0.0005, longitude: 0)
        for sample in [fix(a), fix(nearTurn, after: 80, course: 0), fix(middle, after: 120, course: 180)] {
            #expect(guidance.update(sample, now: sample.time) == true)
        }
        #expect(guidance.current(now: now.addingTimeInterval(120)).remaining == 56)
        let away = try GeoPoint(latitude: 0.0005, longitude: 0.001)
        let lost = fix(away, after: 130)
        #expect(guidance.update(lost, now: lost.time) == true)
        #expect(guidance.current(now: lost.time).state == .offRoute)
        for time in [160.0, 162.0] {
            let sample = fix(c, after: time)
            #expect(guidance.update(sample, now: sample.time) == true)
        }
        #expect(guidance.current(now: now.addingTimeInterval(162)).state == .arrived)
    }

    @Test(arguments: [false, true])
    func crossingKeepsEachPassInRouteOrderEvenWhenReversed(reverse: Bool) throws {
        let center = try GeoPoint(latitude: 0, longitude: 0)
        var points = try [
            GeoPoint(latitude: -0.0005, longitude: -0.0005), GeoPoint(latitude: 0.0005, longitude: 0.0005),
            GeoPoint(latitude: 0.0005, longitude: -0.0005), GeoPoint(latitude: -0.0005, longitude: 0.0005),
        ]
        if reverse { points.reverse() }
        let route = try WalkingRoute(name: "Crossing", points: points)
        checkArrival(
            on: route, at: [points[0], center, points[1], points[2], center, points[3], points[3]],
            remaining: [426, 347, 268, 157, 79, 0, 0])
    }

    @Test func backtrackingNearTheStartDoesNotSkipTheTurnaround() throws {
        let a = try GeoPoint(latitude: 0, longitude: 0)
        let b = try GeoPoint(latitude: 0.001, longitude: 0)
        let early = try GeoPoint(latitude: 0.00015, longitude: 0)
        var guidance = WalkingGuidance(route: try WalkingRoute(name: "Return", points: [a, b, a]))
        for sample in [fix(a), fix(early, after: 1), fix(a, after: 2, course: 180), fix(a, after: 4)] {
            #expect(guidance.update(sample, now: sample.time) == true)
            #expect(guidance.current(now: sample.time).remaining > 200)
        }
    }

    @Test func headingAndSpeedAreCalculatedOnlyForPlausibleMotion() throws {
        let route = try sample.path()
        for (lat, lon, heading, speed) in [
            (0.000010, 0.0, 0, 111), (0.0, 0.000010, 9000, 91), (0.000010, 0.000010, 3932, 144),
            (0.000004, 0.0, -1, -1), (0, 0.002, -1, -1),
        ] {
            var path = WalkingGuidance(route: route)
            _ = path.update(fix(route.points[0], accuracy: 0.5), now: now)
            let point = try GeoPoint(latitude: 35 + lat, longitude: 139.002 + lon)
            let sampleTime = now.addingTimeInterval(1)
            #expect(path.update(fix(point, after: 1, accuracy: 0.5), now: sampleTime) == true)
            let reading = path.current(now: sampleTime)
            #expect(reading.headingHundredths == heading)
            #expect(reading.speedHundredths == speed)
        }
    }

    @Test func inferredHeadingRequiresMovementBeyondBothAccuracyRadii() throws {
        let route = try sample.path()
        let point = try GeoPoint(latitude: 35.000010, longitude: 139.002)
        for (first, second) in [(5.0, 5.0), (5.0, 0.5), (0.5, 5.0)] {
            var guidance = WalkingGuidance(route: route)
            let start = fix(route.points[0], accuracy: first)
            let step = fix(point, after: 1, accuracy: second)
            #expect(guidance.update(start, now: start.time) == true)
            #expect(guidance.update(step, now: step.time) == true)
            let reading = guidance.current(now: step.time)
            #expect(reading.headingHundredths == -1)
            #expect(reading.speedHundredths == 111)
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

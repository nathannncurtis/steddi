import Testing
import Foundation
import CoreLocation
@testable import Steddi

/// A route that passes under a bridge, exits, loops 270 degrees and crosses that bridge.
private func cloverleaf() -> [CLLocationCoordinate2D] {
    let north = TestGeometry.path(legs: [(0, 600)])
    let loop = TestGeometry.arc(from: north[north.count - 1], bearing: 0, radius: 60, degrees: 270, points: 28)
    let west = TestGeometry.path(from: loop[loop.count - 1], legs: [(270, 400)]).dropFirst()
    return north + loop + west
}

@Suite("RouteProjector matching")
struct RouteProjectorMatchingTests {

    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("Passing under a bridge the route crosses later, the position stays on the road being driven")
    func crossingDoesNotHopForward() throws {
        let polyline = cloverleaf()
        var projector = RouteProjector(polyline: polyline)
        let replay = DriveReplay(polyline: polyline)
        var last = -1.0
        // The first leg, 6 m right of the line, 15 m apart, through the crossing at 540 m.
        for (index, along) in stride(from: 300.0, through: 590.0, by: 15.0).enumerated() {
            let fix = replay.fix(at: along, speed: 15, time: start.addingTimeInterval(Double(index)), offset: 6)
            let result = projector.project(
                fix.coordinate, course: fix.course, speed: 15, timestamp: fix.timestamp, accuracy: 8
            )
            let projection = try #require(result)
            if last >= 0 { #expect(projection.distanceAlongRoute - last < 40) }
            #expect(abs(projection.distanceAlongRoute - along) < 15)
            last = projection.distanceAlongRoute
        }
    }

    @Test("On a divided road the position stays on the side being driven")
    func dividedRoadStaysOnItsSide() throws {
        // North 400 m, a U-turn 12 m across, then back south.
        let up = TestGeometry.path(legs: [(0, 400)])
        let turn = TestGeometry.arc(from: up[up.count - 1], bearing: 0, radius: 6, degrees: -180, points: 6)
        let down = TestGeometry.path(from: turn[turn.count - 1], legs: [(180, 400)]).dropFirst()
        let polyline = up + turn + down
        var projector = RouteProjector(polyline: polyline)
        let replay = DriveReplay(polyline: polyline)
        // Northbound, 7 m toward the other carriageway.
        for (index, along) in stride(from: 20.0, through: 380.0, by: 12.0).enumerated() {
            let fix = replay.fix(at: along, speed: 12, time: start.addingTimeInterval(Double(index)), offset: -7)
            let result = projector.project(
                fix.coordinate, course: fix.course, speed: 12, timestamp: fix.timestamp, accuracy: 8
            )
            let projection = try #require(result)
            #expect(abs(projection.distanceAlongRoute - along) < 15)
        }
    }

    @Test("A wrong match is abandoned within a few fixes when a clearly nearer one exists")
    func recoversFromAWrongMatch() throws {
        // Two legs 60 m apart running opposite ways.
        let polyline = TestGeometry.path(legs: [(0, 1000), (90, 60), (180, 1000)])
        var projector = RouteProjector(polyline: polyline)
        let replay = DriveReplay(polyline: polyline)
        // Anchor on the first leg, 500 m along.
        _ = projector.project(replay.coordinate(at: 500), course: 0, speed: 0, timestamp: start, accuracy: 5)

        // The car is really on the return leg, level with that point, heading south.
        var matched = 0.0
        for index in 1...4 {
            let along = 1560 + Double(index) * 10
            let fix = replay.fix(at: along, speed: 10, time: start.addingTimeInterval(Double(index)))
            let result = projector.project(
                fix.coordinate, course: fix.course, speed: 10, timestamp: fix.timestamp, accuracy: 5
            )
            let projection = try #require(result)
            matched = projection.distanceAlongRoute
        }
        #expect(abs(matched - 1600) < 15)
    }
}

@Suite("Engine position tracking")
@MainActor
struct EnginePositionTrackingTests {

    private let straight = TestGeometry.path(legs: [(0, 3000)])

    private func countEvents(_ engine: NavigationEngine) -> () -> [OffRouteEvent] {
        var events: [OffRouteEvent] = []
        engine.onOffRoute = { events.append($0) }
        return { events }
    }

    @Test("Imprecise fixes far to the side neither pull the car off its line nor raise a reroute")
    func weakFixesAreNotBelieved() {
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: straight, steps: [])
        let events = countEvents(engine)
        let replay = DriveReplay(polyline: straight)
        DriveReplay.feed(replay.fixes(speed: 13, to: 300), to: engine, clock: clock)
        let stepBefore = engine.currentStepIndex

        var time = clock.now
        for index in 1...8 {
            time = time.addingTimeInterval(1)
            let fix = replay.fix(at: 300 + Double(index) * 13, speed: 13, time: time, offset: 300, accuracy: 500)
            DriveReplay.feed([fix], to: engine, clock: clock)
            #expect(engine.isGPSWeak)
            #expect((engine.navPose?.snappedCoordinate.longitude ?? 0) == straight[0].longitude
                || abs((engine.navPose?.snappedCoordinate.longitude ?? 0) - straight[0].longitude) < 1e-6)
        }
        #expect(events().isEmpty)
        #expect(engine.currentStepIndex == stepBefore)
        #expect(engine.currentCoordinate?.latitude == engine.navPose?.snappedCoordinate.latitude)
        // The position coasted along the route at the last good speed.
        #expect(abs((engine.navPose?.distanceAlongRoute ?? 0) - (300 + 8 * 13)) < 30)

        time = time.addingTimeInterval(1)
        DriveReplay.feed([replay.fix(at: 420, speed: 13, time: time)], to: engine, clock: clock)
        #expect(!engine.isGPSWeak)
        engine.stopNavigation()
    }

    @Test("A long stretch of poor fixes keeps the car moving near where it is", arguments: [true, false])
    func longPoorStretch(reportsSpeed: Bool) {
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: straight, steps: [])
        let events = countEvents(engine)
        let replay = DriveReplay(polyline: straight)
        DriveReplay.feed(replay.fixes(speed: 13, to: 300), to: engine, clock: clock)
        var time = clock.now
        for index in 1...90 {
            time = time.addingTimeInterval(1)
            let along = 300 + Double(index) * 13
            let raw = replay.fix(at: along, speed: 13, time: time, offset: index % 2 == 0 ? 45 : -45, accuracy: 90)
            let fix = CLLocation(
                coordinate: raw.coordinate, altitude: 0, horizontalAccuracy: 90, verticalAccuracy: 50,
                course: reportsSpeed ? raw.course : -1, courseAccuracy: reportsSpeed ? 10 : -1,
                speed: reportsSpeed ? 13 : -1, speedAccuracy: reportsSpeed ? 1 : -1, timestamp: time
            )
            DriveReplay.feed([fix], to: engine, clock: clock)
            #expect(engine.isGPSWeak)
            #expect(abs((engine.navPose?.distanceAlongRoute ?? 0) - along) < 40)
            #expect(engine.currentCoordinate?.latitude == engine.navPose?.snappedCoordinate.latitude)
        }
        #expect(events().isEmpty)
        engine.stopNavigation()
    }

    @Test("Fixes with a repeated, older or invalid reading are dropped")
    func badFixesRejected() {
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: straight, steps: [])
        let replay = DriveReplay(polyline: straight)
        let base = clock.now
        DriveReplay.feed([replay.fix(at: 100, speed: 10, time: base)], to: engine, clock: clock)
        let along = engine.navPose?.distanceAlongRoute

        engine.updateLocation(replay.fix(at: 400, speed: 10, time: base))
        engine.updateLocation(replay.fix(at: 400, speed: 10, time: base.addingTimeInterval(-5)))
        engine.updateLocation(replay.fix(at: 400, speed: 10, time: base.addingTimeInterval(1), accuracy: -1))
        #expect(engine.navPose?.distanceAlongRoute == along)

        // Taken one second after the last fix but delivered a minute later.
        clock.now = base.addingTimeInterval(60)
        engine.updateLocation(replay.fix(at: 400, speed: 10, time: base.addingTimeInterval(1)))
        #expect(engine.navPose?.distanceAlongRoute == along)

        engine.updateLocation(replay.fix(at: 700, speed: 10, time: base.addingTimeInterval(60)))
        #expect(abs((engine.navPose?.distanceAlongRoute ?? 0) - 700) < 5)
        engine.stopNavigation()
    }

    @Test("Off the route, no turn is announced or advanced, and the banner says so")
    func offRouteHoldsGuidance() {
        let polyline = TestGeometry.path(legs: [(90, 3000)])
        let steps = [800.0, 1600.0, 2400.0].enumerated().map { index, along in
            NavStep(
                instruction: "Turn left onto \(index + 1)st Cross St", distance: 800,
                coordinate: polyline[Int(along / 20)], maneuverSymbol: "arrow.turn.up.left"
            )
        }
        let (engine, speech, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: polyline, steps: steps)
        var states: Set<GuidanceState> = []
        var fired = 0
        engine.onOffRoute = { _ in
            fired += 1
            states.insert(engine.guidanceState)
            engine.clearOffRouteRecovery()
        }
        var replay = DriveReplay(polyline: polyline)
        replay.lateralOffset = -150
        replay.drive(engine, clock: clock, speed: 13) { _ in
            #expect(engine.currentStepIndex == 1)
            states.insert(engine.guidanceState)
        }
        #expect(fired >= 2)
        #expect(states.contains(.rerouting))
        #expect(states.contains(.offRoute))
        #expect(speech.prompts.isEmpty)
        #expect(engine.instruction == "Off route")
        #expect(!engine.hasArrived)
        engine.stopNavigation()
    }

    @Test("Leaving the route at a shallow angle is noticed before the car is far from it")
    func shallowDivergenceDetected() throws {
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: straight, steps: [])
        let events = countEvents(engine)
        let replay = DriveReplay(polyline: straight)
        DriveReplay.feed(replay.fixes(speed: 25, to: 400), to: engine, clock: clock)
        #expect(events().isEmpty)

        let fork = replay.coordinate(at: 400)
        var time = clock.now
        var separationAtEvent: Double?
        for second in 1...20 {
            time = time.addingTimeInterval(1)
            let point = RouteGeometry.offsetCoordinate(fork, distanceMeters: Double(second) * 25, bearingDegrees: 15)
            DriveReplay.feed([DriveReplay.fix(point, speed: 25, course: 15, time: time)], to: engine, clock: clock)
            if separationAtEvent == nil, !events().isEmpty {
                separationAtEvent = Double(second) * 25 * sin(15 * .pi / 180)
            }
        }
        let separation = try #require(separationAtEvent)
        #expect(separation < 60)
        #expect(engine.isOffRouteLatched)
        #expect(engine.guidanceState == .rerouting)
        engine.stopNavigation()
    }

    @Test("Driving the route's own road the wrong way is reported, and the heading follows the car")
    func wrongWayDetected() throws {
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: straight, steps: [])
        let events = countEvents(engine)
        let replay = DriveReplay(polyline: straight)
        DriveReplay.feed(replay.fixes(speed: 10, to: 150), to: engine, clock: clock)
        #expect(events().isEmpty)

        var time = clock.now
        var firedAfter: Int?
        for second in 1...16 {
            time = time.addingTimeInterval(1)
            let point = replay.coordinate(at: 150 - Double(second) * 10 * 0.5)
            DriveReplay.feed([DriveReplay.fix(point, speed: 5, course: 180, time: time)], to: engine, clock: clock)
            if firedAfter == nil, !events().isEmpty { firedAfter = second }
        }
        #expect(try #require(firedAfter) <= 6)
        #expect(engine.isWrongWay)
        let heading = try #require(engine.headingDegrees)
        #expect(RouteGeometry.angularDifference(heading, 180) < 20)
        engine.stopNavigation()
    }

    @Test("Circling a lot beside the destination raises no reroute, and stopping there ends the drive")
    func parkingLotIsNotOffRoute() {
        let street = TestGeometry.path(legs: [(0, 1000)])
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: street, steps: [])
        let events = countEvents(engine)
        let replay = DriveReplay(polyline: street)
        // The car leaves the road 100 m short of the end and never comes within 50 m of it,
        // so it has not "reached and passed" the destination.
        DriveReplay.feed(replay.fixes(speed: 10, to: 900), to: engine, clock: clock)

        let centre = RouteGeometry.offsetCoordinate(replay.coordinate(at: 1000), distanceMeters: 120, bearingDegrees: 90)
        var time = clock.now
        for second in 0..<90 {
            time = time.addingTimeInterval(1)
            let angle = Double(second) * 4 / 40 * 180 / .pi
            let point = RouteGeometry.offsetCoordinate(centre, distanceMeters: 40, bearingDegrees: angle)
            DriveReplay.feed([DriveReplay.fix(point, speed: 4, course: RouteGeometry.normalizeBearing(angle + 90), time: time)], to: engine, clock: clock)
        }
        #expect(events().isEmpty)
        #expect(!engine.hasArrived)

        let parked = RouteGeometry.offsetCoordinate(centre, distanceMeters: 40, bearingDegrees: 0)
        for _ in 0..<12 {
            time = time.addingTimeInterval(1)
            DriveReplay.feed([DriveReplay.fix(parked, speed: 0, course: -1, time: time)], to: engine, clock: clock)
        }
        #expect(engine.hasArrived)
        #expect(events().isEmpty)
        engine.stopNavigation()
    }

    @Test("A feed at 2 Hz confirms a deviation after the same time as a feed at 1 Hz")
    func confirmationIsTimeBased() throws {
        func secondsToEvent(hz: Double) throws -> Double {
            let (engine, _, clock) = DriveReplay.makeEngine()
            engine.startNavigation(polyline: straight, steps: [])
            let events = countEvents(engine)
            var replay = DriveReplay(polyline: straight)
            replay.hz = hz
            DriveReplay.feed(replay.fixes(speed: 13, to: 400), to: engine, clock: clock)
            let leftAt = clock.now
            var away = DriveReplay(polyline: straight)
            away.hz = hz
            away.lateralOffset = 200
            var firedAt: Date?
            DriveReplay.feed(away.fixes(speed: 13, from: 400, to: 700, startingAt: leftAt.addingTimeInterval(1 / hz)), to: engine, clock: clock) { fix in
                if firedAt == nil, !events().isEmpty { firedAt = fix.timestamp }
            }
            engine.stopNavigation()
            return try #require(firedAt).timeIntervalSince(leftAt)
        }
        let oneHz = try secondsToEvent(hz: 1)
        let twoHz = try secondsToEvent(hz: 2)
        #expect(abs(oneHz - twoHz) <= 1)
        #expect(oneHz >= 4 && oneHz <= 6)
    }

    @Test("A long noisy drive through a loop ramp, a divided road, parallel legs, a tunnel and a lot stays matched")
    func longNoisyDriveStaysMatched() {
        // Loop ramp, then a divided road with a U-turn, then two legs 30 m apart running opposite ways.
        var polyline = cloverleaf()
        func extend(_ legs: [(bearing: Double, meters: Double)]) {
            polyline += TestGeometry.path(from: polyline[polyline.count - 1], legs: legs).dropFirst()
        }
        func extendArc(bearing: Double, radius: Double, degrees: Double, points: Int) {
            polyline += TestGeometry.arc(from: polyline[polyline.count - 1], bearing: bearing, radius: radius, degrees: degrees, points: points)
        }
        extend([(0, 400)])
        extendArc(bearing: 0, radius: 6, degrees: -180, points: 6)
        extend([(180, 400), (270, 600), (0, 30), (90, 500), (0, 1500)])

        let steps = CustomRouteBuilder.buildSteps(from: polyline)
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: polyline, steps: steps)
        var offRouteEvents = 0
        engine.onOffRoute = { _ in offRouteEvents += 1 }

        var replay = DriveReplay(polyline: polyline)
        replay.noiseMeters = 5
        replay.seed = 20260
        let total = replay.totalDistance
        let tunnel = (total - 1200)...(total - 900)
        // Slow through the tight turns, steady elsewhere.
        let lotEntrance = total - 150
        let samples = replay.samples(speedAt: { along in
            guard let bearingNow = RouteGeometry.bearing(atDistance: along, polyline: polyline, cumulative: replay.cumulative, lookAheadMeters: 5),
                  let bearingSoon = RouteGeometry.bearing(atDistance: along + 25, polyline: polyline, cumulative: replay.cumulative, lookAheadMeters: 5)
            else { return 13 }
            return RouteGeometry.angularDifference(bearingNow, bearingSoon) > 20 ? 5 : 13
        }, to: lotEntrance)

        var worst = 0.0
        var worstInTunnel = 0.0
        var lastStep = engine.currentStepIndex
        var skipped = false
        for sample in samples {
            var fix = sample.fix
            let inTunnel = tunnel.contains(sample.along)
            if inTunnel {
                fix = DriveReplay.fix(fix.coordinate, speed: fix.speed, course: fix.course, time: fix.timestamp, accuracy: 120)
            }
            DriveReplay.feed([fix], to: engine, clock: clock)
            guard let matched = engine.navPose?.distanceAlongRoute, !engine.hasArrived else { continue }
            let error = abs(matched - sample.along)
            if inTunnel { worstInTunnel = max(worstInTunnel, error) } else { worst = max(worst, error) }
            if engine.currentStepIndex > lastStep + 1 { skipped = true }
            lastStep = engine.currentStepIndex
        }
        #expect(worst < 40, "matched position strayed \(worst) m from the true one")
        #expect(worstInTunnel < 80, "coasted position strayed \(worstInTunnel) m in the tunnel")
        #expect(!skipped)
        #expect(offRouteEvents == 0)

        // Off the road 150 m short of the end, 70 m into a lot, and park.
        #expect(!engine.hasArrived)
        let end = replay.coordinate(at: lotEntrance)
        var time = clock.now
        for second in 1...30 {
            time = time.addingTimeInterval(1)
            let moved = min(70, Double(second) * 4)
            let point = RouteGeometry.offsetCoordinate(end, distanceMeters: moved, bearingDegrees: 90)
            let speed: Double = moved < 70 ? 4 : 0
            DriveReplay.feed([DriveReplay.fix(point, speed: speed, course: speed > 0 ? 90 : -1, time: time)], to: engine, clock: clock)
        }
        #expect(engine.hasArrived)
        #expect(offRouteEvents == 0)
        engine.stopNavigation()
    }
}

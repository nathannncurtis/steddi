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

    /// Weak fixes one a second, from 300 m along, each so far to the side of the route.
    private func feedWeak(
        _ engine: NavigationEngine, _ clock: ReplayClock, offsets: [Double], accuracy: Double = 90, speed: Double = 13
    ) {
        let replay = DriveReplay(polyline: straight)
        for (index, offset) in offsets.enumerated() {
            let fix = replay.fix(
                at: 300 + Double(index + 1) * 13, speed: speed, time: clock.now.addingTimeInterval(1),
                offset: offset, accuracy: accuracy
            )
            DriveReplay.feed([fix], to: engine, clock: clock)
        }
    }

    @Test("Weak fixes that all lie clearly off the route, on one side, count as leaving it")
    func weakFixesAgree() {
        let (engine, _, clock) = DriveReplay.makeEngine()
        defer { engine.stopNavigation() }
        engine.startNavigation(polyline: straight, steps: [])
        let events = countEvents(engine)
        DriveReplay.feed(DriveReplay(polyline: straight).fixes(speed: 13, to: 300), to: engine, clock: clock)
        feedWeak(engine, clock, offsets: [150, 165])
        #expect(events().isEmpty)
        feedWeak(engine, clock, offsets: [180])
        #expect(events().count == 1)
        #expect(engine.guidanceState == .rerouting)
    }

    @Test("Weak fixes that jump from side to side, or one wild one, change nothing", arguments: [
        [150.0, -150, 150, -150, 150, -150], [160, 20, 160, 20, 160, 20]
    ])
    func weakFixesDisagree(offsets: [Double]) {
        let (engine, _, clock) = DriveReplay.makeEngine()
        defer { engine.stopNavigation() }
        engine.startNavigation(polyline: straight, steps: [])
        let events = countEvents(engine)
        DriveReplay.feed(DriveReplay(polyline: straight).fixes(speed: 13, to: 300), to: engine, clock: clock)
        feedWeak(engine, clock, offsets: offsets)
        #expect(events().isEmpty && engine.guidanceState == .onRoute)
    }

    @Test("Guessing along the route ends after 30 seconds, also when a speed is still reported")
    func guessingEnds() {
        let (engine, _, clock) = DriveReplay.makeEngine()
        defer { engine.stopNavigation() }
        engine.startNavigation(polyline: straight, steps: [])
        DriveReplay.feed(DriveReplay(polyline: straight).fixes(speed: 13, to: 300), to: engine, clock: clock)
        feedWeak(engine, clock, offsets: Array(repeating: 600, count: 90), accuracy: 500)
        let guessed = (engine.navPose?.distanceAlongRoute ?? 0) - 300
        #expect(guessed > 28 * 13 && guessed < 32 * 13)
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

/// The car as drawn against the car as driven: one fix a second with a course that lags by a
/// second, through the engine, delivered 0.3 s late and drawn at 30 frames a second.
@Suite("Shown car against the true one")
@MainActor
struct ShownPositionTests {

    private struct Sample {
        let time: TimeInterval
        let along: Double
        let error: Double
        let turn: Double
    }

    private struct Drive {
        var samples: [Sample] = []
        var report: (time: TimeInterval, event: OffRouteEvent)?

        func time(reaching along: Double) -> TimeInterval {
            samples.first { $0.along >= along }?.time ?? .infinity
        }
    }

    private struct Moment {
        let along: Double
        let speed: Double
        let course: Double
    }

    private static let turnEnd = 200 + 8 * Double.pi / 2

    /// 200 m north, then a turn of 8 m radius onto a cross street.
    private static func turned(_ degrees: Double) -> [CLLocationCoordinate2D] {
        let start = TestGeometry.path(legs: [(0, 200)], spacing: 10)
        let arc = TestGeometry.arc(from: start[start.count - 1], bearing: 0, radius: 8, degrees: degrees, points: 6)
        let street = TestGeometry.path(from: arc[arc.count - 1], legs: [(degrees, 250)], spacing: 10).dropFirst()
        return start + arc + street
    }

    private static func sCurve() -> [CLLocationCoordinate2D] {
        let start = TestGeometry.path(legs: [(0, 150)], spacing: 10)
        let right = TestGeometry.arc(from: start[start.count - 1], bearing: 0, radius: 30, degrees: 80, points: 10)
        let left = TestGeometry.arc(from: right[right.count - 1], bearing: 80, radius: 30, degrees: -80, points: 10)
        let end = TestGeometry.path(from: left[left.count - 1], legs: [(0, 150)], spacing: 10).dropFirst()
        return start + right + left + end
    }

    /// Slows to `slow` for the turn at 200 m.
    private static func slowing(_ speed: Double, to slow: Double) -> (Double) -> Double {
        let end = turnEnd
        return { along in
            let away = max(0, 200 - along, along - end)
            return min(speed, (slow * slow + 5 * away).squareRoot())
        }
    }

    private static func bearing(of line: DriveReplay, at along: Double) -> Double {
        RouteGeometry.bearing(from: line.coordinate(at: max(0, along - 1)), to: line.coordinate(at: along + 1))
    }

    private func run(
        _ truth: [CLLocationCoordinate2D],
        route: [CLLocationCoordinate2D],
        accuracy: Double,
        phase: TimeInterval = 0,
        speedAt: (Double) -> Double
    ) -> Drive {
        let line = DriveReplay(polyline: truth)
        let base = line.startTime
        var log: [Moment] = []
        var along = 0.0
        var course = Self.bearing(of: line, at: 0)
        while along < line.totalDistance - 1 {
            let speed = speedAt(along)
            course = RouteGeometry.smoothBearing(current: course, target: Self.bearing(of: line, at: along), factor: 0.01)
            log.append(Moment(along: along, speed: speed, course: course))
            along += speed * 0.01
        }

        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: route, steps: [])
        var result = Drive()
        var delivered = 0.0
        engine.onOffRoute = { event in
            if result.report == nil { result.report = (delivered, event) }
        }
        var model = NavMotionModel()
        model.setRoute(route, at: 0)
        var nextFix = phase
        for frame in 0..<(log.count * 3 / 10) {
            let now = Double(frame) / 30
            if nextFix + 0.3 <= now {
                let moment = log[min(log.count - 1, Int(nextFix * 100))]
                clock.now = base.addingTimeInterval(now)
                delivered = now
                engine.updateLocation(DriveReplay.fix(
                    line.coordinate(at: moment.along), speed: moment.speed, course: moment.course,
                    time: base.addingTimeInterval(nextFix), accuracy: accuracy
                ))
                if let fix = NavFix(engine: engine, mapLocation: nil) {
                    model.push(fix, at: now, wallClock: clock.now)
                }
                nextFix += 1
            }
            guard let shown = model.frame(at: now) else { continue }
            let moment = log[min(log.count - 1, Int(now * 100))]
            result.samples.append(Sample(
                time: now,
                along: moment.along,
                error: RouteGeometry.haversineDistance(from: shown.coordinate, to: line.coordinate(at: moment.along)),
                turn: RouteGeometry.angularDifference(shown.headingDegrees, Self.bearing(of: line, at: moment.along))
            ))
        }
        engine.stopNavigation()
        return result
    }

    @Test("On a closely drawn line the match is where the car is, whatever the fix's accuracy", arguments: [5.0, 15.0, 25.0])
    func matchDoesNotTrail(accuracy: Double) throws {
        let polyline = TestGeometry.path(legs: [(0, 600)], spacing: 10)
        var projector = RouteProjector(polyline: polyline)
        let replay = DriveReplay(polyline: polyline)
        for second in 0..<80 {
            let along = Double(second) * 5.5
            let fix = replay.fix(at: along, speed: 5.5, time: replay.startTime.addingTimeInterval(Double(second)))
            let match = projector.project(
                fix.coordinate, course: fix.course, speed: 5.5, timestamp: fix.timestamp, accuracy: accuracy
            )
            let matched = try #require(match).distanceAlongRoute
            #expect(abs(matched - along) < 1)
        }
    }

    @Test("A second after a turn the car and its arrow are on the new street", arguments: [5.0, 8.0], [10.0, 15.0])
    func turnOnRoute(speed: Double, accuracy: Double) {
        let route = Self.turned(90)
        for phase in [0.0, 0.25, 0.5, 0.75] {
            let drive = run(route, route: route, accuracy: accuracy, phase: phase, speedAt: Self.slowing(speed, to: 4))
            let settled = drive.time(reaching: Self.turnEnd) + 1
            let after = drive.samples.filter { $0.time >= settled && $0.along < 360 }
            #expect(after.count > 100)
            #expect((after.map(\.error).max() ?? .infinity) < 5)
            #expect((after.map(\.turn).max() ?? .infinity) < 15)
            #expect(drive.report == nil)
        }
    }

    @Test("Through an S curve at 11 mph the car stays with the road", arguments: [10.0, 15.0])
    func sCurveOnRoute(accuracy: Double) {
        let route = Self.sCurve()
        let drive = run(route, route: route, accuracy: accuracy) { _ in 5 }
        let curve = drive.samples.filter { (150...240).contains($0.along) }
        #expect(curve.count > 100)
        #expect((curve.map(\.error).max() ?? .infinity) < 5)
        #expect((curve.map(\.turn).max() ?? .infinity) < 15)
        #expect(drive.report == nil)
    }

    @Test("A turn the route does not make shows the real street and is reported within five seconds", arguments: [5.0, 8.0])
    func turnOffRoute(speed: Double) throws {
        let route = TestGeometry.path(legs: [(0, 800)])
        for phase in [0.0, 0.25, 0.5, 0.75] {
            let drive = run(
                Self.turned(-90), route: route, accuracy: 5, phase: phase, speedAt: Self.slowing(speed, to: 4)
            )
            let turned = drive.time(reaching: Self.turnEnd)
            let after = drive.samples.filter { $0.time >= turned + 3 && $0.time <= turned + 10 }
            #expect(after.count > 100)
            #expect((after.map(\.error).max() ?? .infinity) < 5)
            #expect((after.map(\.turn).max() ?? .infinity) < 15)
            let report = try #require(drive.report)
            #expect(report.time - turned < 5)
            let course = try #require(report.event.courseDegrees)
            #expect(RouteGeometry.angularDifference(course, 270) < 25)
        }
    }

    @Test("The drawn car gets the engine's course and accuracy without the map's own location")
    func fixCarriesTheCourse() throws {
        let polyline = TestGeometry.path(legs: [(0, 600)])
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: polyline, steps: [])
        DriveReplay.feed(DriveReplay(polyline: polyline).fixes(speed: 8, to: 80), to: engine, clock: clock)
        let fix = try #require(NavFix(engine: engine, mapLocation: nil))
        let course = try #require(fix.courseDegrees)
        #expect(RouteGeometry.angularDifference(course, 0) < 1)
        #expect(fix.horizontalAccuracy == 5)
        engine.stopNavigation()
    }
}

import Testing
import Foundation
import CoreLocation
@testable import Steddi

@Suite("Trip ETA")
@MainActor
struct TripETATests {

    /// 56 km of straight road with no maneuvers.
    private let commute = TestGeometry.path(legs: [(0, 56_000)], spacing: 500)

    @Test("Crawling out of the driveway does not turn a 39 minute commute into hours")
    func drivewayCrawlKeepsPlannedTime() {
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: commute, steps: [], expectedTravelTime: 39 * 60)
        #expect(engine.etaMinutes == 39)
        DriveReplay(polyline: commute).drive(engine, clock: clock, speed: 2, to: 6)
        #expect(engine.etaMinutes >= 38)
        #expect(engine.etaMinutes < 45)
        engine.stopNavigation()
    }

    @Test("An exit ramp and a red light move the ETA by seconds, not hours")
    func rampAndRedLightKeepETA() {
        let route = GuidanceRoute(polyline: commute, steps: [], expectedTravelTime: 39 * 60)
        var eta = TripETA(plan: route.plan)

        // 166 s of freeway, 80 s of ramp at a crawl, 60 s at a red light, then the planned pace.
        var profile: [(along: Double, speed: Double)] = []
        var along = 0.0
        for second in 0..<20_000 {
            let speed: Double
            switch second {
            case 0..<166: speed = 30
            case 166..<246: speed = 3
            case 246..<306: speed = 0
            default: speed = 23.9
            }
            profile.append((along, speed))
            along += speed
            if along >= 56_000 { break }
        }
        let total = Double(profile.count)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var previous: Double?
        var worstError = 0.0
        var worstJump = 0.0
        for (second, sample) in profile.enumerated() {
            let remaining = eta.update(along: sample.along, speed: sample.speed, time: start.addingTimeInterval(Double(second)))
            worstError = max(worstError, abs(remaining - (total - Double(second))))
            if let previous { worstJump = max(worstJump, abs(remaining - previous)) }
            previous = remaining
        }
        #expect(worstError < 7 * 60)
        #expect(worstJump < 60)
    }

    @Test("A long slow stretch does raise the ETA")
    func sustainedSlowdownRaisesETA() {
        let route = GuidanceRoute(polyline: commute, steps: [], expectedTravelTime: 39 * 60)
        var eta = TripETA(plan: route.plan)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var remaining = 0.0
        // Ten minutes at a third of the planned pace.
        for second in 0..<600 {
            remaining = eta.update(along: Double(second) * 8, speed: 8, time: start.addingTimeInterval(Double(second)))
        }
        let planned = route.plan.total - route.plan.seconds(at: 599 * 8)
        #expect(remaining > planned + 120)
        #expect(eta.pace > 1.2)
    }

    @Test("A saved time is never replaced by a longer guess")
    func sanityCheckNeverRaises() {
        #expect(NavigationEngine.sanitizedExpectedTravelTime(saved: 3300, directEstimate: 2280, distanceDerived: 4179) <= 3300)
        #expect(NavigationEngine.sanitizedExpectedTravelTime(saved: 1800, directEstimate: 1080, distanceDerived: 1500) == 1500)
        #expect(NavigationEngine.sanitizedExpectedTravelTime(saved: 1200, directEstimate: 1080, distanceDerived: 1500) == 1200)
    }

    @Test("A recorded freeway route with no saved time is not planned at 30 mph")
    func unnamedLongLegUsesHighwaySpeed() {
        let route = GuidanceRoute(polyline: commute, steps: [], expectedTravelTime: nil)
        #expect(route.plan.total < 45 * 60)
        #expect(route.plan.total > 25 * 60)
    }

    @Test("With no fixes for a minute the ETA still counts down and the arrival clock holds")
    func etaTicksBetweenFixes() {
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: commute, steps: [], expectedTravelTime: 39 * 60)
        DriveReplay(polyline: commute).drive(engine, clock: clock, speed: 24, to: 240)
        let before = engine.etaSeconds
        let arrivalClock = engine.arrivalTime
        engine.tick(now: clock.now.addingTimeInterval(60))
        #expect(abs((before - engine.etaSeconds) - 60) < 1)
        #expect(engine.arrivalTime == arrivalClock)
        engine.stopNavigation()
    }

    @Test("A fresher estimate of the time left replaces the plan's")
    func refreshedRemainingTime() {
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: commute, steps: [], expectedTravelTime: 39 * 60)
        DriveReplay(polyline: commute).drive(engine, clock: clock, speed: 24, to: 240)
        engine.refreshRemainingTravelTime(50 * 60)
        #expect(abs(engine.etaSeconds - 50 * 60) < 5)
        engine.stopNavigation()
    }

    @Test("The engine measures distance along its own line, so the end is always reachable")
    func distanceIsArcLength() {
        let line = TestGeometry.path(legs: [(90, 5000)], spacing: 100)
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: line, steps: [], expectedTravelTime: 300)
        #expect(abs(engine.totalRouteDistance - TestGeometry.length(line)) < 0.001)
        DriveReplay(polyline: line).drive(engine, clock: clock, speed: 25)
        #expect(engine.hasArrived)
        #expect(engine.distanceRemainingMeters == 0)
        engine.stopNavigation()
    }
}

@Suite("Arrival")
@MainActor
struct ArrivalReplayTests {

    private let street = TestGeometry.path(legs: [(0, 1000)])

    private func events(_ engine: NavigationEngine) -> () -> Int {
        var count = 0
        engine.onOffRoute = { _ in count += 1 }
        return { count }
    }

    /// Fixes leaving the route at its end and heading east into a lot, then parked.
    private func intoLot(from start: CLLocationCoordinate2D, meters: Double, startingAt: Date) -> [CLLocation] {
        var fixes: [CLLocation] = []
        var time = startingAt
        var moved = 0.0
        while moved < meters {
            moved = min(meters, moved + 4)
            let point = RouteGeometry.offsetCoordinate(start, distanceMeters: moved, bearingDegrees: 90)
            fixes.append(DriveReplay.fix(point, speed: 4, course: 90, time: time))
            time = time.addingTimeInterval(1)
        }
        let parked = RouteGeometry.offsetCoordinate(start, distanceMeters: meters, bearingDegrees: 90)
        for _ in 0..<13 {
            fixes.append(DriveReplay.fix(parked, speed: 0, course: -1, time: time))
            time = time.addingTimeInterval(1)
        }
        return fixes
    }

    @Test("Parking across the lot ends the drive without a word about rerouting", arguments: [65.0, 120.0, 190.0])
    func parkedAcrossLotArrives(lotMeters: Double) {
        let (engine, speech, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: street, steps: [])
        let offRoute = events(engine)
        let replay = DriveReplay(polyline: street)
        DriveReplay.feed(replay.fixes(speed: 10, to: 960), to: engine, clock: clock)
        #expect(!engine.hasArrived)
        DriveReplay.feed(
            intoLot(from: replay.coordinate(at: 960), meters: lotMeters, startingAt: clock.now.addingTimeInterval(1)),
            to: engine, clock: clock
        )
        #expect(engine.hasArrived)
        #expect(offRoute() == 0)
        #expect(!speech.texts.contains { $0.lowercased().contains("rerout") })
        engine.stopNavigation()
    }

    @Test("A red light just short of the pin is not an arrival")
    func redLightBeforePinDoesNotArrive() {
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: street, steps: [])
        let replay = DriveReplay(polyline: street)
        let fixes = replay.fixes(speed: 10, stops: [DriveReplay.Stop(along: 930, seconds: 60)])
        var arrivedAt: Double?
        DriveReplay.feed(fixes, to: engine, clock: clock) { _ in
            if engine.hasArrived, arrivedAt == nil { arrivedAt = engine.navPose?.distanceAlongRoute }
        }
        #expect(engine.hasArrived)
        #expect((arrivedAt ?? 0) > 960)
    }

    @Test("With the last turn 30 m before the end, the drive does not end before the turn")
    func noArrivalBeforeTheLastTurn() {
        let polyline = TestGeometry.path(legs: [(0, 500), (90, 30)])
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: polyline, steps: CustomRouteBuilder.buildSteps(from: polyline))
        #expect(engine.steps.map(\.instruction) == ["Head north", "Turn right", "Arrive at your destination"])
        DriveReplay(polyline: polyline).drive(engine, clock: clock, speed: 13) { _ in
            if let along = engine.navPose?.distanceAlongRoute, along < 499 {
                #expect(!engine.hasArrived)
                #expect(engine.instruction == "Turn right")
            }
        }
        #expect(engine.hasArrived)
        engine.stopNavigation()
    }

    @Test("A loop that ends where it starts begins at its start, even with the first fix a few meters off")
    func loopStartsAtItsStart() {
        let loop = TestGeometry.path(legs: [(0, 300), (90, 300), (180, 300), (270, 300)])
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: loop, steps: CustomRouteBuilder.buildSteps(from: loop))

        // 3 m east of the start: exactly on the last leg of the loop.
        let first = RouteGeometry.offsetCoordinate(loop[0], distanceMeters: 3, bearingDegrees: 90)
        DriveReplay.feed([DriveReplay.fix(first, speed: 3, course: 0, time: clock.now)], to: engine, clock: clock)
        #expect(!engine.hasArrived)
        #expect((engine.navPose?.distanceAlongRoute ?? 9999) < 20)

        let replay = DriveReplay(polyline: loop)
        DriveReplay.feed(replay.fixes(speed: 10, from: 10, to: 1100, startingAt: clock.now.addingTimeInterval(1)), to: engine, clock: clock) { _ in
            #expect(!engine.hasArrived)
        }
        DriveReplay.feed(replay.fixes(speed: 10, from: 1100, startingAt: clock.now.addingTimeInterval(1)), to: engine, clock: clock)
        #expect(engine.hasArrived)
        engine.stopNavigation()
    }

    @Test("A destination pin inside the lot ends the drive when the car reaches the pin")
    func pinEndsTheDrive() {
        let (engine, _, clock) = DriveReplay.makeEngine()
        let replay = DriveReplay(polyline: street)
        // The pin is 60 m into a lot that the car enters 150 m before the route's last point.
        let turnOff = replay.coordinate(at: 850)
        let pin = RouteGeometry.offsetCoordinate(turnOff, distanceMeters: 60, bearingDegrees: 90)
        engine.startNavigation(polyline: street, steps: [], destination: pin)
        DriveReplay.feed(replay.fixes(speed: 10, to: 850), to: engine, clock: clock)
        #expect(!engine.hasArrived)
        var time = clock.now
        var moved = 0.0
        while moved < 80, !engine.hasArrived {
            moved += 5
            time = time.addingTimeInterval(1)
            let point = RouteGeometry.offsetCoordinate(turnOff, distanceMeters: moved, bearingDegrees: 90)
            DriveReplay.feed([DriveReplay.fix(point, speed: 5, course: 90, time: time)], to: engine, clock: clock)
        }
        #expect(engine.hasArrived)
        #expect(moved >= 30 && moved <= 45)
        engine.stopNavigation()
    }

    @Test("Parked indoors with positions that often carry no speed, the drive still ends")
    func speedlessFixesDoNotCountAsMoving() {
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: street, steps: [])
        let replay = DriveReplay(polyline: street)
        DriveReplay.feed(replay.fixes(speed: 10, to: 850), to: engine, clock: clock)
        let parked = RouteGeometry.offsetCoordinate(replay.coordinate(at: 850), distanceMeters: 60, bearingDegrees: 90)
        for second in 1...30 {
            let time = clock.now.addingTimeInterval(1)
            DriveReplay.feed([DriveReplay.fix(parked, speed: second % 3 == 0 ? 0 : -1, course: -1, time: time)], to: engine, clock: clock)
        }
        #expect(engine.hasArrived)
        engine.stopNavigation()
    }

    @Test("Away from the route, scatter without a speed is not leaving it, and real movement is")
    func speedlessScatterIsNotADeviation() {
        @MainActor func reports(step: (Int) -> Double, accuracy: Double) -> Int {
            let line = TestGeometry.path(legs: [(0, 3000)])
            let (engine, _, clock) = DriveReplay.makeEngine()
            var count = 0
            engine.onOffRoute = { _ in count += 1 }
            engine.startNavigation(polyline: line, steps: [])
            let replay = DriveReplay(polyline: line)
            DriveReplay.feed(replay.fixes(speed: 10, to: 600), to: engine, clock: clock)
            let lot = RouteGeometry.offsetCoordinate(replay.coordinate(at: 600), distanceMeters: 120, bearingDegrees: 90)
            for second in 1...20 {
                let point = RouteGeometry.offsetCoordinate(lot, distanceMeters: step(second), bearingDegrees: 90)
                let fix = DriveReplay.fix(point, speed: -1, course: -1, time: clock.now.addingTimeInterval(1), accuracy: accuracy)
                DriveReplay.feed([fix], to: engine, clock: clock)
            }
            engine.stopNavigation()
            return count
        }
        #expect(reports(step: { $0 % 2 == 0 ? 0 : 15 }, accuracy: 25) == 0)
        #expect(reports(step: { Double($0) * 12 }, accuracy: 5) == 1)
    }

    private func arriveOnTheRight() -> (NavigationEngine, RecordingSpeech, ReplayClock, DriveReplay) {
        let (engine, speech, clock) = DriveReplay.makeEngine()
        let replay = DriveReplay(polyline: street)
        engine.startNavigation(polyline: street, steps: [NavStep(
            instruction: "Your destination is on the right", distance: 1_000,
            coordinate: street[street.count - 1], maneuverSymbol: "flag.fill"
        )])
        DriveReplay.feed(replay.fixes(speed: 10, to: 980), to: engine, clock: clock)
        return (engine, speech, clock, replay)
    }

    @Test("The side is said first and stays up while the car rolls to the door, until it has stood ten seconds")
    func sideOfTheStreet() {
        let (engine, speech, clock, replay) = arriveOnTheRight()
        #expect(engine.hasArrived)
        #expect(speech.texts.last == "Your destination is on the right. You have arrived")
        #expect(engine.arrivalSide == .right)
        let banner = NavDisplay.banner(NavReadout(engine: engine, session: nil), destination: "Bakery")
        #expect(banner.headline == "On the right" && banner.title == "Bakery")

        var time = clock.now
        for second in 0...11 {
            time = time.addingTimeInterval(1)
            DriveReplay.feed([replay.fix(at: 995, speed: 0, time: time)], to: engine, clock: clock)
            if second == 5 { #expect(engine.arrivalSide == .right) }
        }
        #expect(engine.arrivalSide == .none)
        engine.stopNavigation()
    }

    @Test("Past the door, the side is no longer true")
    func sidePassed() {
        let (engine, _, clock, _) = arriveOnTheRight()
        let end = street[street.count - 1]
        for (second, meters) in [10.0, 25, 40].enumerated() {
            DriveReplay.feed([DriveReplay.fix(
                RouteGeometry.offsetCoordinate(end, distanceMeters: meters, bearingDegrees: 0),
                speed: 10, course: 0, time: clock.now.addingTimeInterval(1)
            )], to: engine, clock: clock)
            #expect(engine.arrivalSide == (second < 2 ? .right : .none))
        }
        engine.stopNavigation()
    }

    @Test("A place is marked for the last 400 m, at the end of the line when it lies far from it")
    func destinationMark() throws {
        let (engine, _, clock) = DriveReplay.makeEngine()
        let replay = DriveReplay(polyline: street)
        let end = street[street.count - 1]
        let pin = RouteGeometry.offsetCoordinate(end, distanceMeters: 90, bearingDegrees: 90)
        engine.startNavigation(polyline: street, steps: [], destination: pin)
        DriveReplay.feed(replay.fixes(speed: 10, to: 500), to: engine, clock: clock)
        engine.marksDestination = true
        #expect(engine.destinationMark == nil)
        DriveReplay.feed(
            replay.fixes(speed: 10, from: 510, to: 650, startingAt: clock.now.addingTimeInterval(1)),
            to: engine, clock: clock
        )
        engine.marksDestination = false
        #expect(engine.destinationMark == nil)
        engine.marksDestination = true
        let mark = try #require(engine.destinationMark)
        #expect(RouteGeometry.haversineDistance(from: mark, to: pin) < 1)
        engine.destinationPin = RouteGeometry.offsetCoordinate(end, distanceMeters: 300, bearingDegrees: 90)
        let atEnd = try #require(engine.destinationMark)
        #expect(RouteGeometry.haversineDistance(from: atEnd, to: end) < 1)
        engine.stopNavigation()
        #expect(engine.destinationMark == nil)
    }

    @Test("Fixes after arrival change nothing and say nothing more")
    func arrivalFiresOnce() {
        let (engine, speech, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: street, steps: [])
        let replay = DriveReplay(polyline: street)
        DriveReplay.feed(replay.fixes(speed: 10), to: engine, clock: clock)
        #expect(engine.hasArrived)
        #expect(engine.instruction == "You have arrived")
        #expect(engine.etaSeconds == 0)
        let spoken = speech.prompts.count
        var time = clock.now
        for _ in 0..<5 {
            time = time.addingTimeInterval(1)
            DriveReplay.feed([replay.fix(at: 1000, speed: 0, time: time)], to: engine, clock: clock)
        }
        #expect(speech.prompts.count == spoken)
        #expect(engine.instruction == "You have arrived")
        engine.stopNavigation()
    }
}

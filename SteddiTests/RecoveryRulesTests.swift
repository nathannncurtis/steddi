import Testing
import Foundation
import CoreLocation
@testable import Steddi

private func at(_ east: Double, _ north: Double = 0) -> CLLocationCoordinate2D {
    DriveTestRoad.point(east: east, north: north)
}

/// A route along `points` with a turn at each of `turns` meters from its start.
private func route(
    _ points: [CLLocationCoordinate2D], seconds: TimeInterval = 600, turns: [Double] = []
) -> FetchedRoute {
    let cumulative = RouteGeometry.cumulativeDistances(points)
    let steps = turns.map { along in
        NavStep(
            instruction: "Turn right onto Oak Street", distance: along,
            coordinate: RouteGeometry.coordinate(atDistance: along, polyline: points, cumulative: cumulative) ?? points[0],
            maneuverSymbol: "arrow.turn.up.right"
        )
    }
    return FetchedRoute(
        polyline: points, steps: steps, expectedTravelTime: seconds,
        distance: cumulative.last ?? 0, name: "", mkRoute: nil
    )
}

@Suite("Picking a new route after a missed turn")
struct RecoveryRulesTests {

    private func isLate(turnAt meters: Double, mph: Double) -> Bool {
        let line = [at(0), at(5_000)]
        return RecoveryRules.isLate(
            steps: route(line, turns: [meters]).steps, polyline: line, car: at(0), speedMPS: mph * 0.44704
        )
    }

    @Test("A first turn needs 6 seconds in town, 8 on a main road and 10 on a freeway", arguments: [
        (30.0, 75.0, true), (30, 90, false), (45, 150, true), (45, 170, false), (70, 300, true), (70, 320, false),
        (8, 5, false),
    ])
    func timeForTheFirstTurn(mph: Double, meters: Double, expected: Bool) {
        #expect(isLate(turnAt: meters, mph: mph) == expected)
    }

    @Test("The time is counted from where the car is now, not from where the route was asked from")
    func countedFromTheCar() {
        let line = [at(0), at(5_000)]
        let steps = route(line, turns: [200]).steps
        #expect(!RecoveryRules.isLate(steps: steps, polyline: line, car: at(0), speedMPS: 20))
        #expect(RecoveryRules.isLate(steps: steps, polyline: line, car: at(100), speedMPS: 20))
    }

    private let noZones = ZoneAvoidanceService(zones: [])

    private func choose(
        _ routes: [FetchedRoute], zones: ZoneAvoidanceService? = nil, course: Double? = 90,
        closed: [ClosedStretch] = [], late: Double = 0
    ) -> FetchedRoute? {
        DriveRouteChoice.forReroute(
            routes, zones: zones ?? noZones, ends: ZoneTripEnds(origin: at(0), destination: at(10_000)),
            course: course, closed: closed, isLate: { late > 0 && $0.steps.first?.distance == late }
        )
    }

    @Test("A turn that comes too soon gives way to one up to three minutes slower, and no more")
    func lateTurnGivesWay() {
        let soon = route([at(0), at(10_000)], seconds: 600, turns: [50])
        let later = route([at(0), at(5_000, 200), at(10_000)], seconds: 700, turns: [900])
        let muchLater = route([at(0), at(5_000, 200), at(10_000)], seconds: 900, turns: [900])
        #expect(choose([soon, later], late: 50)?.expectedTravelTime == 700)
        #expect(choose([soon, muchLater], late: 50)?.expectedTravelTime == 600)
    }

    @Test("Within a minute the route with fewer turns wins; beyond it the faster one does")
    func fewerTurns() {
        let busy = route([at(0), at(10_000)], seconds: 600, turns: [1_000, 2_000, 3_000])
        let calm = route([at(0), at(10_000)], seconds: 650, turns: [5_000])
        let slow = route([at(0), at(10_000)], seconds: 700, turns: [5_000])
        #expect(choose([busy, calm])?.expectedTravelTime == 650)
        #expect(choose([busy, slow])?.expectedTravelTime == 600)
    }

    private func zone(_ name: String, east: Double, radius: Double) -> ZoneSnapshot {
        ZoneSnapshot(
            id: UUID(), name: name, geometry: .circle(center: at(east), radiusMeters: radius), timeWindow: nil
        )
    }

    @Test("Forward around the zone, then forward through it, and turning back last")
    func forwardBeforeTurningBack() {
        let zones = ZoneAvoidanceService(zones: [zone("Bridge", east: 6_000, radius: 200)])
        let through = route([at(0), at(10_000)], seconds: 500)
        let around = route([at(0), at(6_000, 1_000), at(10_000)], seconds: 900)
        let back = route([at(0), at(-500), at(-500, 1_000), at(10_000, 1_000), at(10_000)], seconds: 800)
        #expect(choose([through, back, around], zones: zones)?.expectedTravelTime == 900)
        #expect(choose([through, back], zones: zones)?.expectedTravelTime == 500)
        #expect(choose([back], zones: zones)?.expectedTravelTime == 800)
    }

    @Test("Two ways that cross the zone about equally are judged by time")
    func equalCrossings() {
        let zones = ZoneAvoidanceService(zones: [zone("Bridge", east: 6_000, radius: 200)])
        let slow = route([at(0), at(10_000, 0)], seconds: 1_200)
        let fast = route([at(0, 10), at(10_000, 0)], seconds: 500)
        let slower = route([at(0), at(6_000, 190), at(10_000)], seconds: 1_500)
        #expect(choose([slow, fast], zones: zones)?.expectedTravelTime == 500)
        #expect(choose([slow, fast, slower], zones: zones)?.expectedTravelTime == 1_500)
    }

    @Test("A route over the closed part is passed over, unless every route uses it")
    func closedRoad() throws {
        let closed = try #require(ClosedStretch(route: [at(0), at(10_000)], from: 2_000))
        let over = route([at(0), at(10_000)], seconds: 500)
        let crossing = route([at(2_100, -3_000), at(2_100, 3_000)], seconds: 700)
        let around = route([at(0), at(2_000, 400), at(10_000)], seconds: 900)
        #expect(closed.isUsed(by: over.polyline))
        #expect(!closed.isUsed(by: crossing.polyline))
        #expect(choose([over, around], closed: [closed])?.expectedTravelTime == 900)
        #expect(choose([over], closed: [closed])?.expectedTravelTime == 500)
    }

    @Test("Driving through the closed part opens it again; crossing it does not")
    func reopened() throws {
        var closed = try #require(ClosedStretch(route: [at(0), at(10_000)], from: 2_000))
        let crossed = [-40.0, -20, 0, 20, 40].map { closed.isOpened(by: at(2_100, $0)) }
        #expect(!crossed.contains(true))
        let driven = stride(from: 1_990.0, through: 2_210, by: 13).map { closed.isOpened(by: at($0)) }
        #expect(driven.contains(true))
    }

    // MARK: - Keeping the own road

    private func decide(left: TimeInterval, rejoin: TimeInterval, direct: TimeInterval) -> RecoveryDecision {
        let candidates = [
            RejoinCandidate(coordinate: at(5_000), alongDistance: 5_000, kind: .lookAhead),
            RejoinCandidate(coordinate: at(10_000), alongDistance: 10_000, kind: .destination),
        ]
        let options = [
            RecoveryOption(
                candidateIndex: 0, etaSeconds: rejoin - left / 2, initialBearingDegrees: nil, beginsWithUTurn: false
            ),
            RecoveryOption(candidateIndex: 1, etaSeconds: direct, initialBearingDegrees: nil, beginsWithUTurn: false),
        ]
        return RouteRecoveryEngine.choose(
            candidates: candidates, options: options,
            event: OffRouteEvent(
                coordinate: at(0), courseDegrees: 90, speedMPS: 13, distanceAlongRoute: 0, currentStepIndex: 0
            ),
            totalDistance: 10_000, expectedTravelTime: left
        )
    }

    @Test("The own road is kept while the way back adds 5 minutes, or 15 percent of a long drive", arguments: [
        (2_340.0, 2_400.0, 1_800.0, true), (1_500, 1_790, 900, true), (1_500, 1_820, 900, false),
        (3_600, 4_130, 1_800, true), (3_600, 4_160, 1_800, false), (1_500, 2_400, 2_500, true),
    ])
    func keepsOwnRoad(left: Double, rejoin: Double, direct: Double, isKept: Bool) {
        let decision = decide(left: left, rejoin: rejoin, direct: direct)
        #expect(decision == (isKept ? .rejoin(candidateIndex: 0) : .abandonToDestination))
    }
}

@Suite("Following a known road")
struct LineFollowerTests {

    private func fix(_ east: Double, _ north: Double = 0, course: Double = 90) -> CLLocation {
        DriveTestRoad.fix(east: east, north: north, course: course, at: Date(timeIntervalSince1970: 1_800_000_000))
    }

    @Test("It counts the meters driven along the line, and starts over when the car leaves it")
    func counts() {
        var follower = LineFollower(DriveLine([at(0), at(5_000)]))
        for east in stride(from: 1_000.0, through: 1_300, by: 20) { follower.update(fix(east, 10)) }
        #expect(abs(follower.meters - 300) < 2)
        follower.update(fix(1_320, 60))
        #expect(!follower.isOn)
        follower.update(fix(1_340))
        #expect(follower.isOn && follower.meters < 1)
    }

    @Test("Driving the other way on the same road is not following it")
    func otherWay() {
        var follower = LineFollower(DriveLine([at(0), at(5_000)]))
        follower.update(fix(1_000, course: 270))
        #expect(!follower.isOn)
    }

    @Test("On a road driven out and back, the heading tells which pass the car is on")
    func outAndBack() throws {
        var follower = LineFollower(DriveLine([at(0), at(3_000), at(0, 5)]))
        follower.update(fix(1_000, course: 270))
        let along = try #require(follower.along)
        #expect(abs(along - 5_000) < 20)
    }
}

import Testing
import Foundation
import CoreLocation
@testable import Steddi

@MainActor
@Suite("Off-route recovery controller")
struct OffRouteRecoveryControllerTests {

    @MainActor
    final class Rig {
        let clock = TestClock()
        let fetcher = FakeFetcher()
        var spoken: [String] = []
        var haptics = 0
        var live = true
        var offRoute = true
        var zones = ZoneAvoidanceService(zones: [])
        var returns = 0
        private(set) var controller: OffRouteRecoveryController!

        init() {
            let clock = self.clock
            controller = OffRouteRecoveryController(
                fetcher: fetcher,
                speak: { [unowned self] in self.spoken.append($0) },
                haptic: { [unowned self] _ in self.haptics += 1 },
                now: { clock.now },
                network: DriveNetwork(returns: { [unowned self] in self.returns })
            )
        }

        func event(east: Double = 2_000, speed: Double = 13, course: Double? = 90) -> OffRouteEvent {
            OffRouteEvent(
                coordinate: DriveTestRoad.point(east: east, north: 150),
                courseDegrees: course,
                speedMPS: speed,
                distanceAlongRoute: east,
                currentStepIndex: 1
            )
        }

        func input(_ plan: RoutePlan, event: OffRouteEvent? = nil) -> OffRouteRecoveryController.Input {
            let event = event ?? self.event()
            return OffRouteRecoveryController.Input(
                event: event,
                plan: plan,
                steps: plan.steps,
                expectedTravelTime: plan.expectedTravelTime ?? 900,
                preferences: RoutePreferences(avoidsTolls: true, avoidsHighways: false),
                zones: zones,
                position: { event.coordinate },
                isLive: { [unowned self] in self.live },
                isOffRoute: { [unowned self] in self.offRoute },
                wayBack: { nil }
            )
        }

        func attempt(_ plan: RoutePlan, event: OffRouteEvent? = nil) async -> OffRouteRecoveryController.Outcome {
            let event = event ?? self.event()
            controller.eventFired(event)
            return await controller.attempt(input(plan, event: event))
        }
    }

    private let saved = DriveTestRoad.savedPlan()
    private var destination: CLLocationCoordinate2D { DriveTestRoad.point(east: 10_000) }

    private func isDestination(_ coordinate: CLLocationCoordinate2D) -> Bool {
        NavigationEngine.haversineDistance(from: coordinate, to: destination) < 1
    }

    @Test("Off a saved route with a cheap way back: the detour is stitched onto the saved tail")
    func rejoinSplices() async {
        let rig = Rig()
        let outcome = await rig.attempt(saved)
        guard case .spliced(let plan, let abandoned) = outcome else {
            Issue.record("expected a splice, got \(outcome)")
            return
        }
        #expect(plan.isSaved)
        #expect(abandoned == saved.savedRouteID)
        #expect(isDestination(plan.polyline.last!))
        #expect(rig.controller.rejoinTimes.count == 1)
        #expect(rig.controller.pendingEvent == nil)
    }

    @Test("Closed road, no rejoin worth taking: the driver gets a route to the destination")
    func abandonRoutesToDestination() async {
        let rig = Rig()
        rig.fetcher.respond = { origin, target in
            let seconds: TimeInterval = self.isDestination(target) ? 400 : 4_000
            return [DriveTestRoad.fetched(from: origin, to: target, seconds: seconds)]
        }
        let outcome = await rig.attempt(saved)
        guard case .directToDestination(let plan) = outcome else {
            Issue.record("expected a destination route, got \(outcome)")
            return
        }
        #expect(plan.kind == .adhoc)
        #expect(isDestination(plan.polyline.last!))
        #expect(rig.controller.rejoinTimes.isEmpty)
        #expect(rig.fetcher.calls.filter { isDestination($0.destination) }.count == 1)
    }

    @Test("Three rejoins in ten minutes, then the fourth deviation goes to the destination; twenty minutes later rejoins are back")
    func budgetIsRolling() async {
        let rig = Rig()
        for _ in 0..<3 {
            guard case .spliced = await rig.attempt(saved) else {
                Issue.record("expected a splice")
                return
            }
            rig.clock.advance(60)
        }
        guard case .directToDestination = await rig.attempt(saved) else {
            Issue.record("expected the spent budget to route to the destination")
            return
        }
        rig.clock.advance(20 * 60)
        guard case .spliced = await rig.attempt(saved) else {
            Issue.record("expected the budget to refill")
            return
        }
    }

    @Test("A road the driver asks for is found even after three ways back were passed up, and is not counted")
    func askedForRoadIgnoresTheBudget() async {
        let rig = Rig()
        for _ in 0..<3 {
            _ = await rig.attempt(saved)
            rig.clock.advance(60)
        }
        #expect(rig.controller.hasGivenUp)
        var input = rig.input(saved)
        input.isAskedFor = true
        let plan = await rig.controller.wayOver(input)
        #expect(plan?.isSaved == true)
        #expect(rig.controller.rejoinTimes.count == 3)
    }

    @Test("A live-routed trip leg still reroutes after three rejoins on an earlier saved leg")
    func liveRouteIsNeverCapped() async {
        let rig = Rig()
        for _ in 0..<3 { _ = await rig.attempt(saved) }
        let live = RoutePlan(
            kind: .adhoc, polyline: saved.polyline, steps: saved.steps,
            expectedTravelTime: nil, mkRoute: nil
        )
        guard case .rerouted(let plan) = await rig.attempt(live) else {
            Issue.record("expected a reroute")
            return
        }
        #expect(isDestination(plan.polyline.last!))
        #expect(rig.fetcher.calls.last?.alternates == true)
    }

    @Test("The rejoin count carries across the legs of a trip and clears for a new drive")
    func budgetSpansTripLegs() async {
        let rig = Rig()
        for _ in 0..<2 { _ = await rig.attempt(saved) }
        rig.controller.reset(keepingBudget: true)
        #expect(rig.controller.rejoinTimes.count == 2)
        rig.controller.reset(keepingBudget: false)
        #expect(rig.controller.rejoinTimes.isEmpty)
    }

    @Test("A reroute takes the slower road when the faster one runs through a no-go zone")
    func rerouteAvoidsZones() async {
        let rig = Rig()
        rig.zones = ZoneAvoidanceService(zones: [ZoneSnapshot(
            id: UUID(), name: "School",
            geometry: .circle(center: DriveTestRoad.point(east: 6_000), radiusMeters: 200), timeWindow: nil
        )])
        rig.fetcher.respond = { origin, target in
            let around = [origin, DriveTestRoad.point(east: 6_000, north: 1_000), target]
            var slow = DriveTestRoad.fetched(from: origin, to: target, seconds: 900)
            slow.polyline = around
            return [DriveTestRoad.fetched(from: origin, to: target, seconds: 600), slow]
        }
        let live = RoutePlan(
            kind: .adhoc, polyline: saved.polyline, steps: saved.steps, expectedTravelTime: nil, mkRoute: nil
        )
        guard case .rerouted(let plan) = await rig.attempt(live) else {
            Issue.record("expected a reroute")
            return
        }
        #expect(plan.polyline.count == 3)
        #expect(plan.expectedTravelTime == 900)
    }

    @Test("Back on the route before the fetch returns: the result is dropped and nothing is charged or spoken")
    func lateResultIsDropped() async {
        let rig = Rig()
        rig.fetcher.onCall = { rig.offRoute = false }
        guard case .dropped = await rig.attempt(saved) else {
            Issue.record("expected the late result to be dropped")
            return
        }
        #expect(rig.controller.rejoinTimes.isEmpty)
        #expect(rig.controller.pendingEvent == nil)
        #expect(rig.spoken.isEmpty)
        #expect(rig.haptics == 0)
    }

    @Test("Drive ended during the fetch: nothing comes back")
    func endedDriveIsDropped() async {
        let rig = Rig()
        rig.fetcher.onCall = { rig.live = false }
        guard case .dropped = await rig.attempt(saved) else {
            Issue.record("expected a drop")
            return
        }
    }

    @Test("Dead cell zone for five minutes: four fetch rounds and one spoken line")
    func deadZoneBacksOff() async {
        let rig = Rig()
        rig.fetcher.fails = true
        rig.controller.eventFired(rig.event())
        var rounds = 0
        for _ in 0..<300 {
            if rig.controller.isAttemptDue {
                rounds += 1
                _ = await rig.controller.attempt(rig.input(saved))
            }
            rig.clock.advance(1)
        }
        #expect(rounds == 4)
        #expect(rig.spoken == [OffRouteRecoveryController.failureLine])
        #expect(rig.haptics == 1)
    }

    @Test("A second miss right after a reroute is handled at once, with no cooldown")
    func noCooldownAfterSuccess() async {
        let rig = Rig()
        let live = RoutePlan(
            kind: .adhoc, polyline: saved.polyline, steps: saved.steps,
            expectedTravelTime: nil, mkRoute: nil
        )
        _ = await rig.attempt(live)
        rig.clock.advance(4)
        rig.controller.eventFired(rig.event(east: 2_200))
        #expect(rig.controller.isAttemptDue)
    }

    @Test("At speed the new route starts four seconds ahead of the car")
    func originLeadsTheCar() async {
        let rig = Rig()
        let event = rig.event(speed: 25, course: 90)
        _ = await rig.attempt(saved, event: event)
        let origin = rig.fetcher.calls[0].origin
        let lead = NavigationEngine.haversineDistance(from: event.coordinate, to: origin)
        #expect(abs(lead - 100) < 2)
        #expect(origin.longitude > event.coordinate.longitude)

        let slow = OffRouteRecoveryController.leadOrigin(event: rig.event(speed: 3), position: nil)
        #expect(NavigationEngine.haversineDistance(from: slow, to: rig.event().coordinate) < 1)
    }

    private var live: RoutePlan {
        RoutePlan(kind: .adhoc, polyline: saved.polyline, steps: saved.steps, expectedTravelTime: nil, mkRoute: nil)
    }

    private func turningBack(from origin: CLLocationCoordinate2D, to target: CLLocationCoordinate2D) -> FetchedRoute {
        var route = DriveTestRoad.fetched(from: origin, to: target, seconds: 300)
        route.polyline = [
            origin, RouteGeometry.offsetCoordinate(origin, distanceMeters: 200, bearingDegrees: 270), target,
        ]
        return route
    }

    @Test("A new route that starts by turning the car around gives way to one from farther ahead")
    func reversingRouteIsAskedAgain() async throws {
        let rig = Rig()
        let event = rig.event(speed: 8)
        rig.fetcher.respond = { origin, target in
            let lead = NavigationEngine.haversineDistance(from: event.coordinate, to: origin)
            return lead < 50
                ? [self.turningBack(from: origin, to: target)]
                : [DriveTestRoad.fetched(from: origin, to: target, seconds: 400)]
        }
        guard case .rerouted(let plan) = await rig.attempt(live, event: event) else {
            Issue.record("expected a reroute")
            return
        }
        #expect(rig.fetcher.calls.count == 2)
        let first = RouteGeometry.bearing(from: plan.polyline[0], to: plan.polyline[1])
        #expect(RouteGeometry.angularDifference(first, 90) < 30)
    }

    @Test("When every way on turns the car around, the driver still gets one, after one more look")
    func reversingRouteIsTheLastResort() async {
        let rig = Rig()
        rig.fetcher.respond = { origin, target in [self.turningBack(from: origin, to: target)] }
        guard case .rerouted(let plan) = await rig.attempt(live) else {
            Issue.record("expected a reroute")
            return
        }
        #expect(rig.fetcher.calls.count == 2)
        #expect(plan.polyline.count == 3)
    }

    /// The first turn is `meters` past the start of the line.
    private func turning(after meters: Double, from origin: CLLocationCoordinate2D, to target: CLLocationCoordinate2D) -> FetchedRoute {
        var route = DriveTestRoad.fetched(from: origin, to: target, seconds: 400)
        let turn = RouteGeometry.offsetCoordinate(
            origin, distanceMeters: meters, bearingDegrees: RouteGeometry.bearing(from: origin, to: target)
        )
        route.steps[1] = NavStep(
            instruction: "Turn right onto Detour Road", distance: meters, coordinate: turn,
            maneuverSymbol: "arrow.turn.up.right"
        )
        return route
    }

    @Test("A first turn too close to make is asked about once more from farther ahead", arguments: [400.0, 700.0])
    func lateTurnIsAskedAgain(fartherSeconds: Double) async {
        let rig = Rig()
        let event = rig.event(speed: 20)
        rig.fetcher.respond = { origin, target in
            guard NavigationEngine.haversineDistance(from: event.coordinate, to: origin) > 150 else {
                return [self.turning(after: 20, from: origin, to: target)]
            }
            var route = self.turning(after: 500, from: origin, to: target)
            route.expectedTravelTime = fartherSeconds
            return [route]
        }
        guard case .rerouted(let plan) = await rig.attempt(live, event: event) else {
            Issue.record("expected a reroute")
            return
        }
        #expect(rig.fetcher.calls.count == 2)
        #expect(plan.expectedTravelTime == (fartherSeconds == 400 ? fartherSeconds : 400))
        let first = plan.steps.first { $0.instruction.contains("Detour") }?.distance
        #expect(first == (fartherSeconds == 400 ? 500 : 20))
    }

    @Test("Missing a turn there was hardly time for does not count as passing up a way back", arguments: [false, true])
    func lateTurnIsNotCounted(hasWayFromFarther: Bool) async {
        let rig = Rig()
        let event = rig.event(speed: 20)
        rig.fetcher.respond = { origin, target in
            let isFarther = NavigationEngine.haversineDistance(from: event.coordinate, to: origin) > 150
            return isFarther && !hasWayFromFarther ? [] : [self.turning(after: 20, from: origin, to: target)]
        }
        guard case .spliced(let plan, _) = await rig.attempt(saved, event: event) else {
            Issue.record("expected a splice")
            return
        }
        let isLate = RecoveryRules.isLate(
            steps: plan.steps, polyline: plan.polyline, car: event.coordinate, speedMPS: event.speedMPS
        )
        #expect(isLate == !hasWayFromFarther)
        #expect(rig.controller.rejoinTimes.count == (hasWayFromFarther ? 1 : 0))
    }

    @Test("Turned away twice at one place: the next way back joins the road half a mile past it")
    func aimsPastTheBarrier() async throws {
        let rig = Rig()
        rig.controller.eventFired(rig.event(), on: saved.polyline)
        rig.controller.returnedToRoute()
        rig.clock.advance(60)
        rig.controller.eventFired(rig.event(), on: saved.polyline)
        #expect(rig.controller.closed.count == 1)
        guard case .spliced = await rig.controller.attempt(rig.input(saved)) else {
            Issue.record("expected a splice")
            return
        }
        let end = DriveTestRoad.point(east: 2_200 + 790).longitude
        #expect(!rig.fetcher.calls.isEmpty)
        #expect(rig.fetcher.calls.allSatisfy { $0.destination.longitude > end })
    }

    @Test("Every way back half a mile past the barrier uses it: two miles past is tried")
    func aimsFartherPast() async {
        let rig = Rig()
        rig.fetcher.respond = { origin, target in
            var route = DriveTestRoad.fetched(from: origin, to: target)
            if target.longitude < DriveTestRoad.point(east: 5_000).longitude {
                route.polyline = [origin, DriveTestRoad.point(east: 2_000), target]
            }
            return [route]
        }
        rig.controller.eventFired(rig.event(), on: saved.polyline)
        rig.controller.returnedToRoute()
        rig.clock.advance(60)
        rig.controller.eventFired(rig.event(), on: saved.polyline)
        guard case .spliced(let plan, _) = await rig.controller.attempt(rig.input(saved)) else {
            Issue.record("expected a splice")
            return
        }
        #expect(!rig.controller.closed[0].isUsed(by: plan.polyline))
    }

    @Test("The connection is back, a third of a mile driven, or a stop with signal: each brings one more look")
    func extraTries() async {
        for reason in ["network", "distance", "stop"] {
            let rig = Rig()
            rig.fetcher.fails = true
            _ = await rig.attempt(saved)
            func isDue(_ driven: Double, _ standing: Double) -> Bool {
                rig.controller.isExtraTryDue(drivenMeters: driven, standingSeconds: standing)
            }
            #expect(!isDue(100, 0))
            if reason == "network" { rig.returns += 1 }
            let driven = reason == "distance" ? 640.0 : 100
            let standing = reason == "stop" ? 6.0 : 0
            rig.clock.advance(29)
            #expect(!isDue(driven, standing))
            rig.clock.advance(1)
            #expect(isDue(driven, standing), "\(reason)")
            if reason == "stop" { #expect(!isDue(driven, standing)) }
        }
    }

    @Test("Reroutes keep the toll and highway choices the drive started with")
    func preferencesCarryThrough() async {
        let rig = Rig()
        _ = await rig.attempt(saved)
        #expect(rig.fetcher.calls.allSatisfy { $0.preferences.avoidsTolls })
    }

    @Test("A stitched detour starts on a spoken instruction and ends without an arrival step")
    func spliceDropsBlankAndArrivalSteps() {
        let polyline = saved.polyline
        let cumulative = RouteGeometry.cumulativeDistances(polyline)
        let alongs = saved.steps.map {
            RouteGeometry.alongDistance(of: $0.coordinate, polyline: polyline, cumulative: cumulative)
        }
        let candidate = RejoinCandidate(
            coordinate: DriveTestRoad.point(east: 3_900), alongDistance: 3_900, kind: .lookAhead
        )
        let recovery = DriveTestRoad.fetched(
            from: DriveTestRoad.point(east: 2_000, north: 150), to: candidate.coordinate
        )
        let plan = OffRouteRecoveryController.splicedPlan(
            recovery: recovery, onto: polyline, cumulative: cumulative, at: candidate,
            steps: saved.steps, alongs: alongs, expectedTravelTime: 900, kind: saved.kind
        )
        #expect(plan?.steps.first?.instruction == "Turn right onto Detour Road")
        #expect(plan?.steps.contains { $0.instruction.isEmpty } == false)
        #expect(plan?.steps.contains { $0.maneuverSymbol == "flag.fill" } == false)
        #expect(plan?.steps.count == 4)
    }
}

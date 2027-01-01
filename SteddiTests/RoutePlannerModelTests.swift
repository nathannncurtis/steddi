import Testing
import Foundation
import CoreLocation
import SwiftData
@testable import Steddi

@MainActor
private final class HeldRouter {
    var waiting: [CheckedContinuation<DirectionsRoute, Error>] = []
    var plans: [RoutePlannerModel.Plan] = []

    func route(_ plan: RoutePlannerModel.Plan) async throws -> DirectionsRoute {
        plans.append(plan)
        return try await withCheckedThrowingContinuation { waiting.append($0) }
    }
}

@Suite("Route planner")
@MainActor
struct RoutePlannerModelTests {
    private let road = TestRoad.bend

    private func answer(_ line: [CLLocationCoordinate2D]) -> DirectionsRoute {
        DirectionsRoute(encodedPolyline: PolylineEncoder.encode(line, precision: 6), distance: 10_000, duration: 900, legs: [])
    }

    private func wait(_ condition: () -> Bool) async {
        for _ in 0..<10_000 where !condition() { await Task.yield() }
        #expect(condition())
    }

    @Test("A late answer for the other direction is dropped, and a failure leaves nothing to save")
    func lateAnswerThenFailure() async throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        let router = HeldRouter()
        let model = RoutePlannerModel(commute: commute, timer: { $0 }, router: router.route)

        model.calculate()
        await wait { router.waiting.count == 1 }
        model.flipDirection()
        await wait { router.waiting.count == 2 }
        router.waiting[0].resume(returning: answer(road.line))
        router.waiting[1].resume(throwing: DirectionsError.noRoute)
        await wait { !model.isCalculating }

        #expect(model.route == nil)
        #expect(!model.canSave)
        #expect(model.message != nil)
        #expect(!model.save(name: "", preferred: true, in: context))
        #expect(commute.orderedRoutes.isEmpty)
    }

    @Test("A planned route through a no-go zone says so")
    func namesTheZone() async throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        let line = answer(road.line)
        let model = RoutePlannerModel(commute: commute, timer: { $0 }, router: { _ in line })
        await model.calculate()?.value
        #expect(model.zoneWarning == nil)

        let spot = road.at(2_500)
        context.insert(NoGoZone(
            latitude: spot.latitude, longitude: spot.longitude, radiusMeters: 200, name: "School zone", isGlobal: true
        ))
        await model.calculate()?.value
        #expect(model.zoneWarning == "Passes through School zone")
        #expect(model.canSave)
    }

    @Test("A finished route saves in the direction shown, ahead of the old one")
    func savesShownDirection() async throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        let old = addRoute(road.line.reversed(), to: commute, direction: .destinationToOrigin, in: context)
        let back = answer(road.line.reversed())
        let model = RoutePlannerModel(commute: commute, timer: { $0 }, router: { _ in back })
        model.flipDirection()
        await wait { !model.isCalculating }
        #expect(model.save(name: "Home run", preferred: true, in: context))
        #expect(commute.preferredRoute(for: .destinationToOrigin)?.name == "Home run")
        #expect(old.rank == 1)
    }

    @Test("A tapped point joins the route where it lies, and Undo removes the last one tapped")
    func waypointOrder() async throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        let route = answer(road.line)
        let model = RoutePlannerModel(commute: commute, timer: { $0 }, router: { _ in route })
        model.calculate()
        await wait { !model.isCalculating }
        model.addWaypoint(road.at(8000))
        model.addWaypoint(road.at(2000))
        #expect(model.waypoints.map { Int((road.along($0) / 1000).rounded()) } == [2, 8])
        model.undoWaypoint()
        #expect(model.waypoints.map { Int((road.along($0) / 1000).rounded()) } == [8])
        await wait { !model.isCalculating }
    }

    @Test("A missing place asks for that place instead of offering another try, and picking it plans the route")
    func missingPlaceIsPicked() async throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        let work = try #require(commute.destination)
        commute.destination = nil
        let route = answer(road.line)
        let model = RoutePlannerModel(commute: commute, timer: { $0 }, router: { _ in route })
        model.calculate()
        #expect(model.remedy == .pick(.destination))

        let home = try #require(commute.origin)
        model.pick(PickedPlace(home), for: .destination, in: context)
        #expect(commute.destination == nil)
        #expect(model.remedy == .pick(.destination))

        model.pick(PickedPlace(work), for: .destination, in: context)
        await wait { !model.isCalculating }
        #expect(model.canSave)
        #expect(model.message == nil)
        #expect(model.remedy == nil)
    }

    @Test("Only a failed request offers another try; a place no road reaches asks for a new place")
    func remedyFitsTheProblem() async throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        let failing = RoutePlannerModel(commute: commute, timer: { $0 }, router: { _ in throw DirectionsError.noRoute })
        failing.calculate()
        await wait { !failing.isCalculating }
        #expect(failing.remedy == .retry)

        let half = answer(road.slice(0, 5000))
        let short = RoutePlannerModel(commute: commute, timer: { $0 }, router: { _ in half })
        short.calculate()
        await wait { !short.isCalculating }
        #expect(short.remedy == .pick(.destination))

        let back = answer(road.slice(0, 5000).reversed())
        let shortBack = RoutePlannerModel(commute: commute, timer: { $0 }, router: { _ in back })
        shortBack.flipDirection()
        await wait { !shortBack.isCalculating }
        #expect(shortBack.remedy == .pick(.destination))
    }

    @Test("The commute's own toll and highway settings reach the router")
    func usesCommutePreferences() async throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        commute.avoidsTolls = true
        commute.avoidsHighways = true
        let router = HeldRouter()
        let model = RoutePlannerModel(commute: commute, timer: { $0 }, router: router.route)
        model.calculate()
        await wait { router.waiting.count == 1 }
        #expect(router.plans.first?.preferences.avoidsTolls == true)
        #expect(router.plans.first?.preferences.avoidsHighways == true)
        router.waiting[0].resume(throwing: DirectionsError.noRoute)
        await wait { !model.isCalculating }
    }

    @Test("The planner opens on the way that has no route yet, or the way just driven")
    func opensOnTheMissingWay() throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        func opens(after driven: CommuteDirection? = nil) -> CommuteDirection {
            RoutePlannerModel(
                commute: commute, direction: driven, timer: { $0 }, router: { _ in throw DirectionsError.noRoute }
            ).direction
        }
        #expect(opens() == .originToDestination)
        #expect(opens(after: .destinationToOrigin) == .destinationToOrigin)
        addRoute(road.line, to: commute, direction: .originToDestination, in: context)
        #expect(opens() == .destinationToOrigin)
        #expect(opens(after: .originToDestination) == .originToDestination)
        addRoute(road.line.reversed(), to: commute, direction: .destinationToOrigin, in: context)
        #expect(opens() == .originToDestination)
    }

    @Test("Adding a point keeps the old line on the map until the new one is known, and Save waits for the time")
    func oldLineStays() async throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        let router = HeldRouter()
        let clock = HeldTimer()
        let model = RoutePlannerModel(commute: commute, timer: clock.time, router: router.route)
        let first = answer(road.line)
        model.calculate()
        await wait { router.waiting.count == 1 }
        router.waiting[0].resume(returning: first)
        await wait { clock.waiting.count == 1 }
        #expect(model.route != nil && !model.isLineOld && !model.canSave)
        clock.waiting[0].resume(returning: first)
        await wait { model.canSave }

        model.addWaypoint(road.at(5000))
        #expect(model.route?.encodedPolyline == first.encodedPolyline)
        #expect(model.isLineOld && !model.canSave)
        await wait { router.waiting.count == 2 }
        router.waiting[1].resume(throwing: DirectionsError.noRoute)
        await wait { !model.isCalculating }
        #expect(model.route == nil && model.message != nil)
    }

    @Test("A time with no traffic in it is shown but not saved as the route's time")
    func timeWithoutTraffic() async throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        let line = answer(road.line)
        let model = RoutePlannerModel(commute: commute, timer: { _ in nil }, router: { _ in line })
        model.calculate()
        await wait { model.canSave }
        #expect(model.seconds == 900 && !model.hasLiveTime)
        #expect(model.save(name: "", preferred: true, in: context))
        #expect(model.savedRoute?.typicalDurationSeconds == nil)

        let live = RoutePlannerModel(commute: commute, timer: { $0 }, router: { _ in line })
        live.calculate()
        await wait { live.canSave }
        #expect(live.hasLiveTime)
        #expect(live.save(name: "", preferred: false, in: context))
        #expect(live.savedRoute?.typicalDurationSeconds == 900)
        #expect(live.savedRoute?.rank == 1)
    }
}

@MainActor
private final class HeldTimer {
    var waiting: [CheckedContinuation<DirectionsRoute?, Never>] = []

    func time(_ route: DirectionsRoute) async -> DirectionsRoute? {
        await withCheckedContinuation { waiting.append($0) }
    }
}

@Suite("The planner's map")
@MainActor
struct RoutePlannerMapTests {

    @Test("It goes to the start once and to the first line once, and stays where the driver moved it")
    func camera() {
        let ends: Set = ["home", "work"]
        var camera = RoutePlannerCamera()
        #expect(camera.next(ends: ends, hasLine: false) == .start)
        #expect(camera.next(ends: ends, hasLine: false) == nil)
        #expect(camera.next(ends: ends, hasLine: true) == .line)
        #expect(camera.next(ends: ends, hasLine: true) == nil)
        #expect(camera.next(ends: ends, hasLine: false) == nil)

        var moved = RoutePlannerCamera()
        _ = moved.next(ends: ends, hasLine: false)
        moved.wasMoved = true
        #expect(moved.next(ends: ends, hasLine: true) == nil)
        #expect(moved.next(ends: ["home", "gym"], hasLine: false) == .start)
    }

    @Test("A tap on a point adds no second one")
    func tapOnAPoint() {
        let points = [CGPoint(x: 100, y: 100)]
        #expect(RoutePlannerMap.isOnPoint(CGPoint(x: 115, y: 115), points: points))
        #expect(!RoutePlannerMap.isOnPoint(CGPoint(x: 120, y: 120), points: points))
    }

    @Test("On a phone held sideways most of the height is left for the route")
    func roomForTheRoute() {
        let edges = RoutePlannerMap.edges(cardHeight: 130, isLandscape: true)
        #expect(edges.top + edges.bottom < 390 / 2)
    }
}

@Suite("Planning a route instead of saving the recorded one")
struct RouteSaveReturnTests {
    private let drive = UUID()
    private let line = MatchedRoute(encodedPolyline: "abc", coordinates: [], distanceMeters: 5)

    @Test("Leaving the planner without saving brings the recorded line back")
    func comesBack() {
        var offer = RouteSaveReturn()
        offer.plan(insteadOf: drive, line: line)
        #expect(offer.isPlanning)
        let back = offer.plannerClosed(saved: false, isDriving: false)
        #expect(back == drive)
        #expect(!offer.isPlanning)
        #expect(offer.line(for: drive)?.encodedPolyline == "abc")
        #expect(offer.line(for: UUID()) == nil)
    }

    @Test("A saved route or a new drive ends the offer")
    func ends() {
        for (saved, isDriving) in [(true, false), (false, true)] {
            var offer = RouteSaveReturn()
            offer.plan(insteadOf: drive, line: line)
            let back = offer.plannerClosed(saved: saved, isDriving: isDriving)
            #expect(back == nil)
            #expect(offer.line(for: drive) == nil)
        }
    }

    @Test("The save sheet says a second route takes the first one's place, and says nothing for the first")
    @MainActor
    func secondRoute() throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        #expect(PostArrivalSheet.replacesNote(commute: commute, direction: .originToDestination) == nil)
        addRoute(TestRoad.bend.line, to: commute, in: context)
        #expect(PostArrivalSheet.replacesNote(commute: commute, direction: .originToDestination)
            == "Steddi will use this one to Work from now on. Your other routes move down.")
        #expect(PostArrivalSheet.replacesNote(commute: commute, direction: .destinationToOrigin) == nil)
    }
}

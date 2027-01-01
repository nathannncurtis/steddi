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
        let model = RoutePlannerModel(commute: commute, router: router.route)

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
        let model = RoutePlannerModel(commute: commute, router: { _ in line })
        await model.calculate()?.value
        #expect(model.zoneWarning == nil)

        let spot = road.at(2_500)
        context.insert(NoGoZone(
            latitude: spot.latitude, longitude: spot.longitude, radiusMeters: 200, name: "School zone", isGlobal: true
        ))
        await model.calculate()?.value
        #expect(model.zoneWarning == "Your route goes through School zone")
        #expect(model.canSave)
    }

    @Test("A finished route saves in the direction shown, ahead of the old one")
    func savesShownDirection() async throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        let old = addRoute(road.line.reversed(), to: commute, direction: .destinationToOrigin, in: context)
        let back = answer(road.line.reversed())
        let model = RoutePlannerModel(commute: commute, router: { _ in back })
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
        let model = RoutePlannerModel(commute: commute, router: { _ in route })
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
        let model = RoutePlannerModel(commute: commute, router: { _ in route })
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
        let failing = RoutePlannerModel(commute: commute, router: { _ in throw DirectionsError.noRoute })
        failing.calculate()
        await wait { !failing.isCalculating }
        #expect(failing.remedy == .retry)

        let half = answer(road.slice(0, 5000))
        let short = RoutePlannerModel(commute: commute, router: { _ in half })
        short.calculate()
        await wait { !short.isCalculating }
        #expect(short.remedy == .pick(.destination))

        let back = answer(road.slice(0, 5000).reversed())
        let shortBack = RoutePlannerModel(commute: commute, router: { _ in back })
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
        let model = RoutePlannerModel(commute: commute, router: router.route)
        model.calculate()
        await wait { router.waiting.count == 1 }
        #expect(router.plans.first?.preferences.avoidsTolls == true)
        #expect(router.plans.first?.preferences.avoidsHighways == true)
        router.waiting[0].resume(throwing: DirectionsError.noRoute)
        await wait { !model.isCalculating }
    }
}

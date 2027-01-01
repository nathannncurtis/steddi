import Testing
import Foundation
import CoreLocation
import SwiftData
@testable import Steddi

private func at(_ latitude: Double, _ longitude: Double) -> CLLocationCoordinate2D {
    CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
}

private func circle(_ name: String, _ latitude: Double, _ longitude: Double, radius: Double = 200,
                    window: TimeWindow? = nil) -> ZoneSnapshot {
    ZoneSnapshot(id: UUID(), name: name,
                 geometry: .circle(center: at(latitude, longitude), radiusMeters: radius), timeWindow: window)
}

private func corridor(_ line: [CLLocationCoordinate2D]) -> ZoneSnapshot {
    ZoneSnapshot(id: UUID(), name: "Avoided road",
                 geometry: .corridor(encodedPolyline: PolylineEncoder.encode(line, precision: 6), bufferMeters: 30),
                 timeWindow: nil)
}

private var utc: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}

/// 2024-01-01 is a Monday.
private func monday(_ hour: Int, _ minute: Int = 0) -> Date {
    utc.date(from: DateComponents(year: 2024, month: 1, day: 1, hour: hour, minute: minute))!
}

@Suite("Zone avoidance: choosing a route")
struct ZoneAvoidanceChoiceTests {
    private let straight = ZoneCandidate(coordinates: [at(0, 0), at(0, 0.1)], duration: 600)
    private let around = ZoneCandidate(
        coordinates: [at(0, 0), at(0.02, 0.02), at(0.02, 0.08), at(0, 0.1)], duration: 900)

    @Test("The clear route wins over a faster one through a zone")
    func clearBeatsFaster() {
        let service = ZoneAvoidanceService(zones: [circle("School zone", 0, 0.05)])
        let choice = service.best(of: [straight, around])
        #expect(choice?.index == 1)
        #expect(choice?.isClear == true)
    }

    @Test("A first route that avoids every zone is kept")
    func clearFirstRouteIsKept() {
        let service = ZoneAvoidanceService(zones: [circle("Elsewhere", 5, 5)])
        #expect(service.best(of: [around, straight])?.index == 0)
        #expect(ZoneAvoidanceService(zones: []).best(of: [around, straight])?.index == 0)
        #expect(service.best(of: []) == nil)
    }

    @Test("Avoiding a freeway picks the road that crosses under it, not the freeway")
    func crossingRoadBeatsAvoidedRoad() {
        let service = ZoneAvoidanceService(zones: [corridor([at(0, 0.04), at(0, 0.058)])])
        let crossing = ZoneCandidate(
            coordinates: [at(0, 0), at(0.02, 0.02), at(0.02, 0.05), at(-0.02, 0.05), at(-0.02, 0.08), at(0, 0.1)],
            duration: 1500)
        let choice = service.best(of: [straight, crossing])
        #expect(choice?.index == 1)
        #expect(choice?.isClear == true)
    }

    @Test("A short avoided road can still be crossed out")
    func shortCorridorCounts() {
        let service = ZoneAvoidanceService(zones: [corridor([at(0, 0.05), at(0, 0.0505)])])
        #expect(!service.validate(straight).isValid)
    }

    @Test("When every route crosses, fewest meters inside wins and the zone is named")
    func leastMetersInside() {
        let service = ZoneAvoidanceService(zones: [circle("School zone", 0, 0.05, radius: 2000)])
        let edge = ZoneCandidate(coordinates: [at(0, 0), at(0.017, 0.05), at(0, 0.1)], duration: 1200)
        let choice = service.best(of: [straight, edge])
        #expect(choice?.index == 1)
        #expect(choice?.isClear == false)
        #expect(choice?.validation.warning == "Your route goes through School zone")
    }

    @Test("A zone around the destination is exempt, one on the way is still avoided")
    func destinationZoneIsExempt() {
        let home = circle("Home block", 0, 0.1)
        let service = ZoneAvoidanceService(zones: [home, circle("Midway", 0, 0.05)])
        let choice = service.best(of: [straight, around])
        #expect(choice?.index == 1)
        #expect(choice?.isClear == true)
        #expect(choice?.validation.exemptZones == [home])
        #expect(choice?.validation.exemptionNotice == "Starts or ends inside Home block")
    }

    @Test("The busy road at the front door: a slightly slower way with less of it is taken, a much slower one is not",
          arguments: [(700.0, 1), (781.0, 0)])
    func lessOfTheHomeZone(duration: TimeInterval, expected: Int) {
        let service = ZoneAvoidanceService(zones: [corridor([at(0, 0), at(0, 0.008)])])
        let side = ZoneCandidate(
            coordinates: [at(0, 0), at(0, 0.002), at(0.02, 0.002), at(0.02, 0.1), at(0, 0.1)], duration: duration
        )
        #expect(service.best(of: [straight, side])?.index == expected)
    }

    @Test("Coming back into the zone around the start counts")
    func reenteringStartZoneCounts() {
        let service = ZoneAvoidanceService(zones: [circle("Home block", 0, 0)])
        let loop = ZoneCandidate(
            coordinates: [at(0, 0), at(0, 0.02), at(0.01, 0.02), at(0.01, 0), at(-0.02, 0)], duration: 600)
        let result = service.validate(loop)
        #expect(result.violationCount == 1)
        #expect(result.exemptZones.count == 1)
    }
}

@Suite("Zone avoidance: time windows")
struct ZoneAvoidanceTimingTests {
    private let route = ZoneCandidate(coordinates: [at(0, 0), at(0, 0.7)], duration: 70 * 60)
    private func school(_ days: Set<Int>) -> ZoneSnapshot {
        circle("School zone", 0, 0.6, window: TimeWindow(daysOfWeek: days, startHour: 7, endHour: 9))
    }

    @Test("A zone that opens during the drive is flagged")
    func opensDuringDrive() {
        let service = ZoneAvoidanceService(zones: [school([2])])
        #expect(!service.validate(route, timing: .departing([monday(6, 30)]), calendar: utc).isValid)
    }

    @Test("A zone that closes before the car gets there is not")
    func closesBeforeArrival() {
        let service = ZoneAvoidanceService(zones: [school([2])])
        #expect(service.validate(route, timing: .departing([monday(8, 30)]), calendar: utc).isValid)
    }

    @Test("Planning in the evening tests the commute's own hours")
    func planningUsesSchedule() {
        let commute = Commute(name: "Work")
        commute.scheduleToDestDays = "2"
        commute.scheduleToDestStartHour = 6
        commute.scheduleToDestEndHour = 8
        let timing = ZoneTiming.planning(
            commute: commute, direction: .originToDestination, from: monday(21), calendar: utc)
        let weekday = ZoneAvoidanceService(zones: [school([2])])
        let weekend = ZoneAvoidanceService(zones: [school([7])])
        #expect(!weekday.validate(route, timing: timing, calendar: utc).isValid)
        #expect(weekend.validate(route, timing: timing, calendar: utc).isValid)
    }

    @Test("Planning without a schedule counts every windowed zone")
    func planningWithoutSchedule() {
        let timing = ZoneTiming.planning(
            commute: Commute(name: "Work"), direction: .destinationToOrigin, from: monday(21), calendar: utc)
        let service = ZoneAvoidanceService(zones: [school([7])])
        #expect(!service.validate(route, timing: timing, calendar: utc).isValid)
    }
}

@Suite("Zone avoidance: detours")
struct ZoneAvoidanceDetourTests {
    private let trip = [at(0, 0), at(0, 0.1)]
    private var direct: ZoneCandidate { ZoneCandidate(coordinates: trip, duration: 600) }

    private static func straightLines(_ points: [CLLocationCoordinate2D]) -> DirectionsRoute {
        let distance = RouteGeometry.cumulativeDistances(points).last ?? 0
        return DirectionsRoute(
            encodedPolyline: PolylineEncoder.encode(points, precision: 6),
            distance: distance, duration: distance / 20, legs: [])
    }

    @Test("When every candidate crosses a zone, the trip goes around it")
    func goesAround() async throws {
        let service = ZoneAvoidanceService(zones: [circle("School zone", 0, 0.05)])
        let plan = try #require(await service.plan([direct], through: trip) { Self.straightLines($0) })
        #expect(plan.isClear)
        #expect(plan.detour != nil)
    }

    @Test("Two zones on the way are both avoided")
    func goesAroundTwo() async throws {
        let service = ZoneAvoidanceService(zones: [circle("One", 0, 0.03), circle("Two", 0, 0.095)])
        let plan = try #require(await service.plan([direct], through: trip) { Self.straightLines($0) })
        #expect(plan.isClear)
    }

    @Test("A clear candidate never asks for a detour")
    func clearNeedsNoDetour() async throws {
        let service = ZoneAvoidanceService(zones: [circle("Elsewhere", 5, 5)])
        let plan = try #require(await service.plan([direct], through: trip) { _ in
            Issue.record("no detour should be requested")
            throw DirectionsError.noRoute
        })
        #expect(plan.index == 0)
        #expect(plan.detour == nil)
    }

    @Test("A zone on the driver's own street does not count when the phone and the pin sit off the road")
    func endsOffTheRoad() async throws {
        let street = ZoneAvoidanceService(zones: [corridor([at(0, 0), at(0, 0.004)]), corridor([at(0, 0.096), at(0, 0.1)])])
        let plan = try #require(await street.plan([direct], through: [at(0.0005, 0), at(0.0005, 0.1)]) { _ in
            Issue.record("no way around should be looked for")
            throw DirectionsError.noRoute
        })
        #expect(plan.isClear)
    }

    @Test("With no way around, the original route comes back with its warning")
    func noWayAround() async throws {
        let service = ZoneAvoidanceService(zones: [circle("School zone", 0, 0.05)])
        let plan = try #require(await service.plan([direct], through: trip) { _ in throw DirectionsError.noRoute })
        #expect(plan.detour == nil)
        #expect(plan.validation.warning == "Your route goes through School zone")
    }

    @Test("A detour keeps plot points in order")
    func plotPointOrder() {
        let points = [at(0, 0), at(0, 0.04), at(0, 0.08), at(0, 0.1)]
        #expect(ZoneAvoidanceService.insertionIndex(at: 1000, on: points, among: points) == 1)
        #expect(ZoneAvoidanceService.insertionIndex(at: 6000, on: points, among: points) == 2)
        #expect(ZoneAvoidanceService.insertionIndex(at: 10_000, on: points, among: points) == 3)
        #expect(ZoneAvoidanceService.insertionIndex(at: 10, on: trip, among: trip) == 1)
    }
}

@MainActor
@Suite("Zone avoidance: saved zones")
struct ZoneAvoidanceLoadingTests {
    @Test("Global zones and the route's own apply; an override drops the global ones")
    func loadsApplyingZones() throws {
        let container = try ModelContainer(
            for: ModelStoreLocator.schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        context.insert(NoGoZone(latitude: 0, longitude: 0.05, radiusMeters: 200, name: "Everywhere"))

        let commute = Commute(name: "Work")
        context.insert(commute)
        let route = Route(rank: 0, encodedPolyline: "")
        let other = Route(rank: 1, encodedPolyline: "")
        context.insert(route)
        context.insert(other)
        commute.routes = [route, other]
        route.noGoZones = [NoGoZone(latitude: 1, longitude: 1, name: "Mine", isGlobal: false)]
        other.noGoZones = [NoGoZone(latitude: 2, longitude: 2, name: "Other", isGlobal: false)]
        try context.save()

        func names(_ service: ZoneAvoidanceService) -> Set<String> { Set(service.zones.compactMap(\.name)) }
        #expect(names(ZoneAvoidanceService(in: context)) == ["Everywhere"])
        #expect(names(ZoneAvoidanceService(in: context, route: route)) == ["Everywhere", "Mine"])
        #expect(names(ZoneAvoidanceService(in: context, commute: commute)) == ["Everywhere", "Mine", "Other"])

        route.overridesGlobalNoGoZones = true
        #expect(names(ZoneAvoidanceService(in: context, route: route)) == ["Mine"])
    }

    @Test("A circle saved by an earlier version steers the route")
    func legacyCircleIsAvoided() throws {
        let container = try ModelContainer(
            for: ModelStoreLocator.schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let zone = NoGoZone(latitude: 0, longitude: 0.05, radiusMeters: 200)
        context.insert(zone)
        try context.save()
        #expect(zone.geometryData == nil)

        let service = ZoneAvoidanceService(in: context)
        let through = ZoneCandidate(coordinates: [at(0, 0), at(0, 0.1)], duration: 600)
        let around = ZoneCandidate(coordinates: [at(0, 0), at(0.02, 0.05), at(0, 0.1)], duration: 900)
        #expect(service.best(of: [through, around])?.index == 1)
    }
}

import CoreLocation
import Foundation
import SwiftData
import Testing
@testable import Steddi

/// A corner closed between 4,000 and 4,600 m of a straight invented road; the way around runs 200 m north of it.
@MainActor
@Suite("Going around part of a saved route")
struct WayAroundTests {

    private let day0 = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        .addingTimeInterval(8 * 3_600)
    private func day(_ number: Int) -> Date { day0.addingTimeInterval(Double(number) * 86_400) }

    private static let around: [(east: Double, north: Double)] = [
        (0, 0), (4_000, 0), (4_000, 200), (4_600, 200), (4_600, 0), (10_000, 0)
    ]

    /// One fix a second at 13 m/s through the corners, standing still at 4,300 m for `stop` seconds.
    private func points(
        through corners: [(east: Double, north: Double)] = WayAroundTests.around, at start: Date, stop: Double = 0
    ) -> [GPSPoint] {
        var time = start
        var result: [GPSPoint] = []
        func add(_ east: Double, _ north: Double) {
            result.append(GPSPoint(from: DriveTestRoad.fix(east: east, north: north, at: time)))
            time = time.addingTimeInterval(1)
        }
        var hasStopped = false
        for (from, to) in zip(corners, corners.dropFirst()) {
            let length = hypot(to.east - from.east, to.north - from.north)
            for along in stride(from: 0, to: length, by: 13) {
                let east = from.east + (to.east - from.east) * along / length
                let north = from.north + (to.north - from.north) * along / length
                add(east, north)
                if stop > 0, !hasStopped, north > 0, east >= 4_300 {
                    hasStopped = true
                    for _ in 0..<Int(stop) { add(east, north) }
                }
            }
        }
        if let last = corners.last { add(last.east, last.north) }
        return result
    }

    private struct Setup {
        let container: ModelContainer
        let route: Route
        let store: SwiftDataDriveStore
        let context: DriveContext
        let offline: OfflineCacheService
    }

    private func setup() throws -> Setup {
        let container = try ModelContainer(
            for: ModelStoreLocator.schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let route = Route(
            rank: 0, encodedPolyline: PolylineEncoder.encode(DriveTestRoad.line(lengthMeters: 10_000), precision: 6),
            name: "River road", typicalDurationSeconds: 900
        )
        route.encodedSteps = Route.encodeNavSteps(
            DriveTestRoad.steps(every: 2_100, lengthMeters: 10_000) + [NavStep(
                instruction: "Arrive at your destination", distance: 1_600,
                coordinate: DriveTestRoad.point(east: 10_000), maneuverSymbol: "flag.fill"
            )]
        )
        container.mainContext.insert(route)
        try container.mainContext.save()
        let offline = OfflineCacheService(directory: temporaryDirectory(), turnFinder: { _ in nil })
        return Setup(
            container: container, route: route, store: SwiftDataDriveStore(container: container, offline: offline),
            context: .place(name: "Work", coordinate: DriveTestRoad.point(east: 10_000)), offline: offline
        )
    }

    private func finish(_ s: Setup, _ points: [GPSPoint], on date: Date, mayAsk: Bool = true) -> WayAroundOffer? {
        s.store.noteWaysAround(routeID: s.route.id, points: points, context: s.context, now: date, mayAsk: mayAsk)
    }

    /// The car 100 m into the street it takes around the corner.
    private let leaving = OffRouteEvent(
        coordinate: DriveTestRoad.point(east: 4_000, north: 100), courseDegrees: 0, speedMPS: 10,
        distanceAlongRoute: 4_000, currentStepIndex: 2
    )

    @Test("Three days around the same corner ask once; twice in a day counts once")
    func asksOnTheThirdDay() throws {
        let s = try setup()
        defer { withExtendedLifetime(s.container) {} }
        #expect(finish(s, points(at: day(0)), on: day(0)) == nil)
        #expect(finish(s, points(at: day(0)), on: day(0)) == nil)
        #expect(finish(s, points(at: day(1)), on: day(1)) == nil)
        #expect(s.route.waysAround.map(\.days.count) == [2])
        // With another question up, it waits for the next drive.
        #expect(finish(s, points(at: day(2)), on: day(2), mayAsk: false) == nil)
        let offer = try #require(finish(s, points(at: day(3)), on: day(3)))
        #expect(offer.destinationName == "Work")

        s.store.answerWayAround(offer, takesIt: false)
        #expect(finish(s, points(at: day(4)), on: day(4)) == nil)
        #expect(PolylineEncoder.decode(s.route.encodedPolyline, precision: 6).count == 101)
    }

    @Test("One drive over the old stretch starts the count over, and days older than 30 fall out")
    func countStartsOver() throws {
        let s = try setup()
        defer { withExtendedLifetime(s.container) {} }
        _ = finish(s, points(at: day(0)), on: day(0))
        _ = finish(s, points(at: day(1)), on: day(1))
        _ = finish(s, points(through: [(0, 0), (10_000, 0)], at: day(2)), on: day(2))
        #expect(s.route.waysAround.isEmpty)

        _ = finish(s, points(at: day(3)), on: day(3))
        _ = finish(s, points(at: day(4)), on: day(4))
        #expect(finish(s, points(at: day(40)), on: day(40)) == nil)
        #expect(s.route.waysAround.first?.days.count == 1)
    }

    @Test("An errand on the way, a hole in the recording and a zone on the route do not count")
    func whatDoesNotCount() throws {
        let s = try setup()
        defer { withExtendedLifetime(s.container) {} }
        _ = finish(s, points(at: day(0), stop: 330), on: day(0))
        #expect(s.route.waysAround.isEmpty)

        let all = points(at: day(0))
        let hole = all.filter { !(4_050...4_550).contains(($0.longitude + 100) * DriveTestRoad.metersPerDegreeLongitude) }
        let late = hole.map { point in
            point.longitude > DriveTestRoad.point(east: 4_300).longitude
                ? GPSPoint(
                    latitude: point.latitude, longitude: point.longitude, altitude: 0, horizontalAccuracy: 5,
                    timestamp: point.timestamp.addingTimeInterval(60), speed: 13
                ) : point
        }
        _ = finish(s, late, on: day(0))
        #expect(s.route.waysAround.isEmpty)

        let line = DriveTestRoad.line(lengthMeters: 10_000)
        #expect(WayAroundTrace(points: all, line: line).ways.count == 1)
        #expect(WayAroundTrace(points: all, line: line, counts: { _, _ in false }).ways.isEmpty)

        // At a light for two minutes on the way is not an errand.
        _ = finish(s, points(at: day(0), stop: 120), on: day(0))
        #expect(s.route.waysAround.count == 1)
    }

    @Test("Yes swaps only that stretch and keeps the name, the other turns and a fresh offline copy")
    func yesSwapsTheStretch() throws {
        let s = try setup()
        defer { withExtendedLifetime(s.container) {} }
        try s.offline.downloadRoute(s.route)
        for number in 0..<2 { _ = finish(s, points(at: day(number)), on: day(number)) }
        let offer = try #require(finish(s, points(at: day(2)), on: day(2)))
        s.store.answerWayAround(offer, takesIt: true)

        let line = PolylineEncoder.decode(s.route.encodedPolyline, precision: 6)
        #expect(RouteGeometry.distance(from: DriveTestRoad.point(east: 4_300, north: 200), toPolyline: line) < 15)
        #expect(RouteGeometry.distance(from: DriveTestRoad.point(east: 4_300), toPolyline: line) > 150)
        #expect(RouteGeometry.distance(from: DriveTestRoad.point(east: 8_000), toPolyline: line) < 2)
        #expect(abs((s.route.distanceMeters ?? 0) - 10_400) < 60)
        #expect(abs((s.route.typicalDurationSeconds ?? 0) - 922) < 25)
        #expect(s.route.name == "River road")
        #expect(s.route.waysAround.isEmpty)
        #expect(s.route.roadTurnsVersion == nil)
        #expect(s.offline.downloadedCopy(of: s.route) != nil)

        let steps = try #require(s.route.savedNavSteps)
        #expect(steps.filter { $0.instruction.contains("Street") }.count == 4)
        #expect(!steps.contains { $0.instruction.contains("Street 3") })
        #expect(steps.last?.instruction == "Arrive at your destination")
        let turns = steps.filter { !$0.instruction.contains("Street") }.dropLast()
        #expect(turns.count == 4)
        #expect(turns.first?.instruction.contains("left") == true)
    }

    @Test("From the second day, leaving there gives the way driven last time; not on the first, nor going elsewhere")
    func redrawsFromTheSecondDay() throws {
        let s = try setup()
        defer { withExtendedLifetime(s.container) {} }
        _ = finish(s, points(at: day(0)), on: day(0))
        func plan(_ event: OffRouteEvent, on date: Date, except: Set<UUID> = []) -> RoutePlan? {
            s.store.planAround(routeID: s.route.id, event: event, context: s.context, now: date, except: except)?.plan
        }
        #expect(plan(leaving, on: day(0).addingTimeInterval(3_600)) == nil)
        let found = try #require(plan(leaving, on: day(1)))
        #expect(found.savedRouteID == s.route.id)
        let first = try #require(found.polyline.first)
        #expect(DriveGeometry.meters(first, leaving.coordinate) < 1)
        #expect(RouteGeometry.distance(from: DriveTestRoad.point(east: 4_300, north: 200), toPolyline: found.polyline) < 15)
        #expect(!found.steps.contains { $0.instruction.contains("Street 1") })
        #expect(found.steps.contains { $0.instruction.contains("Street 5") })
        #expect(abs((found.expectedTravelTime ?? 0) - 540) < 40)

        #expect(plan(leaving, on: day(1), except: Set(s.route.waysAround.map(\.id))) == nil)
        let south = OffRouteEvent(
            coordinate: DriveTestRoad.point(east: 4_000, north: -100), courseDegrees: 180, speedMPS: 10,
            distanceAlongRoute: 4_000, currentStepIndex: 2
        )
        #expect(plan(south, on: day(1)) == nil)
    }

    @Test("Going around again redraws the line with no buzz and no word, and the question waits until the car has parked")
    func quietOnTheRoad() async throws {
        let h = DriveHarness()
        h.useSavedCommute()
        let routeID = try #require(h.store.commute?.savedPlan?.savedRouteID)
        _ = await h.session.start(.commute(id: nil, direction: .originToDestination))
        h.store.aroundPlan = RoutePlan(
            kind: .saved(routeID: routeID),
            polyline: DriveTestRoad.line(lengthMeters: 9_900, north: 150) + [DriveTestRoad.point(east: 10_000)],
            steps: DriveTestRoad.steps(every: 2_000, lengthMeters: 10_000), expectedTravelTime: 900, mkRoute: nil
        )
        h.store.aroundOffer = WayAroundOffer(routeID: routeID, wayID: UUID(), destinationName: "Work")
        h.drive(from: 0, to: 260)
        h.drive(from: 273, to: 400, north: 150)
        await h.session.recoveryTask?.value
        #expect(h.session.drive?.plan.polyline.first?.latitude == DriveTestRoad.point(east: 0, north: 150).latitude)
        #expect(h.fetcher.calls.isEmpty)
        #expect(!h.haptics.contains(.rerouteSuggestion))
        #expect(!h.guidanceSpeech.texts.contains { $0.contains("Rerouting") })
        #expect(h.session.wayAroundOffer == nil)

        h.drive(from: 413, to: 9_900, north: 150)
        h.arrive()
        #expect(h.session.phase == .arrived)
        #expect(h.session.wayAroundOffer == nil)
        h.stand(at: 9_996, seconds: 70)
        #expect(h.session.wayAroundOffer?.routeID == routeID)
        h.session.answerWayAround(true)
        #expect(h.session.wayAroundOffer == nil)
        #expect(h.store.aroundAnswers == [true])
    }
}

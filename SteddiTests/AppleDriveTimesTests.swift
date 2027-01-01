import CoreLocation
import Foundation
import MapKit
import Testing
@testable import Steddi

private let start = CLLocationCoordinate2D(latitude: 39.0, longitude: -98.0)

private func step(_ from: CLLocationCoordinate2D, _ meters: Double, _ bearing: Double) -> CLLocationCoordinate2D {
    RouteGeometry.offsetCoordinate(from, distanceMeters: meters, bearingDegrees: bearing)
}

/// Two invented ways east: straight along the freeway, or 2 km north of it on a surface road.
private enum Ways {
    static let end = step(start, 10_000, 90)
    static let freeway = [start, end]
    static let surface: [CLLocationCoordinate2D] = {
        let up = step(start, 2_000, 0)
        return [start, up, step(up, 10_000, 90), end]
    }()
}

/// A world where Apple takes the freeway unless a point on the surface road is asked for.
private actor FakeApple {
    var jam = 1.0
    var refusal: Error?
    private(set) var estimates = 0
    private(set) var lookups = 0
    private(set) var departures: [Date?] = []

    func set(jam: Double) { self.jam = jam }
    func set(refusal: Error?) { self.refusal = refusal }

    func estimate(_ from: CLLocationCoordinate2D, _ to: CLLocationCoordinate2D, _ departure: Date?) throws -> AppleEstimate {
        estimates += 1
        departures.append(departure)
        if let refusal { throw refusal }
        let onSurface = [from, to].contains { RouteGeometry.distance(from: $0, toPolyline: Ways.freeway) > 500 }
        if onSurface {
            let road = DriveLine(Ways.surface)
            let meters = abs(
                RouteGeometry.alongDistance(of: to, polyline: road.line, cumulative: road.cumulative)
                    - RouteGeometry.alongDistance(of: from, polyline: road.line, cumulative: road.cumulative)
            )
            return AppleEstimate(seconds: meters / 15, meters: meters)
        }
        let meters = RouteGeometry.haversineDistance(from: from, to: to)
        return AppleEstimate(seconds: meters / 30 * jam, meters: meters)
    }

    func routes() throws -> [[CLLocationCoordinate2D]] {
        lookups += 1
        if let refusal { throw refusal }
        return [Ways.freeway]
    }

    nonisolated var client: AppleDriveTimes.Client {
        .init(
            estimate: { from, to, departure, _ in try await self.estimate(from, to, departure) },
            routes: { _, _ in try await self.routes() }
        )
    }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { time } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
}

private func makeService(_ apple: FakeApple, clock: Clock = Clock()) -> DirectionsService {
    DirectionsService(driveTimes: AppleDriveTimes(
        client: apple.client, budget: AppleRequestBudget(now: { clock.now }), now: { clock.now }
    ))
}

private func encoded(_ line: [CLLocationCoordinate2D]) -> String { PolylineEncoder.encode(line, precision: 6) }

@Suite("Drive times along a saved route")
struct AppleDriveTimesTests {

    @Test("A jam on the freeway shows in the saved freeway route's time")
    func jamOnOwnRoads() async throws {
        let apple = FakeApple()
        await apple.set(jam: 3)
        let eta = try await makeService(apple).fetchPathAwareETA(from: start, along: encoded(Ways.freeway))
        #expect(eta.isPathAware)
        #expect(abs(eta.duration - 1_000) < 10)
    }

    @Test("A slower saved road gets its own time, not the freeway's")
    func surfaceRoad() async throws {
        let apple = FakeApple()
        let eta = try await makeService(apple).fetchPathAwareETA(from: start, along: encoded(Ways.surface))
        #expect(eta.isPathAware)
        #expect(abs(eta.duration - 14_000 / 15) < 15)
    }

    @Test("A jammed route loses to a clear saved one")
    func suggestsTheClearRoute() async throws {
        let apple = FakeApple()
        await apple.set(jam: 6)
        let service = makeService(apple)
        let baseline = try await service.fetchPathAwareETA(from: start, along: encoded(Ways.freeway))
        let surface = NavigationStateManager.RerouteCandidate(id: UUID(), encodedPolyline: encoded(Ways.surface))
        let best = await NavigationStateManager.bestReroute(
            candidates: [surface], currentCoord: start, baseline: baseline, basePercentage: 0.15,
            hardMinuteFloor: nil, suppression: .none,
            fetchETA: { try await service.fetchPathAwareETA(from: $0, along: $1) }
        )
        #expect(best?.routeID == surface.id)
    }

    @Test("One check of two routes looks up Apple's roads once and stays small")
    func requestCount() async throws {
        let apple = FakeApple()
        let service = makeService(apple)
        _ = try await service.fetchPathAwareETA(from: start, along: encoded(Ways.freeway))
        _ = try await service.fetchPathAwareETA(from: start, along: encoded(Ways.surface))
        #expect(await apple.lookups == 1)
        #expect(await apple.estimates <= 3)
    }

    @Test("The same question within a minute and a half is not asked again")
    func reuse() async throws {
        let apple = FakeApple()
        let clock = Clock()
        let service = makeService(apple, clock: clock)
        async let first = service.fetchDirectETA(from: start, to: Ways.end)
        async let second = service.fetchDirectETA(from: start, to: Ways.end)
        _ = try await (first, second)
        #expect(await apple.estimates == 1)
        clock.advance(AppleDriveTimes.keepSeconds)
        _ = try await service.fetchDirectETA(from: start, to: Ways.end)
        #expect(await apple.estimates == 2)
    }

    @Test("A failed answer is not kept")
    func failureIsNotKept() async throws {
        let apple = FakeApple()
        let service = makeService(apple)
        await apple.set(refusal: URLError(.timedOut))
        await #expect(throws: (any Error).self) { try await service.fetchDirectETA(from: start, to: Ways.end) }
        await apple.set(refusal: nil)
        #expect(try await service.fetchDirectETA(from: start, to: Ways.end) > 0)
    }

    @Test("Roads Apple won't follow are marked, never passed off as the route's time")
    func unknownRoad() async throws {
        let apple = FakeApple()
        let end = step(start, 12_000, 180)
        let wiggle = (0...24).map { step(step(start, Double($0) * 500, 180), $0.isMultiple(of: 2) ? 0 : 400, 90) }
        let eta = try await makeService(apple).fetchPathAwareETA(from: start, along: encoded(wiggle + [end]))
        #expect(!eta.isPathAware)
        #expect(await apple.estimates <= AppleDriveTimes.maxLegs + 1)
    }

    @Test("Later legs of a long route are asked for at the time they are driven")
    func laterLegs() async throws {
        let apple = FakeApple()
        let clock = Clock()
        _ = try await makeService(apple, clock: clock).fetchPathAwareETA(from: start, along: encoded(Ways.surface))
        let departures = await apple.departures
        #expect(departures.first == .some(nil))
        let last = try #require(departures.last ?? nil)
        #expect(last > clock.now)
    }

    @Test("An OSRM time is replaced, and left out when Apple can't answer")
    func replacesOSRMTime() async throws {
        let apple = FakeApple()
        let service = makeService(apple)
        let planned = DirectionsRoute(encodedPolyline: encoded(Ways.freeway), distance: 10_000, duration: 1, legs: [])
        let timed = await service.withTrafficTime(planned)
        #expect(abs((timed?.duration ?? 0) - 10_000 / 30) < 5)

        let offline = FakeApple()
        await offline.set(refusal: URLError(.notConnectedToInternet))
        let untimed = await makeService(offline).withTrafficTime(planned)
        #expect(untimed?.duration == nil)
    }

    @Test("A commute is timed along its saved route only from that route's start")
    func commute() async throws {
        let service = makeService(FakeApple())
        let line = encoded(Ways.surface)
        #expect(try await service.fetchCommuteETA(from: start, to: Ways.end, savedLine: line).isPathAware)
        let halfway = step(start, 5_000, 90)
        #expect(try await service.fetchCommuteETA(from: halfway, to: Ways.end, savedLine: line).isPathAware == false)
        #expect(try await service.fetchCommuteETA(from: start, to: Ways.end, savedLine: nil).isPathAware == false)
    }
}

@Suite("Apple request budget")
struct AppleRequestBudgetTests {

    @Test("Drive times stop at the limit and resume a minute later")
    func limit() async throws {
        let clock = Clock()
        let budget = AppleRequestBudget(now: { clock.now })
        for _ in 0..<AppleRequestBudget.limit { try await budget.spend() }
        await #expect(throws: AppleRequestBudget.Spent.self) { try await budget.spend() }
        clock.advance(AppleRequestBudget.window)
        try await budget.spend()
    }

    @Test("Routes the driver asked for use up the same minute")
    func driverRequestsCount() async throws {
        let clock = Clock()
        let budget = AppleRequestBudget(now: { clock.now })
        for _ in 0..<AppleRequestBudget.limit { await budget.count() }
        await #expect(throws: AppleRequestBudget.Spent.self) { try await budget.spend() }
    }

    @Test("Starts and reroutes count, and when Apple refuses one the drive times wait while the next reroute still goes out")
    @MainActor
    func startsAndReroutes() async throws {
        let clock = Clock()
        let budget = AppleRequestBudget(now: { clock.now })
        var asked = 0
        var refusal: Error?
        let fetcher = MKRouteFetcher(budget: budget) { _ in
            asked += 1
            if let refusal { throw refusal }
            return []
        }
        func fetch() async throws {
            _ = try await fetcher.routes(
                from: start, to: Ways.end, preferences: .anyRoad, alternates: false
            )
        }
        for _ in 1..<AppleRequestBudget.limit { try await fetch() }
        try await budget.spend()
        await #expect(throws: AppleRequestBudget.Spent.self) { try await budget.spend() }

        clock.advance(AppleRequestBudget.window)
        refusal = URLError(.notConnectedToInternet)
        try? await fetch()
        try await budget.spend()
        refusal = MKError(.loadingThrottled)
        try? await fetch()
        await #expect(throws: AppleRequestBudget.Spent.self) { try await budget.spend() }
        refusal = nil
        try await fetch()
        #expect(asked == AppleRequestBudget.limit + 2)
    }

    @Test("After Apple refuses, nothing is asked for a minute")
    func refusal() async throws {
        let apple = FakeApple()
        let clock = Clock()
        let service = makeService(apple, clock: clock)
        await apple.set(refusal: MKError(.loadingThrottled))
        await #expect(throws: (any Error).self) { try await service.fetchDirectETA(from: start, to: Ways.end) }
        await apple.set(refusal: nil)
        await #expect(throws: AppleRequestBudget.Spent.self) {
            try await service.fetchPathAwareETA(from: start, along: encoded(Ways.freeway))
        }
        #expect(await apple.estimates == 1)
        clock.advance(AppleRequestBudget.window)
        #expect(try await service.fetchDirectETA(from: start, to: Ways.end) > 0)
    }
}

@Suite("Telling routes apart")
struct DriveLineTests {

    @Test("A route is held to its own road where Apple's leaves it")
    func anchor() throws {
        let line = DriveLine(Ways.surface)
        let anchors = line.anchors(against: [Ways.freeway], limit: 3)
        let spot = try #require(anchors.first)
        #expect(anchors.count == 1)
        #expect(RouteGeometry.distance(from: line.point(at: spot), toPolyline: Ways.freeway) > 1_900)
    }

    @Test("The same road drawn a few meters off needs no holding")
    func sameRoad() {
        let shifted = Ways.freeway.map { step($0, 15, 0) }
        #expect(DriveLine(Ways.freeway).anchors(against: [shifted], limit: 3).isEmpty)
    }
}

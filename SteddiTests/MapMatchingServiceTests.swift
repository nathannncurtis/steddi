import Testing
import Foundation
import CoreLocation
@testable import Steddi

/// Answers route requests along one road, as the public server would.
private final class FakeRoadServer {
    let road: TestRoad
    var requests: [URL] = []
    var failuresLeft = 0
    /// A route point near this distance gets a 150 m side trip the driver never made.
    var badSpot: Double?

    init(_ road: TestRoad) { self.road = road }

    func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
        let url = try #require(request.url)
        requests.append(url)
        if failuresLeft > 0 {
            failuresLeft -= 1
            throw URLError(.notConnectedToInternet)
        }
        let stops = url.lastPathComponent.split(separator: ";").map { pair -> Double in
            let parts = pair.split(separator: ",").compactMap { Double($0) }
            return road.along(CLLocationCoordinate2D(latitude: parts[1], longitude: parts[0]))
        }
        var line: [CLLocationCoordinate2D] = []
        var legs: [[String: Any]] = []
        for (from, to) in zip(stops, stops.dropFirst()) {
            var leg = road.slice(from, to)
            if let badSpot, abs(to - badSpot) < 200 {
                leg += [RouteGeometry.offsetCoordinate(road.at(to), distanceMeters: 150, bearingDegrees: 90), road.at(to)]
            }
            legs.append(["distance": RouteGeometry.cumulativeDistances(leg).last ?? 0, "duration": 60])
            line += leg
        }
        let body: [String: Any] = ["code": "Ok", "routes": [[
            "geometry": PolylineEncoder.encode(line, precision: 6),
            "distance": RouteGeometry.cumulativeDistances(line).last ?? 0,
            "duration": 600,
            "legs": legs,
        ] as [String: Any]]]
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        return (try JSONSerialization.data(withJSONObject: body), response)
    }

    func matcher() -> MapMatchingService {
        MapMatchingService(
            transport: { try self.answer($0) },
            turnFinder: { _ in throw DirectionsError.noRoute },
            pause: { _ in }
        )
    }
}

@Suite("Recorded drives become road routes")
struct MapMatchingServiceTests {
    private let road = TestRoad.bend

    private func expectOnRoad(_ line: [CLLocationCoordinate2D]) {
        let result = TestRoad(line)
        for distance in stride(from: 0, through: result.length, by: 25) {
            #expect(CommuteRouteCheck.distance(from: result.at(distance), to: road.line) <= 25)
        }
        for distance in stride(from: 50, through: road.length - 50, by: 25) {
            #expect(CommuteRouteCheck.distance(from: road.at(distance), to: line) <= 25)
        }
    }

    @Test("A long drive never uses the match endpoint, which refuses more than about ten points")
    func longDrive() async throws {
        let server = FakeRoadServer(road)
        let matched = try await server.matcher().matchTrace(road.drive())
        expectOnRoad(matched.coordinates)
        #expect(server.requests.allSatisfy { $0.path.contains("/route/v1/driving/") })
        #expect(matched.gapMeters == 0)
    }

    @Test("GPS lost around a corner follows the road instead of cutting across")
    func gapAroundCorner() async throws {
        let matched = try await FakeRoadServer(road).matcher().matchTrace(road.drive(skipping: 3500...6500))
        expectOnRoad(matched.coordinates)
        #expect(matched.gapMeters > 2000)
        let stretch = try #require(matched.doubtful.first)
        #expect(matched.doubtful.count == 1)
        #expect(abs(stretch.lowerBound - 3500) < 150)
        #expect(abs(stretch.upperBound - 6500) < 150)
        #expect(matched.coverageNote?.contains("GPS dropped out") == true)
    }

    @Test("A side trip the driver never made is taken out of the line")
    func strayRemoved() async throws {
        let server = FakeRoadServer(road)
        server.badSpot = 2500
        let matched = try await server.matcher().matchTrace(road.drive())
        expectOnRoad(matched.coordinates)
        #expect(server.requests.count > 1)
    }

    @Test("One dropped request does not lose any of the route")
    func retriesOnce() async throws {
        let server = FakeRoadServer(road)
        server.failuresLeft = 1
        let matched = try await server.matcher().matchTrace(road.drive())
        expectOnRoad(matched.coordinates)
    }

    @Test("With the server down nothing partial is returned, and Retry works")
    func serverDownThenRetry() async throws {
        let server = FakeRoadServer(road)
        server.failuresLeft = MapMatchingService.attempts
        let matcher = server.matcher()
        await #expect(throws: MapMatchingError.serverUnavailable) { try await matcher.matchTrace(road.drive()) }
        expectOnRoad(try await matcher.matchTrace(road.drive()).coordinates)
    }

    @Test("The line is there before the street names, and does not change when they come")
    @MainActor
    func lineBeforeNames() async throws {
        let server = FakeRoadServer(road)
        var events: [String] = []
        var shown: MatchedRoute?
        let matcher = MapMatchingService(
            transport: { try server.answer($0) },
            turnFinder: { _ in
                events.append("names")
                throw DirectionsError.noRoute
            },
            pause: { _ in }
        )
        let matched = try await matcher.matchTrace(road.drive(), onLine: {
            events.append("line")
            shown = $0
        })
        #expect(events.first == "line")
        #expect(events.contains("names"))
        #expect(shown?.encodedPolyline == matched.encodedPolyline)
    }

    @Test("A hand-drawn stroke with widely spaced points still snaps")
    func drawnStroke() async throws {
        let stroke = stride(from: 0.0, through: 4500, by: 300).enumerated().map { index, distance in
            let spot = road.at(distance)
            return GPSPoint(
                latitude: spot.latitude, longitude: spot.longitude, altitude: 0, horizontalAccuracy: 5,
                timestamp: Date(timeIntervalSince1970: Double(index)), speed: -1
            )
        }
        let matched = try await FakeRoadServer(road).matcher().matchTrace(stroke)
        #expect(abs(matched.distanceMeters - 4500) < 50)
    }

    @Test("A single fix is not a route")
    func tooFewPoints() async {
        let server = FakeRoadServer(road)
        await #expect(throws: MapMatchingError.insufficientPoints) {
            try await server.matcher().matchTrace(Array(road.drive().prefix(1)))
        }
        #expect(server.requests.isEmpty)
    }
}

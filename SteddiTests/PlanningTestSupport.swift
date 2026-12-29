import Foundation
import CoreLocation
import SwiftData
@testable import Steddi

/// An invented road: 5 km north, then 5 km east.
struct TestRoad {
    let line: [CLLocationCoordinate2D]
    let cumulative: [Double]
    var length: Double { cumulative.last ?? 0 }

    static let bend: TestRoad = {
        let start = CLLocationCoordinate2D(latitude: 38.5, longitude: -98.5)
        let corner = RouteGeometry.offsetCoordinate(start, distanceMeters: 5000, bearingDegrees: 0)
        let end = RouteGeometry.offsetCoordinate(corner, distanceMeters: 5000, bearingDegrees: 90)
        return TestRoad([start, corner, end])
    }()

    init(_ line: [CLLocationCoordinate2D]) {
        self.line = line
        cumulative = RouteGeometry.cumulativeDistances(line)
    }

    func at(_ distance: Double) -> CLLocationCoordinate2D {
        RouteGeometry.coordinate(atDistance: distance, polyline: line, cumulative: cumulative) ?? line[0]
    }

    func along(_ point: CLLocationCoordinate2D) -> Double {
        RouteGeometry.alongDistance(of: point, polyline: line, cumulative: cumulative)
    }

    func slice(_ from: Double, _ to: Double) -> [CLLocationCoordinate2D] {
        let corners = line.indices.filter { cumulative[$0] > from && cumulative[$0] < to }.map { line[$0] }
        return [at(from)] + corners + [at(to)]
    }

    /// One fix every 30 m at 15 m/s, swaying 6 m to either side.
    func drive(
        from: Double = 0,
        to: Double? = nil,
        startingAt start: Date = Date(timeIntervalSince1970: 1_800_000_000),
        skipping gap: ClosedRange<Double>? = nil
    ) -> [GPSPoint] {
        stride(from: from, through: to ?? length, by: 30).compactMap { distance in
            if let gap, gap.contains(distance) { return nil }
            let sway = Int(distance / 30).isMultiple(of: 2) ? 45.0 : 225.0
            let spot = RouteGeometry.offsetCoordinate(at(distance), distanceMeters: 6, bearingDegrees: sway)
            return GPSPoint(
                latitude: spot.latitude, longitude: spot.longitude, altitude: 0, horizontalAccuracy: 6,
                timestamp: start.addingTimeInterval((distance - from) / 15), speed: 15
            )
        }
    }
}

func inMemoryContext() throws -> ModelContext {
    let container = try ModelContainer(
        for: ModelStoreLocator.schema,
        configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
    )
    return ModelContext(container)
}

/// Home at the start of the road, Work at its end.
func roadCommute(in context: ModelContext, road: TestRoad = .bend) -> Commute {
    let start = road.at(0), end = road.at(road.length)
    let commute = Commute(
        name: "Work",
        origin: PinnedLocation(name: "Home", latitude: start.latitude, longitude: start.longitude),
        destination: PinnedLocation(name: "Work", latitude: end.latitude, longitude: end.longitude)
    )
    context.insert(commute)
    return commute
}

@discardableResult
func addRoute(
    _ line: [CLLocationCoordinate2D],
    to commute: Commute,
    rank: Int = 0,
    direction: CommuteDirection = .originToDestination,
    in context: ModelContext
) -> Route {
    let route = Route(rank: rank, encodedPolyline: PolylineEncoder.encode(line, precision: 6), direction: direction)
    context.insert(route)
    route.commute = commute
    if commute.routes?.contains(where: { $0.id == route.id }) != true {
        commute.routes = (commute.routes ?? []) + [route]
    }
    return route
}

func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
}

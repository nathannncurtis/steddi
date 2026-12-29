import Foundation
import CoreLocation

/// Turns what the driver draws, taps or types into zone geometry.
final class ZoneDrawingService {
    typealias PlaceSearch = @Sendable (
        _ query: String, _ near: CLLocationCoordinate2D?
    ) async throws -> CLLocationCoordinate2D?

    /// Corridor half-width, on each side of the centerline.
    static let defaultBufferMeters: Double = 30

    private let roads: ZoneRoadService
    private let directionsService: DirectionsService
    private let findPlace: PlaceSearch

    init(
        roads: ZoneRoadService = ZoneRoadService(),
        directionsService: DirectionsService = DirectionsService(),
        findPlace: @escaping PlaceSearch = { query, near in
            try await GeocodingService().search(query: query, proximity: near).first?.coordinate
        }
    ) {
        self.roads = roads
        self.directionsService = directionsService
        self.findPlace = findPlace
    }

    func snapFreehandStroke(_ points: [CLLocationCoordinate2D]) async throws -> ZoneGeometry {
        Self.corridor(try await roads.match(stroke: points))
    }

    func dotToDotCorridor(waypoints: [CLLocationCoordinate2D]) async throws -> ZoneGeometry {
        guard waypoints.count >= 2 else { throw ZoneDrawingError.insufficientWaypoints }
        do {
            let route = try await directionsService.fetchViaRoute(points: waypoints)
            return .corridor(encodedPolyline: route.encodedPolyline, bufferMeters: Self.defaultBufferMeters)
        } catch DirectionsError.noRoute {
            throw ZoneDrawingError.snapFailed
        }
    }

    func namedRoadCorridor(
        roadName: String,
        startLocation: String,
        endLocation: String,
        proximity: CLLocationCoordinate2D? = nil
    ) async throws -> ZoneGeometry {
        let findPlace = self.findPlace
        async let startPlace = findPlace("\(roadName) \(startLocation)", proximity)
        async let endPlace = findPlace("\(roadName) \(endLocation)", proximity)
        guard let start = try await startPlace, let end = try await endPlace else {
            throw ZoneDrawingError.geocodingFailed
        }
        return Self.corridor(try await roads.follow(roadName: roadName, from: start, to: end))
    }

    private static func corridor(_ line: [CLLocationCoordinate2D]) -> ZoneGeometry {
        .corridor(
            encodedPolyline: PolylineEncoder.encode(line, precision: 6),
            bufferMeters: defaultBufferMeters
        )
    }
}

enum ZoneDrawingError: Error, LocalizedError {
    case insufficientWaypoints
    case insufficientStroke
    case geocodingFailed
    case snapFailed
    case partialMatch
    case roadNotMatched

    var errorDescription: String? {
        switch self {
        case .insufficientWaypoints: return "Tap at least two points along the road."
        case .insufficientStroke: return "Drag along the road to trace it."
        case .geocodingFailed: return "Couldn't find both ends of that road. Try cross streets."
        case .snapFailed: return "Couldn't match that to a road. Zoom in and try again."
        case .partialMatch: return "Only part of that line is on a road. Zoom in and trace it again."
        case .roadNotMatched: return "Couldn't match that road. Check its name, or trace it with Draw."
        }
    }
}

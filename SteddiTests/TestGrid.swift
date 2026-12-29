import Foundation
import CoreLocation
@testable import Steddi

/// Flat grid in meters around a point in open Nebraska farmland.
enum TestGrid {
    static let origin = CLLocationCoordinate2D(latitude: 40, longitude: -100)
    private static let metersPerDegree = 111_195.0

    static func at(_ east: Double, _ north: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(
            latitude: origin.latitude + north / metersPerDegree,
            longitude: origin.longitude + east / (metersPerDegree * cos(origin.latitude * .pi / 180))
        )
    }

    static func meters(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        RouteGeometry.haversineDistance(from: a, to: b)
    }
}

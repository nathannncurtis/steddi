import CoreLocation
import Foundation

/// The route from a trip stop to the one after it, fetched while there was still a signal.
struct KeptLeg {
    static let freshSeconds: TimeInterval = 10 * 60
    static let freshMeters = 152.4
    static let usableSeconds: TimeInterval = 12 * 60 * 60
    static let usableMeters = 243.8
    /// Older than this when the car leaves, it is checked against the traffic behind the driver's back.
    static let trafficSeconds: TimeInterval = 5 * 60
    /// The second request goes out this long before the stop.
    static let nearStopSeconds: TimeInterval = 10 * 60

    let from: CLLocationCoordinate2D
    let to: CLLocationCoordinate2D
    let preferences: RoutePreferences
    let choice: DriveRouteChoice.Start
    let fetchedAt: Date
    /// Asked for shortly before the stop, or at it.
    let isNearStop: Bool

    var seconds: TimeInterval { choice.routes.first?.expectedTravelTime ?? 0 }

    /// False once the stops or the trip's road choices were changed.
    func leads(to destination: CLLocationCoordinate2D, with wanted: RoutePreferences) -> Bool {
        to.latitude == destination.latitude && to.longitude == destination.longitude
            && preferences.avoidsTolls == wanted.avoidsTolls && preferences.avoidsHighways == wanted.avoidsHighways
    }

    func isUsable(from position: CLLocationCoordinate2D, at now: Date) -> Bool {
        now.timeIntervalSince(fetchedAt) <= Self.usableSeconds
            && RouteGeometry.haversineDistance(from: from, to: position) <= Self.usableMeters
    }

    /// As good as asking again.
    func isFresh(from position: CLLocationCoordinate2D, at now: Date) -> Bool {
        now.timeIntervalSince(fetchedAt) <= Self.freshSeconds
            && RouteGeometry.haversineDistance(from: from, to: position) <= Self.freshMeters
    }
}

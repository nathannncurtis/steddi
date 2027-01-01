import Foundation
import CoreLocation

/// What the split view's button already found, kept for the full screen that has to show it.
@MainActor
struct CarPlayFoundStart {
    static let maxAge: TimeInterval = 120
    static let maxMovedMeters = 152.0

    private static var waiting: CarPlayFoundStart?

    let name: String
    let outcome: DriveStartOutcome
    let place: CLLocation?
    let foundAt: Date

    static func leave(_ found: CarPlayFoundStart?) { waiting = found }

    /// Hands it over once, and only while the route still starts where the car is.
    static func take(at place: CLLocation?, now: Date) -> CarPlayFoundStart? {
        guard let found = waiting else { return nil }
        waiting = nil
        guard now.timeIntervalSince(found.foundAt) <= maxAge else { return nil }
        if let from = found.place, let place, place.distance(from: from) > maxMovedMeters { return nil }
        return found
    }
}

import Foundation
import SwiftData
import CoreLocation

/// One stop of a trip; its saved route is the leg that ends here.
@Model
final class TripStop {
    var id: UUID
    var order: Int                 // 0-indexed position in the trip
    var name: String
    var latitude: Double
    var longitude: Double
    var address: String?
    var notes: String?             // User memo, e.g. "lunch spot", "photo op"
    var arrivalTime: Date?         // Captured when the user arrives
    /// True while the name is only its place in the list, because Apple had none to give yet.
    var needsName: Bool?

    /// Optional saved route for the leg ENDING at this stop.
    @Relationship(deleteRule: .cascade)
    var savedRoute: Route?

    // Per-leg toll/highway overrides (nil = use Trip defaults)
    var avoidsTolls: Bool?
    var avoidsHighways: Bool?

    var trip: Trip?

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    init(
        order: Int,
        name: String,
        latitude: Double,
        longitude: Double,
        address: String? = nil,
        notes: String? = nil
    ) {
        self.id = UUID()
        self.order = order
        self.name = name
        self.latitude = latitude
        self.longitude = longitude
        self.address = address
        self.notes = notes
    }

    static func placeholder(at index: Int) -> String { "Stop \(index + 1)" }

    func rename(to name: String) {
        guard name != self.name else { return }
        self.name = name
        needsName = nil
    }

    func take(_ found: PlaceLookup.Found) {
        guard needsName == true else { return }
        name = found.name
        address = address ?? found.address
        needsName = nil
    }

    /// Points the stop at a new place. Saved legs into and out of the old spot no longer fit, so they go.
    func move(to name: String, address: String?, coordinate: CLLocationCoordinate2D) {
        let ordered = trip?.orderedStops ?? []
        let next = ordered.first { $0.order > order }
        for stop in [self, next].compactMap({ $0 }) {
            guard let leg = stop.savedRoute else { continue }
            stop.savedRoute = nil
            leg.modelContext?.delete(leg)
        }
        self.name = name
        self.address = address
        needsName = nil
        trip?.changedAt = Date()
        latitude = coordinate.latitude
        longitude = coordinate.longitude
    }
}

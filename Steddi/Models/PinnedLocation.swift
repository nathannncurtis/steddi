import Foundation
import SwiftData
import CoreLocation

@Model
final class PinnedLocation {
    var id: UUID
    var name: String
    var latitude: Double
    var longitude: Double
    var address: String?
    var icon: String // SF Symbol name
    /// `PlaceCategory` key. The default must stay "": the icon backfill looks for empty categories on migrated pins.
    var category: String = ""
    var createdAt: Date
    var sortOrder: Int

    @Relationship(deleteRule: .nullify, inverse: \Commute.origin)
    var commutesAsOrigin: [Commute]?

    @Relationship(deleteRule: .nullify, inverse: \Commute.destination)
    var commutesAsDestination: [Commute]?

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    init(
        name: String,
        latitude: Double,
        longitude: Double,
        address: String? = nil,
        icon: String = "mappin.circle.fill",
        category: String = PlaceCategory.other.key,
        sortOrder: Int = 0
    ) {
        self.id = UUID()
        self.name = name
        self.latitude = latitude
        self.longitude = longitude
        self.address = address
        self.icon = icon
        self.category = category
        self.createdAt = Date()
        self.sortOrder = sortOrder
    }

    var resolvedCategory: PlaceCategory {
        PlaceCategory.category(for: category)
    }

    /// Names of commutes that stop working if this place is deleted.
    var dependentCommuteNames: [String] {
        Set(((commutesAsOrigin ?? []) + (commutesAsDestination ?? [])).map(\.name)).sorted()
    }

    /// Shown before deleting the place, or nil when no commute uses it.
    var deletionWarning: String? {
        let names = dependentCommuteNames
        guard !names.isEmpty else { return nil }
        let list = names.formatted(.list(type: .and))
        return names.count == 1
            ? "\(list) uses this place. It can't start until you pick a new one."
            : "\(list) use this place. They can't start until you pick a new one."
    }
}

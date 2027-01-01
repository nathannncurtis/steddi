import CoreLocation
import SwiftData

/// A place being named and given an icon, before it is saved.
struct PlaceDraft {
    var name = ""
    private(set) var category = PlaceCategory.other
    private(set) var icon = PlaceCategory.other.symbol
    private var hasPickedIcon = false

    init(name: String = "", category: PlaceCategory = .other) {
        self.name = name
        self.category = category
        icon = category.symbol
    }

    mutating func choose(_ category: PlaceCategory) {
        self.category = category
        if !hasPickedIcon { icon = category.symbol }
    }

    mutating func pick(icon: String) {
        self.icon = icon
        hasPickedIcon = true
    }

    /// Nothing is left behind when the save fails, so a second try makes one place.
    @MainActor
    func save(
        at coordinate: CLLocationCoordinate2D, address: String?, in context: ModelContext,
        commit: @MainActor (ModelContext) throws -> Void = { try $0.save() }
    ) throws {
        let place = PinnedLocation(
            name: name, latitude: coordinate.latitude, longitude: coordinate.longitude, address: address,
            icon: icon, category: category.key, sortOrder: PinnedLocation.nextSortOrder(in: context)
        )
        context.insert(place)
        do {
            try commit(context)
        } catch {
            context.delete(place)
            throw error
        }
    }
}

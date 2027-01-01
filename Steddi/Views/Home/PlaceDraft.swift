import CoreLocation
import MapKit
import SwiftData

/// A place being named and given an icon, before it is saved.
struct PlaceDraft {
    var name = ""
    private(set) var category = PlaceCategory.other
    private(set) var icon = PlaceCategory.other.symbol
    private var hasPickedIcon = false
    private var hasTyped = false
    private var isFilledIn = false

    init(name: String = "", category: PlaceCategory = .other) {
        self.name = name
        self.category = category
        icon = category.symbol
    }

    /// The nearest address may be a stranger's house, so the first letter typed replaces it.
    mutating func type(_ text: String) {
        guard text != name else { return }
        let isAddition = text.count == name.count + 1 && text.hasPrefix(name)
        name = isFilledIn && isAddition ? String(text.suffix(1)) : text
        hasTyped = true
        isFilledIn = false
    }

    /// Changes nothing once the driver has typed.
    mutating func fill(name found: String) {
        guard !hasTyped, name.isEmpty, !found.isEmpty else { return }
        name = found
        isFilledIn = true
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

enum PlaceLookup {
    /// What Apple calls a spot on the map. Nil without a connection.
    @MainActor
    static func at(_ coordinate: CLLocationCoordinate2D) async -> (name: String, address: String?)? {
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        guard let request = MKReverseGeocodingRequest(location: location),
              let item = try? await request.mapItems.first else { return nil }
        let address = item.addressRepresentations?.fullAddress(includingRegion: false, singleLine: true)
        return (item.name ?? "", address)
    }
}

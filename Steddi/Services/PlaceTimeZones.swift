import CoreLocation
import Foundation

/// The time zone each destination is in, asked for once per place and then kept.
@MainActor
final class PlaceTimeZones {
    static let shared = PlaceTimeZones()
    nonisolated static let key = "steddi.placeTimeZones"
    private static let maxPlaces = 200

    private let defaults: UserDefaults
    private let lookUp: (CLLocationCoordinate2D) async -> TimeZone?

    init(
        defaults: UserDefaults = .standard,
        lookUp: @escaping (CLLocationCoordinate2D) async -> TimeZone? = { place in
            let location = CLLocation(latitude: place.latitude, longitude: place.longitude)
            return try? await CLGeocoder().reverseGeocodeLocation(location).first?.timeZone
        }
    ) {
        self.defaults = defaults
        self.lookUp = lookUp
    }

    /// Nil when it is not known and cannot be found out now.
    func zone(at place: CLLocationCoordinate2D) async -> TimeZone? {
        let name = String(format: "%.2f,%.2f", place.latitude, place.longitude)
        if let known = stored[name].flatMap(TimeZone.init(identifier:)) { return known }
        guard let found = await lookUp(place) else { return nil }
        var all = stored
        if all.count >= Self.maxPlaces { all.removeAll() }
        all[name] = found.identifier
        defaults.set(all, forKey: Self.key)
        return found
    }

    private var stored: [String: String] { defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:] }
}

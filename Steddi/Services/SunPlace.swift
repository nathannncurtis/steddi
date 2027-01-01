import CoreLocation
import Foundation

/// Roughly where the phone was last, rounded to whole degrees. Only for working out sunrise and sunset
/// before there is a position.
struct SunPlace: Equatable {
    static let key = "steddi.sunPlace"

    var latitude: Int
    var longitude: Int
    /// In another time zone the old place would be wrong, so it is forgotten there.
    var timeZone: String

    init(_ coordinate: CLLocationCoordinate2D, timeZone: TimeZone = .current) {
        latitude = Int(coordinate.latitude.rounded())
        longitude = Int(coordinate.longitude.rounded())
        self.timeZone = timeZone.identifier
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: Double(latitude), longitude: Double(longitude))
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set("\(latitude) \(longitude) \(timeZone)", forKey: Self.key)
    }

    static func load(from defaults: UserDefaults = .standard, timeZone: TimeZone = .current) -> SunPlace? {
        guard let stored = defaults.string(forKey: key) else { return nil }
        let parts = stored.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count == 3, parts[2] == timeZone.identifier,
              let latitude = Int(parts[0]), let longitude = Int(parts[1]),
              abs(latitude) <= 90, abs(longitude) <= 180 else {
            defaults.removeObject(forKey: key)
            return nil
        }
        return SunPlace(
            CLLocationCoordinate2D(latitude: Double(latitude), longitude: Double(longitude)), timeZone: timeZone
        )
    }
}

import CoreLocation
import Foundation

/// Roughly where the phone was last, rounded to whole degrees. Only for working out sunrise and sunset
/// before there is a position.
struct SunPlace: Codable, Equatable {
    static let folder = URL.applicationSupportDirectory.appending(path: "SunPlace", directoryHint: .isDirectory)
    private static let file = "place.json"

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

    /// Encrypted until the phone is first unlocked after a restart; it must stay readable on a locked phone.
    func save(in folder: URL = Self.folder) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(
            to: folder.appending(path: Self.file),
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
    }

    static func load(from folder: URL = Self.folder, timeZone: TimeZone = .current) -> SunPlace? {
        let url = folder.appending(path: file)
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let place = try? JSONDecoder().decode(SunPlace.self, from: data), place.timeZone == timeZone.identifier,
              abs(place.latitude) <= 90, abs(place.longitude) <= 180 else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return place
    }
}

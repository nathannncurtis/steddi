import CoreLocation
import Foundation

/// The phone's last position and when it was there, kept for checks that run before any new fix.
enum StoredPosition {
    static let key = "steddi.lastPosition"
    private static let saveSeconds: TimeInterval = 60

    static func save(_ coordinate: CLLocationCoordinate2D, at date: Date, in defaults: UserDefaults = .standard) {
        if let last = load(from: defaults), abs(date.timeIntervalSince(last.at)) < saveSeconds { return }
        defaults.set([coordinate.latitude, coordinate.longitude, date.timeIntervalSince1970], forKey: key)
    }

    static func load(from defaults: UserDefaults = .standard) -> (coordinate: CLLocationCoordinate2D, at: Date)? {
        guard let values = defaults.array(forKey: key) as? [Double], values.count == 3 else { return nil }
        return (
            CLLocationCoordinate2D(latitude: values[0], longitude: values[1]), Date(timeIntervalSince1970: values[2])
        )
    }
}

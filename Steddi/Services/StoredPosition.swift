import CoreLocation
import Foundation

/// The phone's last position and when it was there, kept for checks that run before any new fix.
struct StoredPosition: Codable, Equatable {
    static let folder = URL.applicationSupportDirectory.appending(path: "LastPosition", directoryHint: .isDirectory)
    static let saveSeconds: TimeInterval = 60
    private static let file = "position.json"

    var latitude: Double
    var longitude: Double
    var at: Date

    init(_ coordinate: CLLocationCoordinate2D, at date: Date) {
        latitude = coordinate.latitude
        longitude = coordinate.longitude
        at = date
    }

    /// Encrypted until the phone is first unlocked after a restart; commute checks run on a locked phone.
    func save(in folder: URL = Self.folder) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(
            to: folder.appending(path: Self.file),
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
    }

    static func load(from folder: URL = Self.folder) -> StoredPosition? {
        guard let data = try? Data(contentsOf: folder.appending(path: file)) else { return nil }
        return try? JSONDecoder().decode(StoredPosition.self, from: data)
    }
}

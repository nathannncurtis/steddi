import Foundation

/// The route and place of the drive in progress, on disk, so a killed app can pick it back up.
@MainActor
final class FileDriveArchive: DriveArchiving {

    private let directory: URL
    private var snapshotURL: URL { directory.appendingPathComponent("drive.json") }

    init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ActiveDrive", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    func save(_ snapshot: DriveSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: snapshotURL, options: .atomic)
    }

    func touch(lastFixAt: Date) {
        guard var snapshot = load() else { return }
        snapshot.lastFixAt = lastFixAt
        save(snapshot)
    }

    func load() -> DriveSnapshot? {
        guard let data = try? Data(contentsOf: snapshotURL) else { return nil }
        return try? JSONDecoder().decode(DriveSnapshot.self, from: data)
    }

    func clear() {
        try? FileManager.default.removeItem(at: snapshotURL)
    }
}

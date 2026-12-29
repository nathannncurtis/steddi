import Foundation

/// The drive in progress, on disk, so a killed app can pick it back up.
@MainActor
final class FileDriveArchive: DriveArchiving {

    private let directory: URL
    private var snapshotURL: URL { directory.appendingPathComponent("drive.json") }
    private var traceURL: URL { directory.appendingPathComponent("trace.jsonl") }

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

    func appendTrace(_ newPoints: [GPSPoint], lastFixAt: Date) {
        if !newPoints.isEmpty {
            let encoder = JSONEncoder()
            var lines = Data()
            for point in newPoints {
                guard let line = try? encoder.encode(point) else { continue }
                lines.append(line)
                lines.append(0x0A)
            }
            if let handle = try? FileHandle(forWritingTo: traceURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: lines)
            } else {
                try? lines.write(to: traceURL, options: .atomic)
            }
        }
        if var snapshot = loadSnapshot() {
            snapshot.lastFixAt = lastFixAt
            save(snapshot)
        }
    }

    func load() -> (snapshot: DriveSnapshot, trace: [GPSPoint])? {
        guard let snapshot = loadSnapshot() else { return nil }
        let decoder = JSONDecoder()
        let trace = ((try? Data(contentsOf: traceURL)) ?? Data())
            .split(separator: 0x0A)
            .compactMap { try? decoder.decode(GPSPoint.self, from: Data($0)) }
        return (snapshot, trace)
    }

    func clear() {
        try? FileManager.default.removeItem(at: snapshotURL)
        try? FileManager.default.removeItem(at: traceURL)
    }

    private func loadSnapshot() -> DriveSnapshot? {
        guard let data = try? Data(contentsOf: snapshotURL) else { return nil }
        return try? JSONDecoder().decode(DriveSnapshot.self, from: data)
    }
}

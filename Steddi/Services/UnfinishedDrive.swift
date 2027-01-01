import CoreLocation
import Foundation

/// A commute drive as it ended, arrived or not.
struct CommuteDriveEnd {
    let commuteID: UUID
    let direction: CommuteDirection
    let arrived: Bool
    let startedAt: Date
    let endedAt: Date
    let start: CLLocationCoordinate2D?
    let end: CLLocationCoordinate2D?
    let destination: CLLocationCoordinate2D?
}

/// The commute drive that ended on the way, as at a store, so that the next start goes on with it.
struct UnfinishedDrive: Codable, Equatable {
    static let key = "steddi.unfinishedCommuteDrive"
    static let lastsSeconds: TimeInterval = 3 * 60 * 60
    /// A drive this short that got nowhere was a mistaken tap.
    static let mistakeSeconds: TimeInterval = 2 * 60
    static let nearMeters: Double = 805

    let commuteID: UUID
    let direction: CommuteDirection
    let endedAt: Date
    /// Going on with it was not what the driver wanted, so the next start asks.
    var asks = false

    static func current(in defaults: UserDefaults = .standard, now: Date) -> UnfinishedDrive? {
        guard let data = defaults.data(forKey: key),
              let saved = try? JSONDecoder().decode(UnfinishedDrive.self, from: data),
              (0...lastsSeconds).contains(now.timeIntervalSince(saved.endedAt)) else { return nil }
        return saved
    }

    static func began(commuteID: UUID, direction: CommuteDirection, in defaults: UserDefaults = .standard) {
        guard let saved = stored(in: defaults),
              saved.commuteID != commuteID || saved.direction != direction else { return }
        defaults.removeObject(forKey: key)
    }

    static func ended(_ drive: CommuteDriveEnd, in defaults: UserDefaults = .standard) {
        func meters(_ a: CLLocationCoordinate2D?, _ b: CLLocationCoordinate2D?) -> Double? {
            guard let a, let b else { return nil }
            return DriveGeometry.meters(a, b)
        }
        if drive.arrived || meters(drive.end, drive.destination).map({ $0 <= nearMeters }) ?? false {
            return forget(drive.commuteID, in: defaults)
        }
        if drive.endedAt.timeIntervalSince(drive.startedAt) < mistakeSeconds,
           meters(drive.start, drive.end) ?? 0 <= nearMeters {
            guard var saved = stored(in: defaults), saved.commuteID == drive.commuteID else { return }
            saved.asks = true
            return save(saved, in: defaults)
        }
        save(
            UnfinishedDrive(commuteID: drive.commuteID, direction: drive.direction, endedAt: drive.endedAt),
            in: defaults
        )
    }

    static func forget(_ commuteID: UUID, in defaults: UserDefaults = .standard) {
        if stored(in: defaults)?.commuteID == commuteID { defaults.removeObject(forKey: key) }
    }

    private static func stored(in defaults: UserDefaults) -> UnfinishedDrive? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(UnfinishedDrive.self, from: $0) }
    }

    private static func save(_ drive: UnfinishedDrive, in defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(drive) { defaults.set(data, forKey: key) }
    }
}

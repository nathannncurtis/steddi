import Foundation

/// The words of a leave alert, with what changes in them as the time to leave comes and goes.
struct LeaveWords: Codable, Equatable, Sendable {
    /// Used as it is when there is no time to leave by.
    var title: String
    var detail: String
    var leaveBy: Date?
    var driveSeconds: TimeInterval?
    var destinationName: String

    func text(at time: Date) -> (title: String, body: String) {
        guard let leaveBy else { return (title, detail) }
        guard leaveBy <= time else {
            return ("Leave by \(leaveBy.formatted(date: .omitted, time: .shortened)) for \(destinationName)", detail)
        }
        let arrival = driveSeconds.map {
            "You would arrive around \(time.addingTimeInterval($0).formatted(date: .omitted, time: .shortened))."
        }
        return ("Leave now for \(destinationName)", [detail, arrival].compactMap { $0 }.joined(separator: " "))
    }
}

/// What the driver was already told about a departure, so the same news is not told twice.
struct CommuteAlertHistory {
    static let keyPrefix = "steddi.commuteAlert."
    /// A louder alert has to be this much worse than the last one that made a sound.
    static let growthMinutes = 10
    static let growthAfterDismissMinutes = 15
    static let maximumSounds = 2

    struct Told: Codable, Equatable, Sendable {
        let departure: Date
        let departsBy: Date
        var words: LeaveWords
        var checkedAt: Date
        var isAboutTraffic: Bool
        var delayMinutes: Int
        var loudDelayMinutes: Int
        var sounds: Int
        var isDismissed = false
        /// When "Remind Me Later" comes back.
        var remindAt: Date?
    }

    enum Delivery: Equatable, Sendable {
        case sound
        case quiet
        case remove
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    static func key(commuteId: UUID, direction: CommuteDirection) -> String {
        "\(keyPrefix)\(commuteId.uuidString).\(direction.rawValue)"
    }

    /// Nil when nothing was told yet about this departure.
    func told(commuteId: UUID, direction: CommuteDirection, departure: DepartureWindow) -> Told? {
        latest(commuteId: commuteId, direction: direction).flatMap {
            abs($0.departure.timeIntervalSince(departure.opens)) < DepartureLog.sameDepartureSeconds ? $0 : nil
        }
    }

    func latest(commuteId: UUID, direction: CommuteDirection) -> Told? {
        defaults.data(forKey: Self.key(commuteId: commuteId, direction: direction))
            .flatMap { try? JSONDecoder().decode(Told.self, from: $0) }
    }

    func save(_ told: Told, commuteId: UUID, direction: CommuteDirection) {
        guard let data = try? JSONEncoder().encode(told) else { return }
        defaults.set(data, forKey: Self.key(commuteId: commuteId, direction: direction))
    }

    func dismissed(commuteId: UUID, direction: CommuteDirection) {
        guard var told = latest(commuteId: commuteId, direction: direction) else { return }
        told.isDismissed = true
        told.remindAt = nil
        save(told, commuteId: commuteId, direction: direction)
    }

    func forget(commuteId: UUID) {
        for direction in [CommuteDirection.originToDestination, .destinationToOrigin] {
            defaults.removeObject(forKey: Self.key(commuteId: commuteId, direction: direction))
        }
    }

    /// Nil when there is nothing new to say.
    static func delivery(delayMinutes: Int, after told: Told?) -> Delivery? {
        guard let told else { return .sound }
        let needed = told.isDismissed
            ? told.delayMinutes + growthAfterDismissMinutes
            : told.loudDelayMinutes + growthMinutes
        if told.sounds < maximumSounds, delayMinutes >= needed { return .sound }
        return told.isDismissed ? nil : .quiet
    }
}

/// The last time each way of a commute was driven. That departure is over, however long its hours run on.
struct DepartureLog {
    static let keyPrefix = "steddi.commuteDeparted."
    /// Starts of the same drive closer together than this are one departure.
    static let sameDepartureSeconds: TimeInterval = 3 * 60 * 60

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    static func key(commuteId: UUID, direction: CommuteDirection) -> String {
        "\(keyPrefix)\(commuteId.uuidString).\(direction.rawValue)"
    }

    func departed(commuteId: UUID, direction: CommuteDirection, at date: Date) {
        defaults.set(date.timeIntervalSince1970, forKey: Self.key(commuteId: commuteId, direction: direction))
    }

    /// `late` is how long after its end a departure is still waited for.
    func isFinished(
        _ window: DepartureWindow, commuteId: UUID, direction: CommuteDirection, late: TimeInterval = 0
    ) -> Bool {
        let stored = defaults.double(forKey: Self.key(commuteId: commuteId, direction: direction))
        guard stored > 0 else { return false }
        let earliest = window.opens.addingTimeInterval(-Self.sameDepartureSeconds)
        return (earliest...window.closes.addingTimeInterval(late)).contains(Date(timeIntervalSince1970: stored))
    }

    func forget(commuteId: UUID) {
        for direction in [CommuteDirection.originToDestination, .destinationToOrigin] {
            defaults.removeObject(forKey: Self.key(commuteId: commuteId, direction: direction))
        }
    }
}

import CoreLocation
import Foundation

/// The usual Apple Maps drive time for a commute direction at this time of day, learned from
/// earlier checks so today's number is compared with the same kind of number.
struct CommuteETABaseline {
    static let keyPrefix = "steddi.commuteETABaseline."
    static let minimumDays = 3
    static let maximumDays = 15
    static let nearMinutes = 45
    static let slotMinutes = 30

    struct Reading: Codable, Equatable {
        let day: Date
        let seconds: TimeInterval
        /// Minutes after midnight. Missing from readings of older versions, whose time of day is not known.
        var minute: Int?
    }

    private struct History: Codable {
        let endpoints: String
        var readings: [Reading]
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    static func key(commuteId: UUID, direction: CommuteDirection) -> String {
        "\(keyPrefix)\(commuteId.uuidString).\(direction.rawValue)"
    }

    /// Median of earlier days near this time, or nil until `minimumDays` are known. Today is left out.
    func usualSeconds(
        commuteId: UUID,
        direction: CommuteDirection,
        route: UUID? = nil,
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D,
        now: Date,
        calendar: Calendar = .current
    ) -> TimeInterval? {
        let today = calendar.startOfDay(for: now)
        let minute = Self.minute(of: now, calendar)
        var nearest: [Date: (apart: Int, seconds: TimeInterval)] = [:]
        for reading in history(commuteId: commuteId, direction: direction, route: route, from: start, to: end).readings
        where reading.day < today {
            guard let apart = reading.minute.map({ abs($0 - minute) }), apart <= Self.nearMinutes else { continue }
            if let known = nearest[reading.day], known.apart <= apart { continue }
            nearest[reading.day] = (apart, reading.seconds)
        }
        let seconds = nearest.values.map(\.seconds).sorted()
        guard seconds.count >= Self.minimumDays else { return nil }
        let middle = seconds.count / 2
        return seconds.count.isMultiple(of: 2) ? (seconds[middle - 1] + seconds[middle]) / 2 : seconds[middle]
    }

    /// Keeps the first reading of each half hour, for the last `maximumDays` days with any.
    func record(
        seconds: TimeInterval,
        commuteId: UUID,
        direction: CommuteDirection,
        route: UUID? = nil,
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D,
        now: Date,
        calendar: Calendar = .current
    ) {
        guard seconds > 0 else { return }
        let today = calendar.startOfDay(for: now)
        let minute = Self.minute(of: now, calendar)
        var history = self.history(commuteId: commuteId, direction: direction, route: route, from: start, to: end)
        let isKnown = history.readings.contains {
            $0.day == today && $0.minute.map { $0 / Self.slotMinutes } == minute / Self.slotMinutes
        }
        guard !isKnown else { return }
        history.readings.append(Reading(day: today, seconds: seconds, minute: minute))
        let days = Set(Set(history.readings.map(\.day)).sorted().suffix(Self.maximumDays))
        history.readings.removeAll { $0.minute == nil || !days.contains($0.day) }
        guard let data = try? JSONEncoder().encode(history) else { return }
        defaults.set(data, forKey: Self.key(commuteId: commuteId, direction: direction))
    }

    func forget(commuteId: UUID) {
        for direction in [CommuteDirection.originToDestination, .destinationToOrigin] {
            defaults.removeObject(forKey: Self.key(commuteId: commuteId, direction: direction))
        }
    }

    private static func minute(of date: Date, _ calendar: Calendar) -> Int {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
    }

    private func history(
        commuteId: UUID,
        direction: CommuteDirection,
        route: UUID? = nil,
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D
    ) -> History {
        let endpoints = String(
            format: "%.3f,%.3f;%.3f,%.3f", start.latitude, start.longitude, end.latitude, end.longitude
        ) + (route.map { ";\($0.uuidString)" } ?? "")
        guard let data = defaults.data(forKey: Self.key(commuteId: commuteId, direction: direction)),
              let stored = try? JSONDecoder().decode(History.self, from: data),
              stored.endpoints == endpoints
        else { return History(endpoints: endpoints, readings: []) }
        return stored
    }
}

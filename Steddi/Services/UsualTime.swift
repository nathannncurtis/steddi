import Foundation

/// How long a route usually takes this driver, from their own finished drives.
enum UsualTime {
    struct Drive {
        let startedAt: Date
        let seconds: Double
        let routeID: UUID
        let direction: CommuteDirection
    }

    enum Basis: Equatable {
        case sameDayClass
        case sameTimeOfDay
        case allDrives
        case planned
    }

    struct Estimate: Equatable {
        let seconds: Double
        let sampleCount: Int
        let basis: Basis

        /// A planned time is no habit, so nothing may be called early or late against it.
        var allowsDelta: Bool { basis != .planned }
    }

    private enum DayClass { case weekday, friday, weekend }

    static let historyDays = 90
    static let departureWindowMinutes = 45

    /// `weekday` counts from Sunday = 1, as `Calendar` does. Nil means no drives and no planned time.
    static func estimate(
        drives: [Drive],
        routeID: UUID,
        direction: CommuteDirection,
        weekday: Int,
        minuteOfDay: Int,
        plannedSeconds: Double?,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Estimate? {
        let onRoute = drives.filter { $0.routeID == routeID && $0.direction == direction }
        let oldest = calendar.date(byAdding: .day, value: -historyDays, to: now) ?? .distantPast
        let sameTime = onRoute.filter {
            guard $0.startedAt >= oldest else { return false }
            let parts = calendar.dateComponents([.hour, .minute], from: $0.startedAt)
            let apart = abs((parts.hour ?? 0) * 60 + (parts.minute ?? 0) - minuteOfDay)
            return min(apart, 1440 - apart) <= departureWindowMinutes
        }
        let sameDay = sameTime.filter {
            dayClass(calendar.component(.weekday, from: $0.startedAt)) == dayClass(weekday)
        }

        if sameDay.count >= 4 { return typical(sameDay, .sameDayClass) }
        if sameTime.count >= 4 { return typical(sameTime, .sameTimeOfDay) }
        if onRoute.count >= 3 { return typical(onRoute, .allDrives) }
        return plannedSeconds.map { Estimate(seconds: $0, sampleCount: 0, basis: .planned) }
    }

    private static func typical(_ drives: [Drive], _ basis: Basis) -> Estimate {
        let sorted = drives.map(\.seconds).sorted()
        let middle = sorted.count / 2
        let median = sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
        return Estimate(seconds: median, sampleCount: sorted.count, basis: basis)
    }

    private static func dayClass(_ weekday: Int) -> DayClass {
        switch weekday {
        case 1, 7: return .weekend
        case 6: return .friday
        default: return .weekday
        }
    }
}

extension UsualTime.Drive {
    /// Nil for drives that ended early, switched routes, or were saved before outcomes were stored.
    init?(_ record: DriveRecord) {
        guard record.completed == true, let routeID = record.routeID, let direction = record.direction,
              let seconds = record.movingDurationSeconds, seconds > 0 else { return nil }
        self.init(startedAt: record.startedAt, seconds: seconds, routeID: routeID, direction: direction)
    }
}

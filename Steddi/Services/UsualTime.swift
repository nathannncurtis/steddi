import Foundation
import SwiftData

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

        /// A route that was never driven has no "usually".
        var text: String {
            let time = NavigationAttributes.ContentState.duration(
                minutes: NavigationAttributes.ContentState.minutes(seconds: seconds)
            )
            return basis == .planned ? "about \(time)" : "usually \(time)"
        }
    }

    private enum DayClass { case weekday, friday, weekend }

    static let historyDays = 90
    private static let recentDrives = 60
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

    /// From the drives stored on this route; its saved time until there are enough.
    static func estimate(
        for route: Route, in context: ModelContext?, now: Date, calendar: Calendar = .current
    ) -> Estimate? {
        let routeID: UUID? = route.id
        var descriptor = FetchDescriptor<DriveRecord>(
            predicate: #Predicate { $0.routeID == routeID && $0.completed == true },
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        descriptor.fetchLimit = recentDrives
        // The recorded positions are large and not needed here.
        descriptor.propertiesToFetch = [
            \.startedAt, \.routeID, \.directionRaw, \.completed, \.movingDurationSeconds
        ]
        let parts = calendar.dateComponents([.weekday, .hour, .minute], from: now)
        return estimate(
            drives: ((try? context?.fetch(descriptor)) ?? []).compactMap { Drive($0) },
            routeID: route.id, direction: route.direction, weekday: parts.weekday ?? 1,
            minuteOfDay: (parts.hour ?? 0) * 60 + (parts.minute ?? 0),
            plannedSeconds: route.typicalDurationSeconds, now: now, calendar: calendar
        )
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

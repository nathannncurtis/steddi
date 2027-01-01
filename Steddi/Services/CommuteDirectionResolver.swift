import Foundation
import CoreLocation
import SwiftData

/// Resolves which way a commute goes: where the driver is, then the schedule, then ask.
struct CommuteDirectionResolver {

    enum Result {
        case confident(CommuteDirection, destinationName: String)
        case ambiguous(originName: String, destinationName: String)
    }

    private static let proximityRadius: Double = 152
    /// Large work lots and side streets: close to one end while the other is much farther away.
    private static let nearbyRadius: Double = 600
    /// Set hours that open this soon already count.
    static let hoursAheadSeconds: TimeInterval = 60 * 60
    /// This far from the usual leaving time still counts as leaving then.
    static let habitSeconds = TimeInterval(CommuteNotificationService.learnedClusterGapMinutes * 60)

    static func resolve(
        commute: Commute,
        currentLocation: CLLocation?,
        now: Date = Date()
    ) -> Result {
        guard let origin = commute.origin, let destination = commute.destination else {
            return .ambiguous(
                originName: commute.origin?.name ?? "Start",
                destinationName: commute.destination?.name ?? "Destination"
            )
        }

        let direction = currentLocation.flatMap { directionLeavingNearbyEnd(commute: commute, from: $0) }
            ?? scheduledDirection(commute: commute, now: now)
        guard let direction else {
            return .ambiguous(originName: origin.name, destinationName: destination.name)
        }
        return .confident(direction, destinationName: direction == .originToDestination ? destination.name : origin.name)
    }

    /// Direction for a start that cannot stop to ask first (Siri, CarPlay, a notification).
    /// nil means nothing points one way, so show the direction picker.
    static func startDirection(
        commute: Commute,
        currentLocation: CLLocation?,
        now: Date = Date(),
        unfinished: UnfinishedDrive? = nil
    ) -> CommuteDirection? {
        guard !commute.needsPlace else { return nil }
        return currentLocation.flatMap { directionLeavingNearbyEnd(commute: commute, from: $0) }
            ?? directionAway(commute: commute, now: now, unfinished: unfinished)
    }

    /// The way to go from near neither end: on with an unfinished drive, then by the set hours, then by habit.
    static func directionAway(commute: Commute, now: Date, unfinished: UnfinishedDrive?) -> CommuteDirection? {
        if let unfinished, unfinished.commuteID == commute.id {
            return unfinished.asks ? nil : unfinished.direction
        }
        let ways = [CommuteDirection.originToDestination, .destinationToOrigin]
        let days = [-1, 0, 1].compactMap { Calendar.current.date(byAdding: .day, value: $0, to: now) }

        let inHours = ways.filter { way in
            let hasHours = way == .originToDestination
                ? commute.scheduleToDestDays != nil : commute.scheduleToOriginDays != nil
            return hasHours && days.contains { day in
                guard let hours = CommuteNotificationService.scheduledDeparture(
                    commute: commute, direction: way, day: day
                ) else { return false }
                return now >= hours.opens.addingTimeInterval(-hoursAheadSeconds) && now < hours.closes
            }
        }
        if !inHours.isEmpty { return inHours.count == 1 ? inHours[0] : nil }

        let trips = commute.trips ?? []
        let byHabit = ways.filter { way in
            days.contains { day in
                CommuteNotificationService.learnedDepartureMinutes(
                    commute: commute, trips: trips, direction: way, day: day
                ).contains { minutes in
                    guard let leaves = Calendar.current.date(
                        bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: day
                    ) else { return false }
                    return abs(now.timeIntervalSince(leaves)) <= habitSeconds
                }
            }
        }
        return byHabit.count == 1 ? byHabit[0] : nil
    }

    static func directionFromNearerEnd(commute: Commute, location: CLLocation) -> CommuteDirection? {
        endDistances(commute: commute, from: location).map {
            $0.toDestination >= $0.toOrigin ? .originToDestination : .destinationToOrigin
        }
    }

    private static func directionLeavingNearbyEnd(commute: Commute, from location: CLLocation) -> CommuteDirection? {
        guard let origin = commute.origin, let destination = commute.destination else { return nil }
        return directionLeaving(from: location, origin: origin.coordinate, destination: destination.coordinate)
    }

    /// Nil when the driver is at neither end.
    static func directionLeaving(
        from location: CLLocation, origin: CLLocationCoordinate2D, destination: CLLocationCoordinate2D
    ) -> CommuteDirection? {
        let toOrigin = location.distance(from: CLLocation(latitude: origin.latitude, longitude: origin.longitude))
        let toDestination = location.distance(
            from: CLLocation(latitude: destination.latitude, longitude: destination.longitude)
        )
        let near = min(toOrigin, toDestination), far = max(toOrigin, toDestination)
        guard far >= proximityRadius, near < proximityRadius || (near < nearbyRadius && far > near * 4) else { return nil }
        return toOrigin < toDestination ? .originToDestination : .destinationToOrigin
    }

    private static func endDistances(
        commute: Commute,
        from location: CLLocation
    ) -> (toOrigin: Double, toDestination: Double)? {
        guard let origin = commute.origin, let destination = commute.destination else { return nil }
        return (
            location.distance(from: CLLocation(latitude: origin.latitude, longitude: origin.longitude)),
            location.distance(from: CLLocation(latitude: destination.latitude, longitude: destination.longitude))
        )
    }

    // MARK: - Schedule Rules

    /// Check if the current day-of-week and hour match the user's configured schedule.
    /// Internal so location-less callers (Siri intents) can resolve by schedule alone.
    static func scheduledDirection(
        commute: Commute,
        now: Date = Date()
    ) -> CommuteDirection? {
        let cal = Calendar.current
        let currentDay = cal.component(.weekday, from: now)  // Sun=1 .. Sat=7
        let currentHour = cal.component(.hour, from: now)

        // Check "go to destination" schedule
        if let daysStr = commute.scheduleToDestDays,
           let startHour = commute.scheduleToDestStartHour,
           let endHour = commute.scheduleToDestEndHour {
            let days = Set(daysStr.split(separator: ",").compactMap { Int($0) })
            if windowActive(day: currentDay, hour: currentHour, days: days, start: startHour, end: endHour) {
                return .originToDestination
            }
        }

        // Check "go to origin" schedule
        if let daysStr = commute.scheduleToOriginDays,
           let startHour = commute.scheduleToOriginStartHour,
           let endHour = commute.scheduleToOriginEndHour {
            let days = Set(daysStr.split(separator: ",").compactMap { Int($0) })
            if windowActive(day: currentDay, hour: currentHour, days: days, start: startHour, end: endHour) {
                return .destinationToOrigin
            }
        }

        return nil
    }

    /// Hours past midnight belong to the day the window started on, as in `TimeWindow.isActive`.
    static func windowActive(day: Int, hour: Int, days: Set<Int>, start: Int, end: Int) -> Bool {
        if start < end {
            // Same-day window: day must match and hour within [start, end).
            return days.contains(day) && hour >= start && hour < end
        } else if start > end {
            // Wrapping window: evening portion is the scheduled day; morning
            // portion belongs to the previous weekday.
            if hour >= start {
                return days.contains(day)
            }
            if hour < end {
                let prevDay = day == 1 ? 7 : day - 1
                return days.contains(prevDay)
            }
            return false
        } else {
            // start == end: zero-length window, never active.
            return false
        }
    }
}

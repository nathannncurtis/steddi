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

    static func resolve(
        commute: Commute,
        currentLocation: CLLocation?,
        now: Date = Date()
    ) -> Result {
        guard let origin = commute.origin, let destination = commute.destination else {
            return .ambiguous(
                originName: commute.origin?.name ?? "Origin",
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
    /// nil means nothing points either way, so show the direction picker.
    static func startDirection(
        commute: Commute,
        currentLocation: CLLocation?,
        now: Date = Date()
    ) -> CommuteDirection? {
        guard !commute.needsPlace else { return nil }
        if case .confident(let direction, _) = resolve(commute: commute, currentLocation: currentLocation, now: now) {
            return direction
        }
        if let next = nextScheduledDirection(commute: commute, now: now) { return next }
        guard let distances = currentLocation.flatMap({ endDistances(commute: commute, from: $0) }) else { return nil }
        return distances.toDestination >= distances.toOrigin ? .originToDestination : .destinationToOrigin
    }

    enum Pick {
        case one(Commute)
        /// Several fit equally well, so only the driver can say.
        case several
    }

    /// The commute a single button starts: the one with an end here, then the one whose schedule is on now, then
    /// the first in `commutes` that can start.
    static func pick(from commutes: [Commute], currentLocation: CLLocation?, now: Date = Date()) -> Pick? {
        let startable = commutes.filter { !$0.needsPlace }
        guard let first = startable.first else { return nil }
        let here = startable.filter { commute in
            currentLocation.flatMap { directionLeavingNearbyEnd(commute: commute, from: $0) } != nil
        }
        if here.count == 1 { return .one(here[0]) }
        let due = (here.isEmpty ? startable : here).filter { scheduledDirection(commute: $0, now: now) != nil }
        if due.count == 1 { return .one(due[0]) }
        return here.isEmpty && due.isEmpty ? .one(first) : .several
    }

    private static func directionLeavingNearbyEnd(commute: Commute, from location: CLLocation) -> CommuteDirection? {
        guard let (toOrigin, toDestination) = endDistances(commute: commute, from: location) else { return nil }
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

    /// The direction of the next upcoming schedule window after `now`.
    /// Used when no schedule window is currently active and there's no
    /// location fix — "which way is this person going next?"
    static func nextScheduledDirection(
        commute: Commute,
        now: Date = Date()
    ) -> CommuteDirection? {
        let cal = Calendar.current

        let rules: [(days: String?, startHour: Int?, direction: CommuteDirection)] = [
            (commute.scheduleToDestDays, commute.scheduleToDestStartHour, .originToDestination),
            (commute.scheduleToOriginDays, commute.scheduleToOriginStartHour, .destinationToOrigin)
        ]

        var best: (start: Date, direction: CommuteDirection)?

        for rule in rules {
            guard let daysStr = rule.days, let startHour = rule.startHour else { continue }
            let days = Set(daysStr.split(separator: ",").compactMap { Int($0) })
            guard !days.isEmpty else { continue }

            // Find this rule's next window start within the coming week.
            for dayOffset in 0...7 {
                guard let day = cal.date(byAdding: .day, value: dayOffset, to: now),
                      days.contains(cal.component(.weekday, from: day)),
                      let start = cal.date(bySettingHour: startHour, minute: 0, second: 0, of: day),
                      start > now else { continue }
                if let current = best {
                    if start < current.start {
                        best = (start, rule.direction)
                    }
                } else {
                    best = (start, rule.direction)
                }
                break
            }
        }

        return best?.direction
    }
}

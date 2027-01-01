import Foundation
import CoreLocation

/// When a route will be driven, for zones that only apply at certain hours.
enum ZoneTiming: Sendable {
    /// Counts a zone if it is active when the car gets there, for any of these departures.
    case departing([Date])
    /// Counts every zone that can ever be active.
    case anyTime

    static var now: ZoneTiming { .departing([Date()]) }

    /// Every hour the commute is scheduled to leave in this direction. Without a
    /// schedule the departure is unknown, so every zone counts.
    static func planning(
        commute: Commute,
        direction: CommuteDirection,
        from now: Date = Date(),
        calendar: Calendar = .current
    ) -> ZoneTiming {
        let schedule = direction == .originToDestination
            ? (commute.scheduleToDestDays, commute.scheduleToDestStartHour, commute.scheduleToDestEndHour)
            : (commute.scheduleToOriginDays, commute.scheduleToOriginStartHour, commute.scheduleToOriginEndHour)
        guard let days = schedule.0, let start = schedule.1, let end = schedule.2, start != end else {
            return .anyTime
        }
        let weekdays = Set(days.split(separator: ",").compactMap { Int($0) })
        let today = calendar.startOfDay(for: now)
        let lastHour = end > start ? end : end + 24
        let departures = (0..<7)
            .compactMap { calendar.date(byAdding: .day, value: $0, to: today) }
            .filter { weekdays.contains(calendar.component(.weekday, from: $0)) }
            .flatMap { day in
                // By the clock: on the day it changes, adding hours to midnight lands an hour off.
                (start...lastHour).compactMap { hour in
                    calendar.date(byAdding: .day, value: hour / 24, to: day).flatMap {
                        calendar.date(bySettingHour: hour % 24, minute: 0, second: 0, of: $0)
                    }
                }
            }
        return departures.isEmpty ? .anyTime : .departing(departures)
    }
}

/// Where a route starts and ends.
struct ZoneTripEnds: Sendable {
    let origin: CLLocationCoordinate2D
    let destination: CLLocationCoordinate2D
}

/// Measures candidate routes against no-go zones.
final class ZoneValidationEngine: Sendable {

    /// A route's line can start this far from the address it serves.
    private static let endSnapMeters = 250.0
    // Windows are whole hours, so half-hour checks cannot step over one.
    private static let activityStep: TimeInterval = 1800

    init() {}

    func validateRoute(
        _ routePolyline: String,
        againstZones zones: [NoGoZone],
        now: Date = Date()
    ) -> RouteValidationResult {
        validateRoute(
            coordinates: PolylineEncoder.decode(routePolyline, precision: 6),
            againstZones: zones.map(\.snapshot),
            timing: .departing([now])
        )
    }

    /// `duration` spreads arrival times along the route. A zone around either of `ends`
    /// cannot be avoided, so it is reported as exempt instead of as a violation.
    func validateRoute(
        coordinates route: [CLLocationCoordinate2D],
        againstZones zones: [ZoneSnapshot],
        timing: ZoneTiming,
        duration: TimeInterval = 0,
        ends: ZoneTripEnds? = nil,
        calendar: Calendar = .current
    ) -> RouteValidationResult {
        guard !route.isEmpty, !zones.isEmpty else { return .clear }
        let total = RouteGeometry.cumulativeDistances(route).last ?? 0
        var violations: [ZoneViolation] = []
        var exempt: [ZoneSnapshot] = []
        var exemptMeters = 0.0

        for zone in zones {
            guard let shape = ZoneShape(zone.geometry) else { continue }
            let holdsOrigin = ends.map { shape.contains($0.origin) } ?? false
            let holdsDestination = ends.map { shape.contains($0.destination) } ?? false
            var counted: [ZoneVisit] = []
            var isExempt = false
            var metersExempt = 0.0

            for visit in shape.visits(by: route) {
                let isActive = Self.isActive(
                    zone, during: visit, routeMeters: total, duration: duration,
                    timing: timing, calendar: calendar
                )
                guard isActive else { continue }
                if (holdsOrigin && visit.start <= Self.endSnapMeters)
                    || (holdsDestination && visit.end >= total - Self.endSnapMeters) {
                    isExempt = true
                    metersExempt += visit.metersInside
                } else {
                    counted.append(visit)
                }
            }

            if isExempt { exempt.append(zone) }
            exemptMeters += metersExempt
            if !counted.isEmpty { violations.append(ZoneViolation(zone: zone, visits: counted)) }
        }
        return RouteValidationResult(violations: violations, exemptZones: exempt, exemptMeters: exemptMeters)
    }

    private static func isActive(
        _ zone: ZoneSnapshot,
        during visit: ZoneVisit,
        routeMeters: Double,
        duration: TimeInterval,
        timing: ZoneTiming,
        calendar: Calendar
    ) -> Bool {
        guard let window = zone.timeWindow else { return true }
        switch timing {
        case .anyTime:
            return !window.daysOfWeek.isEmpty
        case .departing(let departures):
            let pace = routeMeters > 0 && duration.isFinite ? max(0, duration) / routeMeters : 0
            return departures.contains { departure in
                isActive(
                    window, from: departure.addingTimeInterval(visit.start * pace),
                    to: departure.addingTimeInterval(visit.end * pace), calendar: calendar
                )
            }
        }
    }

    /// Whether the window is open at any time between two moments.
    static func isActive(
        _ window: TimeWindow, from start: Date, to end: Date, calendar: Calendar = .current
    ) -> Bool {
        var moment = start
        while moment < end {
            if window.isActive(now: moment, calendar: calendar) { return true }
            moment = moment.addingTimeInterval(activityStep)
        }
        return window.isActive(now: end, calendar: calendar)
    }
}

// MARK: - Result Types

/// A zone the route drives through, and where.
struct ZoneViolation: Sendable {
    let zone: ZoneSnapshot
    let visits: [ZoneVisit]

    var metersInside: Double { visits.reduce(0) { $0 + $1.metersInside } }

    var violationType: ViolationType {
        switch zone.geometry {
        case .circle: return .pointInZone
        case .corridor: return .corridorViolation(distanceMeters: visits.map(\.nearestMeters).min() ?? 0)
        case .polygon: return .polygonViolation
        }
    }
}

enum ViolationType: Equatable, Sendable {
    case pointInZone
    case corridorViolation(distanceMeters: Double)
    case polygonViolation
}

struct RouteValidationResult: Sendable {
    static let clear = RouteValidationResult(violations: [], exemptZones: [])

    let violations: [ZoneViolation]
    /// Zones left out because the trip starts or ends inside them.
    let exemptZones: [ZoneSnapshot]
    /// How far the route runs inside those.
    var exemptMeters = 0.0

    var isValid: Bool { violations.isEmpty }
    var violationCount: Int { violations.count }
    var violatedZones: [ZoneSnapshot] { violations.map(\.zone) }
    var metersInside: Double { violations.reduce(0) { $0 + $1.metersInside } }

    /// "Your route goes through School zone", or nil when the route is clear.
    var warning: String? {
        isValid ? nil : "Your route goes through \(Self.names(violatedZones))"
    }

    /// "Starts or ends inside Home block", or nil when no zone was exempt.
    var exemptionNotice: String? {
        exemptZones.isEmpty ? nil : "Starts or ends inside \(Self.names(exemptZones))"
    }

    var severity: ValidationSeverity {
        switch violationCount {
        case 0: return .clear
        case 1: return .warning
        default: return .critical
        }
    }

    static func names(_ zones: [ZoneSnapshot]) -> String {
        var names = zones.compactMap(\.name).filter { !$0.isEmpty }
        let unnamed = zones.count - names.count
        if unnamed > 0 { names.append(unnamed == 1 ? "a no-go zone" : "\(unnamed) no-go zones") }
        return names.formatted(.list(type: .and))
    }
}

enum ValidationSeverity {
    case clear
    case warning
    case critical
}

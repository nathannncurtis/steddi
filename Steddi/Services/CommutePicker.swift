import CoreLocation
import Foundation

/// Which commute is meant when the driver did not name one: Siri, a link and the car's start button all ask here.
enum CommutePicker {
    static let dueWithin: TimeInterval = 3 * 60 * 60

    /// Values only, so a choice can wait for a position without holding on to the store.
    struct Candidate: Sendable {
        let id: UUID
        let createdAt: Date
        let origin: CLLocationCoordinate2D
        let destination: CLLocationCoordinate2D
        /// When each way is next expected to be driven, learned or scheduled; now while its hours are open.
        let due: [CommuteDirection: Date]

        /// Nil for a commute that is paused or lost a place.
        init?(_ commute: Commute, now: Date, log: DepartureLog = DepartureLog()) {
            guard commute.isActive, let origin = commute.origin, let destination = commute.destination else {
                return nil
            }
            id = commute.id
            createdAt = commute.createdAt
            self.origin = origin.coordinate
            self.destination = destination.coordinate
            let trips = commute.trips ?? []
            due = [CommuteDirection.originToDestination, .destinationToOrigin].reduce(into: [:]) { due, direction in
                due[direction] = CommuteNotificationService.upcomingDeparture(
                    of: commute, trips: trips, now: now, log: log, waitsForLate: true, directions: [direction]
                ).map { max($0.window.opens, now) }
            }
        }
    }

    /// The one with an end here, the soonest due if there are several; then the one due soonest anywhere;
    /// then the oldest.
    static func pick(_ candidates: [Candidate], at location: CLLocation?, now: Date) -> UUID? {
        let oldestFirst = candidates.sorted { $0.createdAt < $1.createdAt }
        let here = oldestFirst.compactMap { candidate in
            location.flatMap {
                CommuteDirectionResolver.directionLeaving(from: $0, origin: candidate.origin, destination: candidate.destination)
            }.map { (id: candidate.id, due: candidate.due[$0]) }
        }
        if let first = here.first { return soonest(here, now: now) ?? first.id }
        return soonest(oldestFirst.map { ($0.id, $0.due.values.min()) }, now: now) ?? oldestFirst.first?.id
    }

    private static func soonest(_ choices: [(id: UUID, due: Date?)], now: Date) -> UUID? {
        choices.compactMap { choice in choice.due.map { (id: choice.id, due: $0) } }
            .filter { $0.due.timeIntervalSince(now) <= dueWithin }
            .min { $0.due < $1.due }?.id
    }
}

extension CommutePicker {
    static func pick(
        from commutes: [Commute], at location: CLLocation?, now: Date, log: DepartureLog = DepartureLog()
    ) -> Commute? {
        let id = pick(commutes.compactMap { Candidate($0, now: now, log: log) }, at: location, now: now)
        return commutes.first { $0.id == id }
    }
}

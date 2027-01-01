import CoreLocation
import Foundation
import Observation

/// The commute whose time was looked up last, as the widget shows it.
@Observable
@MainActor
final class CheckedCommute {
    static let shared = CheckedCommute()
    static let freshSeconds: TimeInterval = 30 * 60

    private var checked: (commute: String, destination: String, minutes: Int, at: Date)?

    func note(commute: String?, destination: String?, minutes: Int, at now: Date) {
        guard let commute, let destination else { return }
        checked = (commute, destination, minutes, now)
    }

    func minutes(to destination: String?, on commute: String, now: Date) -> Int? {
        guard let checked, checked.commute == commute, checked.destination == destination,
              now.timeIntervalSince(checked.at) <= Self.freshSeconds else { return nil }
        return checked.minutes
    }
}

enum CommuteCardTime {
    /// Today's minutes, or the usual ones. Nil where the car is not near the start, because the time
    /// from there would be wrong.
    @MainActor
    static func text(
        for commute: Commute, _ direction: CommuteDirection, from location: CLLocation?,
        checked: CheckedCommute, now: Date
    ) -> String? {
        guard let location, let start = commute.startPlace(for: direction),
              RouteGeometry.haversineDistance(from: location.coordinate, to: start.coordinate)
                <= CommuteNotificationService.nearStartMeters else { return nil }
        let destination = commute.targetPlace(for: direction)?.name
        if let minutes = checked.minutes(to: destination, on: commute.name, now: now) {
            return NavigationAttributes.ContentState.duration(minutes: minutes)
        }
        return CarPlayCommuteRow.minutes(commute, direction, now: now)
    }
}

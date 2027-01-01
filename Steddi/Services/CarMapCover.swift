import Foundation
import Observation

/// Which of the car's two Steddi screens are in front. iOS reports only changes, so a screen that
/// has said nothing counts as in front and the phone keeps its list of turns.
@MainActor
@Observable
final class CarScreens {
    static let shared = CarScreens()

    private(set) var isMainHidden = false
    private(set) var isDashboardInFront = false

    /// Something else covers Steddi's map in the car.
    var isMapCovered: Bool { isMainHidden && !isDashboardInFront }

    func mainScreen(isInFront: Bool) { isMainHidden = !isInFront }
    func dashboard(isInFront: Bool) { isDashboardInFront = isInFront }
}

/// When the phone takes over the map from a covered car screen, and when it gives it back.
struct CarMapCover {
    static let coveredSeconds: TimeInterval = 3
    static let backSeconds: TimeInterval = 2
    /// With a turn this close the phone does not wait.
    static let soonSeconds: TimeInterval = 30
    /// The phone does not go back to the list this shortly before a turn.
    static let holdSeconds: TimeInterval = 10

    private(set) var isPhoneShowingMap = false
    private var changedAt: Date?

    mutating func update(isCovered: Bool, secondsToTurn: Double?, at now: Date) {
        guard isCovered != isPhoneShowingMap else {
            changedAt = nil
            return
        }
        let since = changedAt ?? now
        changedAt = since
        let waited = now.timeIntervalSince(since)
        let toTurn = secondsToTurn ?? .infinity
        let isTime = isCovered
            ? waited >= Self.coveredSeconds || toTurn < Self.soonSeconds
            : waited >= Self.backSeconds && toTurn > Self.holdSeconds
        guard isTime else { return }
        isPhoneShowingMap = isCovered
        changedAt = nil
    }
}

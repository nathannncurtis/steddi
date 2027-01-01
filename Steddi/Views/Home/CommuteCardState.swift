import CoreLocation
import Foundation

/// What a commute card on Home says, and so what a tap on it does.
enum CommuteCardState: Equatable {
    case missingPlace
    /// No recent position yet, so the card could point the wrong way.
    case checking
    case going(CommuteDirection)
    case ask

    /// Older than this when the app comes to the front, a position is where the car was, not where it is.
    static let oldestPosition: TimeInterval = 120
    /// How long a tap waits for a position before the driver is asked.
    static let holdSeconds: TimeInterval = 2
    static let roughestPosition: CLLocationAccuracy = 150

    static func of(
        _ commute: Commute, at location: CLLocation?, cameToFront: Date, canBePlaced: Bool, now: Date = Date()
    ) -> CommuteCardState {
        if commute.needsPlace { return .missingPlace }
        let recent = location.flatMap {
            cameToFront.timeIntervalSince($0.timestamp) <= oldestPosition ? $0 : nil
        }
        if recent == nil, canBePlaced { return .checking }
        return of(commute, at: recent, now: now)
    }

    static func of(_ commute: Commute, at location: CLLocation?, now: Date = Date()) -> CommuteCardState {
        switch CommuteDirectionResolver.resolve(commute: commute, currentLocation: location, now: now) {
        case .confident(let direction, _): return .going(direction)
        case .ambiguous: return .ask
        }
    }
}

/// When each card last changed its mind, so that a tap meant for the old words starts nothing.
@MainActor
final class CommuteCardTurns {
    static let settleSeconds: TimeInterval = 0.4

    private var turnedAt: [UUID: Date] = [:]

    func note(_ id: UUID, from old: CommuteCardState, to new: CommuteCardState, at now: Date) {
        // A card that was still checking had not said which way.
        if old != new, old != .checking { turnedAt[id] = now }
    }

    func isSettled(_ id: UUID, at now: Date) -> Bool {
        turnedAt[id].map { now.timeIntervalSince($0) >= Self.settleSeconds } ?? true
    }
}

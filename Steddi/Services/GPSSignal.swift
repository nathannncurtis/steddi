import Foundation

/// How good the position is right now: one answer for the phone, the car and the Lock Screen.
enum GPSSignal: Equatable {
    /// No position yet on this drive.
    case waiting
    case good
    /// Positions come in, but too imprecise to match on their own.
    case weak
    /// Positions have stopped coming.
    case lost

    /// The first position normally follows the start at once, so only a real wait is shown.
    static let waitingSeconds: TimeInterval = 2
    static let lostMovingSeconds: TimeInterval = 5
    static let lostStandingSeconds: TimeInterval = 10
    static let lockScreenSeconds: TimeInterval = 10
    /// The last speed stays this long when positions come without one.
    static let speedHoldSeconds: TimeInterval = 5
    static let movingSpeedMPS = 1.0

    static func evaluate(
        secondsWithoutFix seconds: TimeInterval, hasFix: Bool, wasMoving: Bool, isWeak: Bool
    ) -> GPSSignal {
        guard hasFix else { return seconds >= waitingSeconds ? .waiting : .good }
        if seconds > (wasMoving ? lostMovingSeconds : lostStandingSeconds) { return .lost }
        return isWeak ? .weak : .good
    }
}

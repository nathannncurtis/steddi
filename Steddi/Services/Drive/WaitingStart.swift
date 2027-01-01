import Foundation

/// A drive that was asked for and begins once there is a position or a signal.
struct WaitingStart: Equatable {
    enum Cause {
        case position, signal
    }

    static let longestSeconds: TimeInterval = 5 * 60
    /// A signal that has only just come back often goes again.
    static let steadySignalSeconds: TimeInterval = 3
    static let retrySeconds: TimeInterval = 10
    /// 5 mph. Above it a route screen does not open by itself.
    static let openingSpeedMPS = 2.235

    let name: String
    var cause: Cause
    /// Found while the car was moving: the screen opens at the next stop, or when the driver asks.
    var isReady = false
    var isWanted = false

    var message: String {
        if isReady { return "The route to \(name) is ready." }
        switch cause {
        case .position: return "Waiting for GPS. The route to \(name) comes up by itself."
        case .signal: return "No signal. The route to \(name) comes up when it returns."
        }
    }
}

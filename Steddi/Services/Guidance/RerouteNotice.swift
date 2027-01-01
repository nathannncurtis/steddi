import Foundation

/// What is said around the first turn of a new route. The turn comes first; the rest follows it.
struct RerouteNotice {
    /// Within 800 feet the turn is on its way to being spoken, so nothing is said before it.
    static let soonMeters = 244.0
    static let turnWaitSeconds: TimeInterval = 8
    static let offLineWaitSeconds: TimeInterval = 3
    static let actionOnlySeconds = 4.0

    /// Said when the new route has no turn to announce yet.
    var line: String?
    /// Ends the sentence that gives the first turn.
    var reason: String?
    var after: [String] = []

    /// The first turn as it is said after a reroute. With no time for more, the action alone.
    func sentence(for turn: String, isNow: Bool, secondsAway: Double) -> String {
        if isNow { return secondsAway < Self.actionOnlySeconds ? Self.actionOnly(turn) : turn }
        return reason.map { "\(turn), \($0)" } ?? turn
    }

    /// True when no turn has come in time and the line has to stand for it.
    static func isOverdue(
        seconds: TimeInterval, metersToTurn: Double, isTurnSpoken: Bool, isOffLine: Bool
    ) -> Bool {
        if isOffLine { return seconds >= offLineWaitSeconds }
        guard isTurnSpoken else { return true }
        return metersToTurn > soonMeters && seconds >= turnWaitSeconds
    }

    static func actionOnly(_ turn: String) -> String {
        let end = [" to stay on ", " onto ", " toward ", ", then "].compactMap { turn.range(of: $0)?.lowerBound }.min()
        return end.map { String(turn[..<$0]) } ?? turn
    }
}

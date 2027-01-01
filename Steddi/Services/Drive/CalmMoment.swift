import Foundation

/// Whether the screen may flip between light and dark right now, or a turn is too close for that.
struct CalmMoment {
    static let secondsToTurn: TimeInterval = 15
    static let secondsAfterTurn: TimeInterval = 5
    static let standingMPS = 1.0

    private var turn: Int?
    private var turnSince = Date.distantPast

    /// `turn` is the next turn's index on the route. It moves on when a turn is made.
    mutating func isCalm(turn: Int, metersToTurn: Double, speedMPS: Double, at now: Date) -> Bool {
        if turn != self.turn {
            self.turn = turn
            turnSince = now
        }
        if speedMPS < Self.standingMPS { return true }
        return metersToTurn > speedMPS * Self.secondsToTurn
            && now.timeIntervalSince(turnSince) >= Self.secondsAfterTurn
    }
}

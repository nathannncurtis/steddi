import Foundation

/// Finds the phone's clock set back between two positions. Times kept from before it move along by
/// as much, or everything waiting on them stands still until the clock catches up.
enum ClockChange {
    /// Positions can come a little out of order; farther back than this, it is the clock.
    static let slackSeconds: TimeInterval = 5

    /// How far to move the kept times, negative; nil when the clock only went on.
    static func seconds(from last: Date?, to time: Date) -> TimeInterval? {
        guard let last, time.timeIntervalSince(last) < -slackSeconds else { return nil }
        return time.timeIntervalSince(last)
    }
}

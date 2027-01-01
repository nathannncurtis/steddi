import Foundation

/// The arrival minute on every screen. A red light moves the estimate back and forth, so a new
/// minute waits until it is likely to last.
struct ArrivalClock {
    static let marginSeconds: TimeInterval = 20
    static let holdSeconds: TimeInterval = 180
    static let jumpMinutes = 2
    /// With this little of the drive left, waiting would outlast it.
    static let lastStretchSeconds: TimeInterval = 300

    private var minute: Int?
    private var change: (isLater: Bool, since: Date)?

    /// - Returns: the arrival to show, inside the minute being held.
    mutating func update(_ arrival: Date, now: Date) -> Date {
        let due = Self.minute(of: arrival)
        guard let minute, due != minute else {
            self.minute = due
            change = nil
            return arrival
        }
        let isLater = due > minute
        let held = Date(timeIntervalSince1970: Double(minute) * 60 + (isLater ? 59 : 0))
        // Seconds of the estimate beyond the minute shown.
        let beyond = isLater
            ? arrival.timeIntervalSince1970 - Double(minute + 1) * 60
            : Double(minute) * 60 - arrival.timeIntervalSince1970
        if Self.minute(of: now) >= minute, isLater { return show(arrival) }
        guard beyond >= Self.marginSeconds else {
            change = nil
            return held
        }
        if beyond >= Double(Self.jumpMinutes - 1) * 60 + Self.marginSeconds
            || arrival.timeIntervalSince(now) < Self.lastStretchSeconds {
            return show(arrival)
        }
        if change?.isLater != isLater { change = (isLater, now) }
        if let change, now.timeIntervalSince(change.since) >= Self.holdSeconds { return show(arrival) }
        return held
    }

    private mutating func show(_ arrival: Date) -> Date {
        minute = Self.minute(of: arrival)
        change = nil
        return arrival
    }

    private static func minute(of date: Date) -> Int { Int(floor(date.timeIntervalSince1970 / 60)) }
}

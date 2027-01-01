import Foundation

/// End in the car's bar. It asks once, and after the map arrows close it stays deaf for a moment,
/// because their Done sits in the same corner.
struct CarPlayEndButton {
    static let deafSeconds: TimeInterval = 1.5

    private var confirmation = EndConfirmation()
    private var deafUntil: Date?

    var isArmed: Bool { confirmation.armedUntil != nil }
    var title: String { isArmed ? "End?" : "End" }

    mutating func arrowsClosed(at now: Date) {
        deafUntil = now.addingTimeInterval(Self.deafSeconds)
    }

    /// True when the drive should end now.
    mutating func tap(at now: Date, hasArrived: Bool) -> Bool {
        if let deafUntil, now < deafUntil { return false }
        return confirmation.tap(at: now, hasArrived: hasArrived)
    }

    mutating func disarm() { confirmation.disarm() }
}

/// With no drive running, the buttons that start one stay until the car is really under way.
struct CarPlayIdleBar {
    static let slowMph: Double = 15
    static let fastMph: Double = 20
    static let fastSeconds: TimeInterval = 30
    static let stoppedSeconds: TimeInterval = 5

    private(set) var hides = false
    private var fastSince: Date?
    private var stoppedSince: Date?

    mutating func update(mph: Double, at now: Date) {
        if mph < Self.slowMph { fastSince = nil } else if mph > Self.fastMph { fastSince = fastSince ?? now }
        stoppedSince = mph < 1 ? stoppedSince ?? now : nil
        if hides {
            hides = stoppedSince.map { now.timeIntervalSince($0) < Self.stoppedSeconds } ?? true
        } else {
            hides = fastSince.map { now.timeIntervalSince($0) >= Self.fastSeconds } ?? false
        }
    }
}

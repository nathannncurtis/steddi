import Foundation

/// Time remaining: the planned time still ahead, adjusted by how the drive has gone against the
/// plan lately. One slow ramp or one red light barely moves it; a long slow stretch does.
struct TripETA {

    private static let memorySeconds = 900.0
    private static let priorSeconds = 600.0
    private static let horizonSeconds = 600.0
    private static let longStopSeconds = 120.0

    private(set) var plan: PlannedTimeCurve
    private var elapsed = 0.0
    private var planned = 0.0
    private var lastPlanned: Double?
    private var lastTime: Date?
    private var stoppedSeconds = 0.0

    init(plan: PlannedTimeCurve) {
        self.plan = plan
    }

    /// Switch to a new route's plan and keep the observed pace.
    mutating func rebase(plan: PlannedTimeCurve) {
        self.plan = plan
        lastPlanned = nil
        lastTime = nil
    }

    /// Replace the planned total, as when a fresher estimate arrives.
    mutating func setPlannedTotal(_ total: TimeInterval) {
        plan = plan.rescaled(total: total)
        lastPlanned = nil
    }

    /// Ratio of time taken to time planned over the recent drive, 1 when on plan.
    var pace: Double {
        min(max((elapsed + Self.priorSeconds) / (planned + Self.priorSeconds), 0.7), 2.5)
    }

    mutating func update(along: Double, speed: Double, time: Date) -> TimeInterval {
        let plannedNow = plan.seconds(at: along)
        if let lastTime, let lastPlanned {
            let dt = max(0, time.timeIntervalSince(lastTime))
            let gained = max(0, plannedNow - lastPlanned)
            stoppedSeconds = speed < 1 ? stoppedSeconds + dt : 0
            let decay = exp(-dt / Self.memorySeconds)
            let counted = stoppedSeconds > Self.longStopSeconds ? 0 : min(dt, Self.longStopSeconds + gained)
            elapsed = elapsed * decay + counted
            planned = planned * decay + gained
        }
        lastTime = time
        lastPlanned = plannedNow
        return remaining(along: along)
    }

    func remaining(along: Double) -> TimeInterval {
        let ahead = max(0, plan.total - plan.seconds(at: along))
        return max(0, ahead + (pace - 1) * Self.horizonSeconds * (1 - exp(-ahead / Self.horizonSeconds)))
    }
}

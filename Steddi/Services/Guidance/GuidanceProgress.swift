import Foundation

/// Decides which maneuver the driver is approaching, from the position along the route.
/// A maneuver stays the target while the car waits at it and through the turn itself, and is
/// released only once the car is past it and heading the way the route leaves it.
struct GuidanceProgress {

    static let backStepSeconds = 3.0
    static let backStepMeters = 15.0
    static let immediateBackStepMeters = 100.0
    static let holdSpeed = 1.0
    static let holdReleaseMeters = 15.0

    /// Index of the target maneuver. Never 0 (the depart) while the route has an arrival.
    private(set) var targetIndex = 1
    private(set) var distanceToTarget = 0.0
    private var behindSince: Date?
    private var heldAlong: Double?

    init(route: GuidanceRoute) {
        targetIndex = min(1, max(0, route.maneuvers.count - 1))
        distanceToTarget = route.maneuvers.indices.contains(targetIndex) ? route.maneuvers[targetIndex].along : 0
    }

    /// - Parameters:
    ///   - speed: ground speed in m/s, nil when the fix has none.
    ///   - mayAdvance: false holds the target, as when the car is off the route.
    /// - Returns: true when the target changed.
    @discardableResult
    mutating func update(route: GuidanceRoute, along: Double, speed: Double?, time: Date, mayAdvance: Bool) -> Bool {
        let maneuvers = route.maneuvers
        guard maneuvers.count >= 2 else { return false }
        let before = targetIndex
        let v = max(0, speed ?? 0)

        if mayAdvance {
            while targetIndex < maneuvers.count - 1 {
                let target = maneuvers[targetIndex]
                let gap = maneuvers[targetIndex + 1].along - target.along
                let margin = min(max(15, v), max(0.5, gap / 2))
                guard along >= target.along + margin else { break }
                let farPast = along >= target.along + min(60, gap)
                var headingAgrees = true
                if let out = target.bearingOut, let current = route.bearing(at: along) {
                    headingAgrees = RouteGeometry.angularDifference(out, current) <= 35
                }
                guard headingAgrees || farPast else { break }
                targetIndex += 1
            }
        }

        // The car is solidly before the maneuver it had already passed: follow it back.
        if targetIndex > 1 {
            let previous = maneuvers[targetIndex - 1]
            if along < previous.along - Self.backStepMeters {
                if behindSince == nil { behindSince = time }
                let waited = time.timeIntervalSince(behindSince ?? time)
                if waited >= Self.backStepSeconds - 0.05 || along < previous.along - Self.immediateBackStepMeters {
                    while targetIndex > 1, along < maneuvers[targetIndex - 1].along - Self.backStepMeters {
                        targetIndex -= 1
                    }
                    behindSince = nil
                }
            } else {
                behindSince = nil
            }
        } else {
            behindSince = nil
        }

        let changed = targetIndex != before
        let raw = max(0, maneuvers[targetIndex].along - along)
        if changed { heldAlong = nil }
        // Standing still, GPS scatter must not move the number.
        if let speed, speed < Self.holdSpeed, let heldAlong, abs(along - heldAlong) < Self.holdReleaseMeters {
            return changed
        }
        heldAlong = along
        distanceToTarget = raw
        return changed
    }
}

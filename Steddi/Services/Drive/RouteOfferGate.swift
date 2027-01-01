import CoreLocation
import Foundation

/// When a faster route may be offered. The question never stands beside a turn or a camera card,
/// and it is gone before the roads part.
struct RouteOfferGate {
    static let turnQuietSeconds = 15.0
    static let quietAfterSeconds = 3.0
    static let leaveBeforeSplitSeconds = 15.0
    static let askBeforeSplitSeconds = 25.0
    static let longestWaitSeconds = 60.0
    fileprivate static let standingSpeed = 1.0
    /// A car waiting at a light will drive on, so the split is timed at no less than this speed.
    fileprivate static let slowestSplitSpeed = 5.0

    /// What the car is doing, as far as a question to its driver is concerned.
    struct Moment: Equatable {
        /// Nil with no turn ahead, and while the car stands still.
        var secondsToTurn: Double?
        /// Nil when the roads do not part ahead of the car.
        var secondsToSplit: Double?
        var hasCameraCard = false
        var isOffRoute = false
        var isInView = true
    }

    enum Verdict: Equatable {
        case show
        case hide
        /// Too late to be worth asking.
        case drop
    }

    private var quietUntil: Date?
    private var hiddenSince: Date?

    mutating func update(_ moment: Moment, isShown: Bool, now: Date) -> Verdict {
        if moment.isOffRoute { return .drop }
        if let split = moment.secondsToSplit,
           split <= Self.leaveBeforeSplitSeconds || (!isShown && split < Self.askBeforeSplitSeconds) {
            return .drop
        }
        if moment.hasCameraCard || moment.secondsToTurn.map({ $0 < Self.turnQuietSeconds }) == true {
            quietUntil = now.addingTimeInterval(Self.quietAfterSeconds)
        }
        let isQuiet = quietUntil.map { now < $0 && $0.timeIntervalSince(now) <= Self.quietAfterSeconds } ?? false
        guard isQuiet || !moment.isInView else {
            hiddenSince = nil
            return .show
        }
        let since = min(hiddenSince ?? now, now)
        hiddenSince = since
        return now.timeIntervalSince(since) >= Self.longestWaitSeconds ? .drop : .hide
    }
}

extension RouteOfferGate.Moment {
    @MainActor
    init(engine: NavigationEngine, splitAlong: Double?, isInView: Bool) {
        let along = engine.navPose?.distanceAlongRoute ?? 0
        let speed = engine.currentSpeedMph / 2.23694
        let turn = engine.upcomingManeuvers.first { $0.kind != .continueOn && $0.kind != .depart && $0.along >= along }
        self.init(
            secondsToTurn: speed < RouteOfferGate.standingSpeed ? nil : turn.map { ($0.along - along) / speed },
            secondsToSplit: splitAlong.map { ($0 - along) / max(speed, RouteOfferGate.slowestSplitSpeed) },
            hasCameraCard: engine.approachingCamera != nil,
            isOffRoute: engine.isOffRoute,
            isInView: isInView
        )
    }
}

extension RouteOfferGate {
    private static let alreadyPartedMeters = 50.0
    private static let sameLineMeters = 20.0
    private static let stepBackMeters = 10.0
    private static let farthestStepBack = 400.0

    /// Distance along `route` at which `other` leaves it, nil when it does not ahead of the car
    /// or already has.
    static func splitAlong(
        of route: [CLLocationCoordinate2D], from other: [CLLocationCoordinate2D], after along: Double
    ) -> Double? {
        guard route.count >= 2, other.count >= 2 else { return nil }
        let line = DriveLine(route)
        guard let apart = line.stretches(awayFrom: other).first(where: { $0.upperBound > along }),
              apart.lowerBound > along + alreadyPartedMeters else { return nil }
        // Lines count as apart only once they are well clear of each other, which is past the turn itself.
        let near = NearbyPoints(other)
        let farthest = max(along, apart.lowerBound - farthestStepBack)
        for distance in stride(from: apart.lowerBound, through: farthest, by: -stepBackMeters)
        where near.contains(line.point(at: distance), within: sameLineMeters) {
            return distance
        }
        return apart.lowerBound
    }
}

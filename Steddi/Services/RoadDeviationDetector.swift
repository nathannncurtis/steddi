import Foundation
import CoreLocation

/// What the road matcher said about one fix.
enum RoadReading: Sendable, Equatable {
    /// No road data here.
    case unavailable
    /// The roads here are known and none of them explains the fix.
    case noRoad
    case road(RoadPosition, isService: Bool)

    /// - Parameter graph: the graph `position` was matched on, nil when none is cached here.
    init(position: RoadPosition?, graph: RoadGraph?) {
        guard let graph, !graph.edges.isEmpty else {
            self = .unavailable
            return
        }
        guard let position, position.edge >= 0, Int(position.edge) < graph.edges.count else {
            self = .noRoad
            return
        }
        self = .road(position, isService: graph.edges[Int(position.edge)].attrs.contains(.isService))
    }
}

enum RoadDeviation: Sendable, Equatable {
    case otherRoad
    case wrongWay
}

enum RoadVerdict: Sendable, Equatable {
    case onRoute
    /// Beside the route in a lot, at a pump, in a tunnel, or too close to call: no alarm.
    case setAside
    case offRoute(RoadDeviation)
    /// The roads cannot tell. Distance and course decide.
    case undecided
}

/// Tells from the road the car is on whether it has left the route. Each fix that puts the car on
/// another road adds evidence, weighted by how clearly that road differs from the route's own, and
/// each fix on the route takes it away.
struct RoadDeviationDetector: Sendable {

    enum Tuning {
        static let evidenceToReport = 6.5
        /// GPS error can hold a car on the road beside its own for ten seconds, so that road takes longer to believe.
        static let evidenceToReportParallel = 16.0
        static let evidenceBeyondReport = 3.0
        static let minimumFixes = 2
        /// A matcher this sure or surer counts the same: its errors last for many fixes.
        static let confidenceLimit = 0.9
        static let minimumConfidence = 0.65

        static let worstAccuracy = 50.0
        static let staleSeconds = 10.0
        static let courseSpeed = 2.5
        static let standingSpeed = 1.5
        /// Below this a service road or open ground is a lot, not a road being followed.
        static let lotSpeed = 11.0
        static let lotReachMeters = 300.0
        static let leavingLotSpeed = 7.0
        static let leavingLotMeters = 60.0
        static let tunnelReachMeters = 150.0

        static let roadWidthMeters = 10.0
        /// Meters in one fix that count in full.
        static let fullStepMeters = 6.0
        static let fullStepPerAccuracy = 0.4
        /// Roads closer together than this many meters, or multiples of accuracy, cannot be told apart.
        static let closestRoadsMeters = 6.0
        static let closestRoadsPerAccuracy = 1.4
        static let closestRoadsBeforeRoutePerAccuracy = 2.5
        static let separationRampMeters = 10.0
        /// How far across from the route's road to the other one the fix must lie, 0...1.
        static let crossingStart = 0.45
        static let crossingRamp = 0.4
        static let junctionReachMeters = 800.0
        static let parallelReachPerAccuracy = 3.5
        /// The same, while the matcher has a road for the car: GPS error alone reaches this far.
        static let matchedReachPerAccuracy = 5.0
        static let parallelDegrees = 30.0
    }

    private(set) var track: RouteRoadTrack
    private(set) var deviation: RoadDeviation?

    private var evidence = 0.0
    private var evidenceFixes = 0
    private var hasBeenOnRoute = false
    /// Meters driven on a road since leaving a lot, nil when not coming from one.
    private var metersSinceLot: Double?
    private var lastFix: RoadFix?

    init(track: RouteRoadTrack) {
        self.track = track
    }

    /// More of the same route's roads are known. What the car has done so far still counts.
    mutating func extend(with track: RouteRoadTrack) {
        self.track = track
    }

    /// Forget the current episode, so a car that stays off the route is reported again.
    mutating func rearm() {
        deviation = nil
        evidence = 0
        evidenceFixes = 0
    }

    /// - Parameters:
    ///   - along: the fix's position along the route, in meters.
    ///   - offLine: its distance from the route line.
    ///   - mayReport: false while a deviation must not be reported yet.
    mutating func update(
        _ fix: RoadFix,
        reading: RoadReading,
        along: Double,
        offLine: Double,
        mayReport: Bool = true
    ) -> RoadVerdict {
        let verdict = weigh(fix, reading: reading, along: along, offLine: offLine, mayReport: mayReport)
        var reach = Tuning.parallelReachPerAccuracy
        if case .road = reading { reach = Tuning.matchedReachPerAccuracy }
        guard verdict == .undecided, reading != .unavailable, fix.accuracy <= Tuning.worstAccuracy,
              offLine <= reach * fix.accuracy,
              let course = fix.course, let routeBearing = track.bearing(at: along),
              RouteRoadTrack.angle(course, routeBearing) <= Tuning.parallelDegrees
        else { return verdict }
        return .setAside
    }

    private mutating func weigh(
        _ fix: RoadFix,
        reading: RoadReading,
        along: Double,
        offLine: Double,
        mayReport: Bool
    ) -> RoadVerdict {
        let seconds = elapsed(to: fix)
        let speed = fix.speed ?? derivedSpeed(to: fix, seconds: seconds)
        lastFix = fix
        if seconds > Tuning.staleSeconds { evidence /= 2 }
        guard fix.accuracy >= 0, fix.accuracy <= Tuning.worstAccuracy else { return .undecided }

        var road: (position: RoadPosition, place: RouteRoadTrack.Place, isService: Bool)?
        if case .road(let position, let isService) = reading,
           position.distanceMeters <= max(20, 2.5 * fix.accuracy) {
            road = (position, track.place(of: position, near: along), isService)
        }

        if road?.place != .onRoute, track.isInTunnel(at: along) {
            return offLine < Tuning.tunnelReachMeters ? .setAside : .undecided
        }
        if reading == .unavailable { return .undecided }

        guard let (position, place, isService) = road,
              place == .onRoute || !isService || speed >= Tuning.lotSpeed else {
            guard deviation == nil, speed < Tuning.lotSpeed, offLine < Tuning.lotReachMeters,
                  road != nil || offLine > max(20, 1.5 * fix.accuracy) else {
                return current(otherwise: .undecided)
            }
            metersSinceLot = 0
            evidence = max(0, evidence - 1)
            return .setAside
        }

        let moved = min(speed * seconds, 40)
        let turnFromRoad = speed > Tuning.courseSpeed
            ? fix.course.map { RouteRoadTrack.angle($0, position.bearing) } ?? 0
            : 0
        let isSure = position.confidence >= Tuning.minimumConfidence

        if let driven = metersSinceLot {
            let isDriving = speed >= Tuning.leavingLotSpeed && isSure
                && position.distanceMeters <= 0.5 * (Tuning.roadWidthMeters + fix.accuracy)
            let total = isDriving ? driven + moved : driven
            metersSinceLot = place == .onRoute || total > Tuning.leavingLotMeters ? nil : total
        }

        let confidence = min(max(position.confidence, 0.5), Tuning.confidenceLimit)
        let strength = log(confidence / (1 - confidence))

        if place == .onRoute {
            // The matcher has not caught up with a car that turned around.
            if turnFromRoad > 120 { return current(otherwise: .undecided) }
            evidence = max(0, evidence - strength)
            if isSure { hasBeenOnRoute = true }
            if evidence == 0 {
                deviation = nil
                evidenceFixes = 0
            }
            return current(otherwise: isSure ? .onRoute : .undecided)
        }

        let kind: RoadDeviation = place == .againstRoute ? .wrongWay : .otherRoad
        if metersSinceLot != nil, deviation == nil,
           kind == .otherRoad || speed < Tuning.leavingLotSpeed {
            return .setAside
        }

        var gain = 0.0
        if speed >= Tuning.standingSpeed, turnFromRoad <= 60 {
            let step = min(1, moved / (Tuning.fullStepMeters + Tuning.fullStepPerAccuracy * fix.accuracy))
            gain = strength * step * step
                * Self.unit(1.5 - position.distanceMeters / (Tuning.roadWidthMeters + fix.accuracy))
            if kind == .otherRoad { gain *= distinctness(of: position, fix: fix, along: along) }
        }
        let needed = kind == .otherRoad && isBesideRoute(position, accuracy: fix.accuracy, along: along)
            ? Tuning.evidenceToReportParallel : Tuning.evidenceToReport
        let limit = (deviation == nil ? needed : Tuning.evidenceToReport) + Tuning.evidenceBeyondReport
        evidence = min(limit, evidence + gain)
        if gain > 0 { evidenceFixes += 1 }
        if mayReport, evidence >= needed, evidenceFixes >= Tuning.minimumFixes {
            deviation = kind
        }
        return current(otherwise: .undecided)
    }

    private func current(otherwise verdict: RoadVerdict) -> RoadVerdict {
        deviation.map { .offRoute($0) } ?? verdict
    }

    /// Whether the road runs along the route, within reach of this fix's error.
    private func isBesideRoute(_ position: RoadPosition, accuracy: Double, along: Double) -> Bool {
        guard let routeBearing = track.bearing(at: along),
              RouteRoadTrack.angle(position.bearing, routeBearing) <= Tuning.parallelDegrees else { return false }
        return track.distance(from: position.coordinate, near: along) < Tuning.matchedReachPerAccuracy * accuracy
    }

    /// How clearly a fix on another road is not on the route's road, 0...1. GPS error drifts
    /// slowly, so a road alongside the route needs room, and a junction the car could have taken.
    private func distinctness(of position: RoadPosition, fix: RoadFix, along: Double) -> Double {
        let separation = track.distance(from: position.coordinate, near: along)
        guard separation >= 1 else { return 0 }
        if separation < Tuning.parallelReachPerAccuracy * fix.accuracy,
           !track.hasJunction(from: along - Tuning.junctionReachMeters, to: along + 50) {
            return 0
        }
        let fromRoute = track.distance(from: fix.coordinate, near: along)
        let crossing = (fromRoute - position.distanceMeters) / separation
        let closest = max(
            Tuning.closestRoadsMeters,
            fix.accuracy * (hasBeenOnRoute ? Tuning.closestRoadsPerAccuracy : Tuning.closestRoadsBeforeRoutePerAccuracy)
        )
        return Self.unit((crossing - Tuning.crossingStart) / Tuning.crossingRamp)
            * Self.unit((separation - closest) / (Tuning.separationRampMeters + fix.accuracy))
    }

    private func elapsed(to fix: RoadFix) -> Double {
        guard let last = lastFix?.timestamp, let now = fix.timestamp else { return 1 }
        return max(0, now.timeIntervalSince(last))
    }

    private func derivedSpeed(to fix: RoadFix, seconds: Double) -> Double {
        guard let lastFix, seconds > 0 else { return 0 }
        return RouteGeometry.haversineDistance(from: lastFix.coordinate, to: fix.coordinate) / seconds
    }

    private static func unit(_ value: Double) -> Double {
        min(1, max(0, value))
    }
}

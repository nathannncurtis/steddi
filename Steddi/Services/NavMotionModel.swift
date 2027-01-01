import Foundation
import CoreLocation

/// One GPS fix as the map needs it: the raw position plus its match on the route, if any.
struct NavFix {
    let coordinate: CLLocationCoordinate2D
    let courseDegrees: Double?
    let speedMPS: Double
    let horizontalAccuracy: Double
    let timestamp: Date
    let pose: NavPose?
    /// The phone is sure enough of the course to believe it at walking pace.
    var isCourseSure = false
    /// The roads say the car is on another road than the route's.
    var isPlacedElsewhere = false
    /// No position came: worked out from the last speed.
    var isEstimated = false
}

extension NavFix {
    private static let maximumArrivedAccuracy: Double = 50
    private static let sureCourseDegrees: Double = 25

    /// After arrival the engine stops being fed and the map's location carries the display.
    @MainActor
    init?(engine: NavigationEngine, mapLocation: CLLocation?) {
        if engine.hasArrived, let mapLocation,
           mapLocation.horizontalAccuracy >= 0,
           mapLocation.horizontalAccuracy <= Self.maximumArrivedAccuracy {
            self.init(
                coordinate: mapLocation.coordinate,
                courseDegrees: mapLocation.course >= 0 ? mapLocation.course : nil,
                speedMPS: max(0, mapLocation.speed),
                horizontalAccuracy: mapLocation.horizontalAccuracy,
                timestamp: mapLocation.timestamp,
                pose: nil
            )
            return
        }
        guard let pose = engine.navPose, let raw = engine.currentCoordinate else { return nil }
        self.init(
            coordinate: raw,
            courseDegrees: engine.placedBearing ?? pose.courseDegrees,
            speedMPS: pose.speedMPS,
            horizontalAccuracy: max(0, pose.horizontalAccuracy ?? 0),
            timestamp: pose.fixTimestamp,
            pose: engine.hasArrived ? nil : pose,
            isCourseSure: pose.courseAccuracyDegrees.map { $0 <= Self.sureCourseDegrees } ?? false,
            isPlacedElsewhere: engine.placedBearing != nil,
            isEstimated: pose.isEstimated
        )
    }
}

struct NavDisplayFrame {
    let coordinate: CLLocationCoordinate2D
    let headingDegrees: Double
    let speedMPS: Double
    /// Which way the road runs just ahead of the car; the course while off the route.
    var roadDegrees: Double? = nil
    /// nil while the car is shown off the route.
    let distanceAlongRoute: Double?
}

/// Position and heading to draw on every frame. On the route the car rides the line; off it,
/// it shows the real position and course; changes between the two are eased.
struct NavMotionModel {

    private enum Space { case route, free }

    private struct Anchor {
        var coordinate: CLLocationCoordinate2D
        var course: Double?
        var speedMPS: Double
        var time: TimeInterval
    }

    private static let courseMinimumSpeed: Double = 2.5
    private static let headingHoldSpeed: Double = 1
    private static let creepSpeed: Double = 1
    private static let leaveMeters: Double = 25
    private static let missedCornerMeters: Double = 8
    private static let nearRouteMeters: Double = 15
    private static let courseAgreement: Double = 25
    private static let turnedOffAngle: Double = 45
    private static let wrongWayAngle: Double = 120
    private static let cornerAngle: Double = 40
    private static let cornerReach: Double = 10
    private static let cornerSpacing: Double = 30
    private static let tangentReach: Double = 5
    private static let headingTimeConstant: TimeInterval = 0.4
    private static let maximumTurnRate: Double = 90
    private static let offsetTimeConstant: TimeInterval = 0.25
    private static let maximumOffsetSpeed: Double = 25
    private static let snapMeters: Double = 80
    private static let maximumFixAge: TimeInterval = 2
    private static let metersPerDegree: Double = 111_195

    private(set) var route: [CLLocationCoordinate2D] = []
    private var cumulative: [Double] = []
    private var corners: [Double] = []

    private var along = NavPoseInterpolator()
    private var alongLimit: Double = 0
    private var space = Space.free
    private var needsDecision = true
    private var returningFixes = 0
    private var heldAtCorner = false

    private var anchor: Anchor?
    private var offsetEast: Double = 0
    private var offsetNorth: Double = 0
    private var offsetTime: TimeInterval = 0

    private var lastRaw: CLLocationCoordinate2D?
    private var lastFixTimestamp: Date?
    private var lastEstimateTimestamp: Date?
    private var heading: Double?
    /// The car still faces the way it last drove, until it shows another.
    private var isHeadingKept = false
    private var headingTime: TimeInterval?

    private var total: Double { cumulative.last ?? 0 }

    // MARK: - Route

    func isFollowing(_ coords: [CLLocationCoordinate2D]) -> Bool {
        guard coords.count == route.count else { return false }
        // Asked on every frame, and nearly always about the very same array.
        let isSameArray = coords.withUnsafeBufferPointer { theirs in
            route.withUnsafeBufferPointer { $0.baseAddress == theirs.baseAddress }
        }
        return isSameArray || zip(coords, route).allSatisfy {
            $0.latitude == $1.latitude && $0.longitude == $1.longitude
        }
    }

    /// Swap the route under a moving car. The car carries on from where it is drawn until a fix
    /// matched to the new route arrives.
    mutating func setRoute(_ coords: [CLLocationCoordinate2D], at now: TimeInterval) {
        if space == .route, let shown = position(at: now) {
            anchor = Anchor(coordinate: shown, course: heading, speedMPS: anchor?.speedMPS ?? 0, time: now)
            clearOffset()
        }
        route = coords
        cumulative = RouteGeometry.cumulativeDistances(coords)
        corners = Self.sharpCorners(coords, cumulative)
        along.reset()
        space = .free
        needsDecision = true
    }

    /// Where the drive opens. A parked car has no course, so it faces the way it last drove, else along the route.
    mutating func open(
        at coordinate: CLLocationCoordinate2D, courseDegrees: Double?, speedMPS: Double,
        lastCourse: Double? = nil, now: TimeInterval
    ) {
        anchor = Anchor(coordinate: coordinate, course: nil, speedMPS: 0, time: now)
        if let courseDegrees, courseDegrees >= 0, speedMPS > Self.courseMinimumSpeed {
            heading = courseDegrees
        } else if let lastCourse {
            heading = lastCourse
            isHeadingKept = true
        } else {
            let distance = RouteGeometry.alongDistance(of: coordinate, polyline: route, cumulative: cumulative)
            heading = tangent(from: distance - Self.tangentReach, to: distance + Self.tangentReach)
        }
    }

    // MARK: - Fixes

    /// Returns false when the fix was already seen.
    @discardableResult
    mutating func push(_ fix: NavFix, at now: TimeInterval, wallClock: Date) -> Bool {
        if let lastFixTimestamp, fix.timestamp <= lastFixTimestamp { return false }
        // A real position counts even when it is a little older than the guess before it.
        let endsGuess = lastEstimateTimestamp != nil && !fix.isEstimated
        if fix.isEstimated, let lastEstimateTimestamp, fix.timestamp <= lastEstimateTimestamp { return false }
        let shown = position(at: now)
        let course = reportedCourse(of: fix)
        if course != nil { isHeadingKept = false }
        if fix.isEstimated {
            lastEstimateTimestamp = fix.timestamp
        } else {
            lastFixTimestamp = fix.timestamp
            lastEstimateTimestamp = nil
        }
        lastRaw = fix.coordinate
        let age = min(max(0, wallClock.timeIntervalSince(fix.timestamp)), Self.maximumFixAge)

        let previousSpace = space
        if let pose = fix.pose, belongsToRoute(pose) {
            if match(pose, fix: fix, course: course), space == .route {
                if previousSpace == .free { along.reset() }
                alongLimit = predictionLimit(from: pose.distanceAlongRoute, course: course)
                along.push(pose, at: now, fixAge: age, maxDistance: alongLimit, endsGuess: endsGuess)
            }
        } else {
            space = .free
            needsDecision = true
        }

        var origin = fix.coordinate
        if previousSpace == .free, fix.speedMPS < NavPoseInterpolator.stationarySpeedMPS, let shown,
           RouteGeometry.haversineDistance(from: shown, to: origin) < Self.nearRouteMeters {
            origin = shown
        }
        anchor = Anchor(coordinate: origin, course: course, speedMPS: fix.speedMPS, time: now - age)

        if let shown, space == .free || previousSpace == .free {
            ease(from: shown, at: now)
        }
        return true
    }

    private func reportedCourse(of fix: NavFix) -> Double? {
        guard fix.speedMPS > (fix.isCourseSure ? Self.creepSpeed : Self.courseMinimumSpeed) else { return nil }
        if let course = fix.courseDegrees { return course }
        guard let lastRaw, RouteGeometry.haversineDistance(from: lastRaw, to: fix.coordinate) >= 4 else { return nil }
        return RouteGeometry.bearing(from: lastRaw, to: fix.coordinate)
    }

    /// A pose measured along a different route carries a distance that means nothing here.
    private func belongsToRoute(_ pose: NavPose) -> Bool {
        guard let expected = RouteGeometry.coordinate(
            atDistance: pose.distanceAlongRoute, polyline: route, cumulative: cumulative
        ) else { return false }
        return RouteGeometry.haversineDistance(from: expected, to: pose.snappedCoordinate) < 30
    }

    /// Decide whether the car is on the route. Returns false when the match is not trusted yet
    /// and the along-route prediction should not adopt it.
    private mutating func match(_ pose: NavPose, fix: NavFix, course: Double?) -> Bool {
        let away = RouteGeometry.haversineDistance(from: fix.coordinate, to: pose.snappedCoordinate)
        let near = max(Self.nearRouteMeters, 1.5 * fix.horizontalAccuracy)
        let far = max(Self.leaveMeters, near)

        if needsDecision {
            needsDecision = false
            enter(away > far || fix.isPlacedElsewhere ? .free : .route)
            return true
        }

        if fix.isPlacedElsewhere {
            enter(.free)
            return true
        }

        let distance = pose.distanceAlongRoute
        let ahead = tangent(from: distance, to: distance + Self.cornerReach)
        let turn = course.flatMap { course in ahead.map { RouteGeometry.angleBetween(course, $0) } } ?? 0

        switch space {
        case .route:
            let missedCorner = alongLimit < total && distance >= alongLimit - 2
                && away > max(Self.missedCornerMeters, fix.horizontalAccuracy) && turn > 45
            if away > far || (away > near && turn > Self.courseAgreement)
                || turn > Self.wrongWayAngle || missedCorner {
                enter(.free)
                return true
            }
            if let course, away > max(5, 0.75 * fix.horizontalAccuracy),
               angleOffRoute(course, near: distance, speed: fix.speedMPS) > Self.turnedOffAngle {
                enter(.free)
                return true
            }
            if distance > alongLimit, turn > 45, distance - alongLimit <= away, !heldAtCorner {
                heldAtCorner = true
                return false
            }
            heldAtCorner = false
            return true

        case .free:
            if away > near {
                returningFixes = 0
            } else if course != nil {
                returningFixes = turn <= Self.courseAgreement ? returningFixes + 1 : 0
            }
            if returningFixes >= 2 { enter(.route) }
            return true
        }
    }

    private mutating func enter(_ next: Space) {
        space = next
        returningFixes = 0
        heldAtCorner = false
    }

    private func angleOffRoute(_ course: Double, near distance: Double, speed: Double) -> Double {
        RouteGeometry.angleOffRoute(
            course: course, from: distance - NavigationEngine.courseLagMeters(speed: speed), to: distance + 15,
            polyline: route, cumulative: cumulative
        )
    }

    /// Prediction stops at the next sharp corner until a fix proves the car took it, or its course
    /// shows it already turning the route's way.
    private func predictionLimit(from distance: Double, course: Double?) -> Double {
        guard let corner = corners.first(where: { $0 >= distance - 2 }) else { return total }
        guard let course, corner - distance < 30,
              let into = tangent(from: corner - 15, to: corner - 5),
              let out = tangent(from: corner + 5, to: corner + 15),
              RouteGeometry.angleBetween(course, out) + 20 < RouteGeometry.angleBetween(into, out) else { return corner }
        return corners.first { $0 > corner + 5 } ?? total
    }

    // MARK: - Frames

    mutating func frame(at now: TimeInterval) -> NavDisplayFrame? {
        guard let coordinate = position(at: now) else { return nil }
        updateHeading(at: now)
        return NavDisplayFrame(
            coordinate: coordinate,
            headingDegrees: heading ?? 0,
            speedMPS: anchor?.speedMPS ?? 0,
            roadDegrees: roadDirection(),
            distanceAlongRoute: space == .route ? along.displayedDistance : nil
        )
    }

    private func roadDirection() -> Double? {
        guard space == .route, let distance = along.displayedDistance else { return nil }
        return tangent(from: distance, to: min(distance + Self.tangentReach * 2, max(distance, alongLimit)))
    }

    private mutating func position(at now: TimeInterval) -> CLLocationCoordinate2D? {
        guard let ideal = idealPosition(at: now) else { return nil }
        let size = (offsetEast * offsetEast + offsetNorth * offsetNorth).squareRoot()
        if size > 0 {
            let dt = max(0, now - offsetTime)
            let step = min(size * (1 - exp(-dt / Self.offsetTimeConstant)), Self.maximumOffsetSpeed * dt)
            let remaining = size - step < 0.01 ? 0 : (size - step) / size
            offsetEast *= remaining
            offsetNorth *= remaining
        }
        offsetTime = now
        return CLLocationCoordinate2D(
            latitude: ideal.latitude + offsetNorth / Self.metersPerDegree,
            longitude: ideal.longitude + offsetEast / (Self.metersPerDegree * cos(ideal.latitude * .pi / 180))
        )
    }

    private mutating func idealPosition(at now: TimeInterval) -> CLLocationCoordinate2D? {
        if space == .route, let distance = along.distanceAlongRoute(at: now) {
            return RouteGeometry.coordinate(atDistance: distance, polyline: route, cumulative: cumulative)
        }
        guard let anchor else { return nil }
        guard let course = anchor.course, anchor.speedMPS >= NavPoseInterpolator.stationarySpeedMPS else {
            return anchor.coordinate
        }
        let elapsed = min(max(0, now - anchor.time), NavPoseInterpolator.predictionHorizon)
        return RouteGeometry.offsetCoordinate(
            anchor.coordinate, distanceMeters: anchor.speedMPS * elapsed, bearingDegrees: course
        )
    }

    private mutating func ease(from shown: CLLocationCoordinate2D, at now: TimeInterval) {
        clearOffset()
        offsetTime = now
        guard let ideal = idealPosition(at: now),
              RouteGeometry.haversineDistance(from: ideal, to: shown) <= Self.snapMeters else { return }
        offsetNorth = (shown.latitude - ideal.latitude) * Self.metersPerDegree
        offsetEast = (shown.longitude - ideal.longitude) * Self.metersPerDegree * cos(ideal.latitude * .pi / 180)
    }

    private mutating func clearOffset() {
        offsetEast = 0
        offsetNorth = 0
    }

    private mutating func updateHeading(at now: TimeInterval) {
        let dt = max(0, now - (headingTime ?? now))
        headingTime = now
        let isMoving = (anchor?.speedMPS ?? 0) >= Self.headingHoldSpeed
        if heading != nil, !isMoving || isHeadingKept { return }

        let target: Double?
        if space == .route, let distance = along.displayedDistance {
            target = tangent(
                from: distance - Self.tangentReach,
                to: min(distance + Self.tangentReach, max(distance, alongLimit))
            )
        } else {
            target = anchor?.course
        }
        guard let target else { return }
        guard let current = heading else {
            heading = target
            return
        }
        let gap = RouteGeometry.angleBetween(current, target)
        guard gap > 0.001 else { return }
        let step = min(gap * (1 - exp(-dt / Self.headingTimeConstant)), Self.maximumTurnRate * dt)
        heading = RouteGeometry.smoothBearing(current: current, target: target, factor: step / gap)
    }

    // MARK: - Geometry

    private func tangent(from start: Double, to end: Double) -> Double? {
        Self.tangent(from: start, to: end, route: route, cumulative: cumulative)
    }

    private static func tangent(
        from start: Double,
        to end: Double,
        route: [CLLocationCoordinate2D],
        cumulative: [Double]
    ) -> Double? {
        guard let total = cumulative.last, total > 0 else { return nil }
        let reach = min(tangentReach, total)
        let low = min(max(0, start), total - reach)
        let high = min(total, max(end, low + 1))
        guard let from = RouteGeometry.coordinate(atDistance: low, polyline: route, cumulative: cumulative),
              let to = RouteGeometry.coordinate(atDistance: high, polyline: route, cumulative: cumulative),
              RouteGeometry.haversineDistance(from: from, to: to) > 0.5 else { return nil }
        return RouteGeometry.bearing(from: from, to: to)
    }

    private static func sharpCorners(_ route: [CLLocationCoordinate2D], _ cumulative: [Double]) -> [Double] {
        guard let total = cumulative.last else { return [] }
        var result: [Double] = []
        var lastSharp = -Double.infinity
        for distance in cumulative where distance >= cornerReach && distance <= total - cornerReach {
            guard let into = tangent(from: distance - cornerReach, to: distance, route: route, cumulative: cumulative),
                  let out = tangent(from: distance, to: distance + cornerReach, route: route, cumulative: cumulative),
                  RouteGeometry.angleBetween(into, out) >= cornerAngle else { continue }
            if distance - lastSharp > cornerSpacing { result.append(distance) }
            lastSharp = distance
        }
        return result
    }
}

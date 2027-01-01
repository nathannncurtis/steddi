import Foundation
import CoreLocation

/// A single snapshot of the navigation position projected onto the route polyline.
/// One pose is the source of truth for the puck, the camera, and the compass.
struct NavPose {
    /// Position snapped onto the route polyline.
    let snappedCoordinate: CLLocationCoordinate2D
    /// Index of the polyline segment the pose lies on.
    let segmentIndex: Int
    /// Fractional position along that segment (0...1).
    let t: Double
    /// Meters traveled along the route from its start.
    let distanceAlongRoute: Double
    /// Forward bearing of the route at this pose, looking ~35m ahead along the
    /// polyline. nil when no bearing can be derived — never a 0 sentinel.
    let segmentBearingDegrees: Double?
    /// Ground speed in meters per second (>= 0).
    let speedMPS: Double
    /// Timestamp of the GPS fix that produced this pose.
    let fixTimestamp: Date
    /// GPS course of the fix, nil when it had none.
    var courseDegrees: Double? = nil
    /// Horizontal accuracy of the fix in meters.
    var horizontalAccuracy: Double? = nil
    /// How far the course may be off, in degrees.
    var courseAccuracyDegrees: Double? = nil
    /// Worked out from the last speed, because no position came.
    var isEstimated = false
}

/// Pure coordinate geometry shared by the navigation engine, the map chase-cam,
/// and CarPlay. All functions are stateless.
enum RouteGeometry {

    // MARK: - Distance & Bearing

    static func haversineDistance(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> Double {
        let R = 6_371_000.0
        let dLat = (b.latitude - a.latitude) * .pi / 180
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let lat1 = a.latitude * .pi / 180
        let lat2 = b.latitude * .pi / 180
        let sinDLat = sin(dLat / 2)
        let sinDLon = sin(dLon / 2)
        let h = sinDLat * sinDLat + cos(lat1) * cos(lat2) * sinDLon * sinDLon
        return 2 * R * asin(sqrt(h))
    }

    /// Great-circle bearing from one coordinate to another, in degrees 0..<360.
    static func bearing(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D) -> Double {
        let dLon = (to.longitude - from.longitude) * .pi / 180
        let lat1 = from.latitude * .pi / 180
        let lat2 = to.latitude * .pi / 180
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        return normalizeBearing(atan2(y, x) * 180 / .pi)
    }

    /// Normalize any angle into 0..<360.
    static func normalizeBearing(_ degrees: Double) -> Double {
        let r = degrees.truncatingRemainder(dividingBy: 360)
        return r < 0 ? r + 360 : r
    }

    /// Smallest angle between two bearings, 0...180.
    static func angularDifference(_ a: Double, _ b: Double) -> Double {
        let d = abs(a - b).truncatingRemainder(dividingBy: 360)
        return d > 180 ? 360 - d : d
    }

    /// Circular low-pass: move `current` toward `target` by `factor`, handling
    /// the 360/0 wraparound so the shortest arc is always taken.
    static func smoothBearing(current: Double, target: Double, factor: Double) -> Double {
        var diff = target - current
        if diff > 180 { diff -= 360 }
        if diff < -180 { diff += 360 }
        return normalizeBearing(current + diff * factor)
    }

    /// Offset a coordinate by a distance along a bearing (chase-cam look-ahead).
    static func offsetCoordinate(_ coord: CLLocationCoordinate2D, distanceMeters: Double, bearingDegrees: Double) -> CLLocationCoordinate2D {
        let R = 6_371_000.0
        let d = distanceMeters / R
        let brng = bearingDegrees * .pi / 180
        let lat1 = coord.latitude * .pi / 180
        let lon1 = coord.longitude * .pi / 180

        let lat2 = asin(sin(lat1) * cos(d) + cos(lat1) * sin(d) * cos(brng))
        let lon2 = lon1 + atan2(sin(brng) * sin(d) * cos(lat1), cos(d) - sin(lat1) * sin(lat2))

        return CLLocationCoordinate2D(latitude: lat2 * 180 / .pi, longitude: lon2 * 180 / .pi)
    }

    /// Linear interpolation between two coordinates (fine at street scale).
    static func interpolate(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D, t: Double) -> CLLocationCoordinate2D {
        let clamped = max(0, min(1, t))
        return CLLocationCoordinate2D(
            latitude: a.latitude + (b.latitude - a.latitude) * clamped,
            longitude: a.longitude + (b.longitude - a.longitude) * clamped
        )
    }

    // MARK: - Polyline Walking

    /// Cumulative meters from the polyline start to each vertex.
    /// Result count equals the polyline count; first element is 0.
    static func cumulativeDistances(_ polyline: [CLLocationCoordinate2D]) -> [Double] {
        guard !polyline.isEmpty else { return [] }
        var result = [Double](repeating: 0, count: polyline.count)
        for i in 1..<polyline.count {
            result[i] = result[i - 1] + haversineDistance(from: polyline[i - 1], to: polyline[i])
        }
        return result
    }

    /// Coordinate found by walking `distance` meters along the polyline.
    /// Stays on the line through curves — never cuts corners.
    static func coordinate(
        atDistance distance: Double,
        polyline: [CLLocationCoordinate2D],
        cumulative: [Double]
    ) -> CLLocationCoordinate2D? {
        guard polyline.count >= 2, cumulative.count == polyline.count,
              let total = cumulative.last, total > 0 else { return polyline.first }
        if distance <= 0 { return polyline.first }
        if distance >= total { return polyline.last }

        // Binary search for the segment containing this arc length
        var lo = 0
        var hi = cumulative.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if cumulative[mid] <= distance { lo = mid } else { hi = mid }
        }

        let segLength = cumulative[lo + 1] - cumulative[lo]
        let t = segLength > 0 ? (distance - cumulative[lo]) / segLength : 0
        return interpolate(from: polyline[lo], to: polyline[lo + 1], t: t)
    }

    /// Route bearing at an arc-length position, looking `lookAheadMeters` further
    /// along the polyline. Distance-based so dense vertex runs don't shorten the
    /// look-ahead. nil when the polyline is degenerate.
    static func bearing(
        atDistance distance: Double,
        polyline: [CLLocationCoordinate2D],
        cumulative: [Double],
        lookAheadMeters: Double = 35
    ) -> Double? {
        guard polyline.count >= 2, cumulative.count == polyline.count,
              let total = cumulative.last, total > 0 else { return nil }

        // Anchor the look-ahead window inside the route so the bearing stays
        // stable approaching the destination instead of collapsing to nil.
        let clamped = min(max(0, distance), total)
        let fromDistance = min(clamped, max(0, total - lookAheadMeters))
        let toDistance = min(total, fromDistance + lookAheadMeters)

        guard let from = coordinate(atDistance: fromDistance, polyline: polyline, cumulative: cumulative),
              let to = coordinate(atDistance: toDistance, polyline: polyline, cumulative: cumulative),
              haversineDistance(from: from, to: to) > 0.5 else { return nil }

        return bearing(from: from, to: to)
    }

    /// How far `course` is from every direction the route runs between the two distances: small
    /// anywhere in a turn the route makes, large once the car has turned where the route does not.
    static func angleOffRoute(
        course: Double,
        from start: Double,
        to end: Double,
        polyline: [CLLocationCoordinate2D],
        cumulative: [Double]
    ) -> Double {
        var least = Double.infinity
        for distance in stride(from: start, through: end, by: 5) {
            guard let direction = bearing(
                atDistance: distance, polyline: polyline, cumulative: cumulative, lookAheadMeters: 5
            ) else { continue }
            least = min(least, angularDifference(course, direction))
        }
        return least.isFinite ? least : 0
    }

    /// Collapse out-and-back spikes (… A → B → A …) left in stitched geometry
    /// by legacy chained per-leg routing, where every plot point became a trip
    /// destination with a snap-to-address spur. Iterates until stable so
    /// multi-vertex spurs fully unwind. Adjacent near-duplicates are deduped.
    static func removeSpikes(
        _ polyline: [CLLocationCoordinate2D],
        epsilonMeters: Double = 3
    ) -> [CLLocationCoordinate2D] {
        var coords = polyline
        var changed = true
        while changed {
            changed = false

            // Dedupe adjacent vertices within epsilon
            var deduped: [CLLocationCoordinate2D] = []
            for coord in coords {
                if let last = deduped.last, haversineDistance(from: last, to: coord) < epsilonMeters {
                    continue
                }
                deduped.append(coord)
            }
            if deduped.count != coords.count { changed = true }
            coords = deduped

            // Remove spike apexes whose neighbors coincide
            var i = 1
            while i < coords.count - 1 {
                if haversineDistance(from: coords[i - 1], to: coords[i + 1]) < epsilonMeters {
                    coords.remove(at: i)
                    changed = true
                } else {
                    i += 1
                }
            }
        }
        return coords
    }

    /// One-shot arc-length position of a point on a polyline — full scan over
    /// every segment, for cases (like recovery planning) that project a few
    /// points once and don't need RouteProjector's sliding window.
    static func alongDistance(
        of point: CLLocationCoordinate2D,
        polyline: [CLLocationCoordinate2D],
        cumulative: [Double]
    ) -> Double {
        guard polyline.count >= 2, cumulative.count == polyline.count else { return 0 }
        var bestAlong = 0.0
        var bestPerp = Double.greatestFiniteMagnitude
        for i in 0..<(polyline.count - 1) {
            let projection = projectOntoSegment(point: point, segStart: polyline[i], segEnd: polyline[i + 1])
            if projection.distance < bestPerp {
                bestPerp = projection.distance
                bestAlong = cumulative[i] + projection.t * (cumulative[i + 1] - cumulative[i])
            }
        }
        return bestAlong
    }

    /// Arc-length position of a point, searching only at or after `notBefore`, so a route that
    /// retraces itself resolves to the pass being driven. Among near-equal matches the one closest
    /// to `expected` wins, else the earliest.
    static func alongDistance(
        of point: CLLocationCoordinate2D,
        polyline: [CLLocationCoordinate2D],
        cumulative: [Double],
        notBefore: Double,
        expected: Double?
    ) -> (along: Double, perpendicular: Double)? {
        guard polyline.count >= 2, cumulative.count == polyline.count else { return nil }
        let tieMeters = 15.0
        var candidates: [(along: Double, perpendicular: Double)] = []
        var bestPerp = Double.greatestFiniteMagnitude
        for i in 0..<(polyline.count - 1) where cumulative[i + 1] >= notBefore {
            let projection = projectOntoSegment(point: point, segStart: polyline[i], segEnd: polyline[i + 1])
            var along = cumulative[i] + projection.t * (cumulative[i + 1] - cumulative[i])
            var perpendicular = projection.distance
            if along < notBefore {
                along = notBefore
                if let clamped = coordinate(atDistance: notBefore, polyline: polyline, cumulative: cumulative) {
                    perpendicular = haversineDistance(from: point, to: clamped)
                }
            }
            candidates.append((along, perpendicular))
            bestPerp = min(bestPerp, perpendicular)
        }
        let close = candidates.filter { $0.perpendicular <= bestPerp + tieMeters }
        guard !close.isEmpty else { return nil }
        if let expected {
            return close.min { abs($0.along - expected) < abs($1.along - expected) }
        }
        return close.min { $0.along < $1.along }
    }

    /// Project a point onto one segment. Returns the snapped coordinate, the
    /// fractional position t along the segment, and the perpendicular distance.
    static func projectOntoSegment(
        point: CLLocationCoordinate2D,
        segStart: CLLocationCoordinate2D,
        segEnd: CLLocationCoordinate2D
    ) -> (snapped: CLLocationCoordinate2D, t: Double, distance: Double) {
        let cosLat = cos(point.latitude * .pi / 180)
        let px = (point.longitude - segStart.longitude) * cosLat
        let py = point.latitude - segStart.latitude
        let dx = (segEnd.longitude - segStart.longitude) * cosLat
        let dy = segEnd.latitude - segStart.latitude

        let segLenSq = dx * dx + dy * dy
        var t: Double = 0
        if segLenSq > 0 {
            t = max(0, min(1, ((px * dx) + (py * dy)) / segLenSq))
        }

        let snapped = interpolate(from: segStart, to: segEnd, t: t)
        return (snapped, t, haversineDistance(from: point, to: snapped))
    }

    // MARK: - Zone Containment

    /// Whether a point lies within `radiusMeters` of `center`.
    static func isPoint(
        _ point: CLLocationCoordinate2D,
        withinCircleCenter center: CLLocationCoordinate2D,
        radiusMeters: Double
    ) -> Bool {
        haversineDistance(from: center, to: point) <= radiusMeters
    }

    /// Shortest distance, in meters, from a point to a polyline (perpendicular
    /// to its nearest segment — not merely the nearest vertex). Returns
    /// `.infinity` for an empty polyline; the point-to-point distance for a
    /// single-vertex polyline.
    static func distance(
        from point: CLLocationCoordinate2D,
        toPolyline polyline: [CLLocationCoordinate2D]
    ) -> Double {
        guard !polyline.isEmpty else { return .infinity }
        guard polyline.count >= 2 else { return haversineDistance(from: point, to: polyline[0]) }

        var best = Double.greatestFiniteMagnitude
        for i in 0..<(polyline.count - 1) {
            let d = projectOntoSegment(point: point, segStart: polyline[i], segEnd: polyline[i + 1]).distance
            if d < best { best = d }
        }
        return best
    }

    /// Whether a point lies within `bufferMeters` of a corridor centerline.
    static func isPoint(
        _ point: CLLocationCoordinate2D,
        withinCorridor centerline: [CLLocationCoordinate2D],
        bufferMeters: Double
    ) -> Bool {
        distance(from: point, toPolyline: centerline) <= bufferMeters
    }

    /// Ray-casting point-in-polygon test in lat/lon space. The polygon may be
    /// open or explicitly closed (a trailing vertex equal to the first is
    /// tolerated). Points exactly on an edge are treated consistently but their
    /// inclusion is undefined, as is standard for ray casting. Returns false
    /// for degenerate polygons (< 3 vertices).
    static func isPoint(
        _ point: CLLocationCoordinate2D,
        insidePolygon polygon: [CLLocationCoordinate2D]
    ) -> Bool {
        // Drop a duplicated closing vertex so the wrap-around edge isn't
        // double-counted.
        var ring = polygon
        if ring.count >= 2, let first = ring.first, let last = ring.last,
           first.latitude == last.latitude, first.longitude == last.longitude {
            ring.removeLast()
        }
        guard ring.count >= 3 else { return false }

        let x = point.longitude
        let y = point.latitude
        var inside = false
        var j = ring.count - 1
        for i in 0..<ring.count {
            let xi = ring[i].longitude
            let yi = ring[i].latitude
            let xj = ring[j].longitude
            let yj = ring[j].latitude

            // Edge straddles the horizontal ray, and the crossing is to the
            // right of the test point.
            if ((yi > y) != (yj > y)),
               x < (xj - xi) * (y - yi) / (yj - yi) + xi {
                inside.toggle()
            }
            j = i
        }
        return inside
    }
}

// MARK: - Route Projection

/// Result of projecting a GPS fix onto the route polyline.
struct RouteProjection {
    let snappedCoordinate: CLLocationCoordinate2D
    let segmentIndex: Int
    let t: Double
    let distanceAlongRoute: Double
    let perpendicularDistance: Double
    /// True when this match came from a whole-route rescan that moved the position
    /// further than the car could have driven since the last fix.
    var isJump: Bool = false
}

/// Projects GPS fixes onto a route polyline. The search is bounded by how far the car can
/// have moved since the last fix, so a route that crosses or runs beside itself snaps to the
/// pass being driven.
struct RouteProjector {

    let polyline: [CLLocationCoordinate2D]
    let cumulativeDistances: [Double]

    /// A bounded match farther than this is not trusted.
    private let fullRescanThreshold: Double
    /// The fix's accuracy: what separates two passes of the route, never two points of one pass.
    private var tieEpsilonMeters = 1.0
    private var expectedAlong = 0.0
    private let elsewhereMarginMeters = 15.0
    private let reachSlackMeters = 50.0
    private let minimumBehindMeters = 15.0
    private let courseToleranceDegrees = 60.0
    private let courseMinimumSpeedMPS = 2.5
    private let firstFixTieMeters = 15.0
    private let samePassMeters = 40.0
    private let continuityMeters = 40.0
    /// How far past the usual reach a retraced road is searched for the pass ahead.
    private let retraceReachMeters = 600.0

    private var isAnchored = false
    private var lastDistanceAlong: Double?
    private var lastPoint: CLLocationCoordinate2D?
    private var lastTimestamp: Date?
    private var lastSpeed: Double = 0
    private var missCount = 0
    private var betterElsewhereCount = 0

    var totalDistance: Double { cumulativeDistances.last ?? 0 }

    init(polyline: [CLLocationCoordinate2D], fullRescanThreshold: Double = 80) {
        self.polyline = polyline
        self.cumulativeDistances = RouteGeometry.cumulativeDistances(polyline)
        self.fullRescanThreshold = fullRescanThreshold
    }

    /// Drop the local anchor so the next fix searches the whole route. The last arc-length
    /// position is kept as a hint, so shared out-and-back geometry resolves to the leg the car was on.
    mutating func resetWindow() {
        isAnchored = false
        missCount = 0
        betterElsewhereCount = 0
    }

    /// Project a raw GPS fix onto the route.
    /// - Parameters:
    ///   - course: GPS course in degrees, nil when invalid.
    ///   - speed: ground speed in m/s.
    ///   - timestamp: fix time; nil assumes one second since the last fix.
    ///   - accuracy: horizontal accuracy in meters; candidates within it count as equally near.
    mutating func project(
        _ point: CLLocationCoordinate2D,
        course: Double? = nil,
        speed: Double = 0,
        timestamp: Date? = nil,
        accuracy: Double? = nil
    ) -> RouteProjection? {
        guard polyline.count >= 2 else { return nil }
        let segmentCount = polyline.count - 1
        let usableCourse = speed > courseMinimumSpeedMPS ? course : nil
        tieEpsilonMeters = max(1, min(accuracy ?? 1, 25))

        var result: RouteProjection?
        if isAnchored, let lastAlong = lastDistanceAlong {
            var dt = 1.0
            if let timestamp, let lastTimestamp { dt = max(0, timestamp.timeIntervalSince(lastTimestamp)) }
            expectedAlong = lastAlong + (max(0, speed) + lastSpeed) / 2 * dt
            let moved = lastPoint.map { RouteGeometry.haversineDistance(from: $0, to: point) } ?? 0
            let reach = max(2 * max(speed, lastSpeed) * dt, 1.5 * moved) + reachSlackMeters
            let behind = max(minimumBehindMeters, 1.5 * moved)
            var local = best(of: point, from: lastAlong - behind, to: lastAlong + reach, course: usableCourse)
            // On a road the route drives both ways, a car that turned back short of the route's own
            // turn-around is on the pass ahead, not reversing along the pass behind.
            if let backward = local, backward.distanceAlongRoute < lastAlong - minimumBehindMeters,
               let ahead = best(
                   of: point, from: lastAlong, to: lastAlong + reach + retraceReachMeters,
                   course: usableCourse, requiringCourse: true
               ),
               ahead.perpendicularDistance <= backward.perpendicularDistance + tieEpsilonMeters {
                local = ahead
            }
            if let local, local.perpendicularDistance <= fullRescanThreshold {
                missCount = 0
                result = local
                // A match that is only fair while a clearly nearer one exists elsewhere, twice running, was wrong.
                if local.perpendicularDistance > max(25, 2 * (accuracy ?? 0)),
                   var global = best(of: point, from: 0, to: totalDistance, course: usableCourse),
                   global.perpendicularDistance + elsewhereMarginMeters < local.perpendicularDistance {
                    betterElsewhereCount += 1
                    if betterElsewhereCount >= 2 {
                        betterElsewhereCount = 0
                        global.isJump = true
                        result = global
                    }
                } else {
                    betterElsewhereCount = 0
                }
            } else {
                missCount += 1
                if missCount >= 2, var global = best(of: point, from: 0, to: totalDistance, course: usableCourse) {
                    missCount = 0
                    global.isJump = global.distanceAlongRoute > lastAlong + reach
                        || global.distanceAlongRoute < lastAlong - behind
                    result = global
                } else {
                    result = local
                }
            }
        } else if let lastAlong = lastDistanceAlong {
            expectedAlong = lastAlong
            result = best(of: point, from: 0, to: totalDistance, course: usableCourse)
        } else {
            result = earliestNearBest(of: point, segmentCount: segmentCount, course: usableCourse)
        }

        if let result {
            isAnchored = true
            lastDistanceAlong = result.distanceAlongRoute
            lastPoint = point
            lastSpeed = max(0, speed)
            if let timestamp { lastTimestamp = timestamp }
        }
        return result
    }

    /// Route bearing at an arc-length position (distance-based look-ahead).
    func bearing(atDistance distance: Double, lookAheadMeters: Double = 35) -> Double? {
        RouteGeometry.bearing(
            atDistance: distance,
            polyline: polyline,
            cumulative: cumulativeDistances,
            lookAheadMeters: lookAheadMeters
        )
    }

    /// Projection at a known arc-length position, for coasting through a GPS gap.
    func projection(atDistance distance: Double) -> RouteProjection? {
        guard polyline.count >= 2 else { return nil }
        let clamped = min(max(0, distance), totalDistance)
        var index = firstSegment(endingAtOrAfter: clamped)
        index = min(index, polyline.count - 2)
        let length = cumulativeDistances[index + 1] - cumulativeDistances[index]
        let t = length > 0 ? (clamped - cumulativeDistances[index]) / length : 0
        return RouteProjection(
            snappedCoordinate: RouteGeometry.interpolate(from: polyline[index], to: polyline[index + 1], t: t),
            segmentIndex: index,
            t: t,
            distanceAlongRoute: clamped,
            perpendicularDistance: 0
        )
    }

    private func firstSegment(endingAtOrAfter distance: Double) -> Int {
        var lo = 0
        var hi = polyline.count - 2
        while lo < hi {
            let mid = (lo + hi) / 2
            if cumulativeDistances[mid + 1] >= distance { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }

    private func candidate(of point: CLLocationCoordinate2D, segment i: Int, from: Double, to: Double) -> RouteProjection {
        let projected = RouteGeometry.projectOntoSegment(point: point, segStart: polyline[i], segEnd: polyline[i + 1])
        let length = cumulativeDistances[i + 1] - cumulativeDistances[i]
        let rawAlong = cumulativeDistances[i] + length * projected.t
        let along = min(max(rawAlong, from), to)
        guard along != rawAlong, length > 0 else {
            return RouteProjection(
                snappedCoordinate: projected.snapped, segmentIndex: i, t: projected.t,
                distanceAlongRoute: rawAlong, perpendicularDistance: projected.distance
            )
        }
        let t = min(max((along - cumulativeDistances[i]) / length, 0), 1)
        let snapped = RouteGeometry.interpolate(from: polyline[i], to: polyline[i + 1], t: t)
        return RouteProjection(
            snappedCoordinate: snapped, segmentIndex: i, t: t,
            distanceAlongRoute: cumulativeDistances[i] + length * t,
            perpendicularDistance: RouteGeometry.haversineDistance(from: point, to: snapped)
        )
    }

    private func agrees(segment i: Int, with course: Double?) -> Bool {
        courseExcess(segment: i, course: course) == 0
    }

    /// Degrees past the tolerance between the course and the segment.
    private func courseExcess(segment i: Int, course: Double?) -> Double {
        guard let course,
              RouteGeometry.haversineDistance(from: polyline[i], to: polyline[i + 1]) > 0.5 else { return 0 }
        let bearing = RouteGeometry.bearing(from: polyline[i], to: polyline[i + 1])
        return max(0, RouteGeometry.angularDifference(bearing, course) - courseToleranceDegrees)
    }

    /// Best match among segments overlapping [from, to].
    private func best(
        of point: CLLocationCoordinate2D,
        from: Double,
        to: Double,
        course: Double?,
        requiringCourse: Bool = false
    ) -> RouteProjection? {
        let lower = max(0, from)
        let upper = min(totalDistance, to)
        guard upper >= lower else { return nil }
        let start = firstSegment(endingAtOrAfter: lower)
        var best: RouteProjection?
        var least = Double.infinity
        var i = start
        while i < polyline.count - 1, cumulativeDistances[i] <= upper {
            let excess = courseExcess(segment: i, course: course)
            if excess == 0 || !requiringCourse {
                let found = candidate(of: point, segment: i, from: lower, to: upper)
                let price = cost(of: found, courseExcess: excess)
                if price < least {
                    least = price
                    best = found
                }
            }
            i += 1
        }
        return best
    }

    /// Square meters. A course that lags through a turn costs a segment less than the car being
    /// clearly on it; one that points the other way costs more than GPS error can.
    private func cost(of candidate: RouteProjection, courseExcess: Double) -> Double {
        let accuracy = tieEpsilonMeters * tieEpsilonMeters
        let gap = continuityGap(candidate)
        return candidate.perpendicularDistance * candidate.perpendicularDistance
            + accuracy * gap / (gap + continuityMeters)
            + 4 * accuracy * (courseExcess / 30) * (courseExcess / 30)
    }

    /// First fix of a route: the earliest position within a few meters of the nearest one, so a
    /// loop that ends where it starts begins at its start.
    private func earliestNearBest(of point: CLLocationCoordinate2D, segmentCount: Int, course: Double?) -> RouteProjection? {
        var all: [RouteProjection] = []
        var agreeing: [RouteProjection] = []
        for i in 0..<segmentCount {
            let found = candidate(of: point, segment: i, from: 0, to: totalDistance)
            all.append(found)
            if agrees(segment: i, with: course) { agreeing.append(found) }
        }
        let pool = agreeing.isEmpty ? all : agreeing
        guard let nearest = pool.map(\.perpendicularDistance).min() else { return nil }
        guard let earliest = pool.first(where: { $0.perpendicularDistance <= nearest + firstFixTieMeters }) else { return nil }
        // "Earliest" chooses between passes of the route; within the chosen pass the nearest point wins.
        return pool
            .filter { abs($0.distanceAlongRoute - earliest.distanceAlongRoute) < samePassMeters
                && $0.perpendicularDistance <= nearest + firstFixTieMeters }
            .min { $0.perpendicularDistance < $1.perpendicularDistance }
    }

    /// Meters from where the car's speed puts it. Measured from the last match instead, a moving car
    /// would trail by the accuracy of its fixes. Going backward counts more, so an out-and-back
    /// return leg does not re-snap to the outbound leg.
    private func continuityGap(_ candidate: RouteProjection) -> Double {
        let along = candidate.distanceAlongRoute
        return abs(along - expectedAlong) + max(0, (lastDistanceAlong ?? along) - along)
    }
}

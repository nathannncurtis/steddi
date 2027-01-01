import Foundation
import CoreLocation

/// Follows the car along one known line, however it got there.
struct LineFollower {
    static let lateralMeters: Double = 35
    static let headingDegrees: Double = 45
    private static let slowestCourseMPS: Double = 2
    private static let worstAccuracy: Double = 50
    /// How far a fix may fall behind the last one, and how far past a wrong-way match to look on.
    private static let slackMeters: Double = 30
    private static let maxPasses = 4

    let line: DriveLine
    private(set) var along: Double?
    private var joinedAt: Double?

    init(_ line: DriveLine) { self.line = line }

    /// Meters driven along the line without leaving it.
    var meters: Double { max(0, (along ?? 0) - (joinedAt ?? 0)) }
    var isOn: Bool { along != nil }
    var metersAhead: Double { along.map { line.length - $0 } ?? 0 }

    mutating func leave() {
        along = nil
        joinedAt = nil
    }

    mutating func update(_ fix: CLLocation) {
        guard fix.horizontalAccuracy >= 0, fix.horizontalAccuracy <= Self.worstAccuracy, line.line.count >= 2 else { return }
        let course = fix.speed >= Self.slowestCourseMPS && fix.course >= 0 ? fix.course : nil
        guard let found = place(fix.coordinate, course: course) else { return leave() }
        along = found
        joinedAt = joinedAt ?? found
    }

    private func place(_ car: CLLocationCoordinate2D, course: Double?) -> Double? {
        guard course != nil || isOn else { return nil }
        var start = along.map { max(0, $0 - Self.slackMeters) } ?? 0
        for _ in 0..<Self.maxPasses {
            guard let spot = RouteGeometry.alongDistance(
                of: car, polyline: line.line, cumulative: line.cumulative, notBefore: start, expected: along
            ), spot.perpendicular <= Self.lateralMeters else { return nil }
            guard let course, let bearing = RouteGeometry.bearing(
                atDistance: spot.along, polyline: line.line, cumulative: line.cumulative
            ) else { return spot.along }
            if RouteGeometry.angularDifference(course, bearing) <= Self.headingDegrees { return spot.along }
            guard along == nil else { return nil }
            start = spot.along + Self.slackMeters
        }
        return nil
    }
}

/// Another saved route of the same commute, as it was when the drive began.
struct SavedLine {
    let id: UUID
    let name: String?
    let encodedPolyline: String
}

/// Watches whether a car that left its route is taking another saved one.
struct OtherRoad {
    static let offeredSeconds: TimeInterval = 120
    static let confirmMeters: Double = 152
    static let confirmSeconds: TimeInterval = 8
    /// Left within this distance, it was not meant.
    static let meantMeters: Double = 305
    private static let leastAheadMeters: Double = 500
    private static let splitAheadMeters: Double = 150

    let route: SavedLine
    private(set) var follower: LineFollower

    /// Nil unless the car is on it now, and it goes another way than the route being left.
    init?(_ route: SavedLine, fix: CLLocation, leaving plan: [CLLocationCoordinate2D]) {
        self.route = route
        follower = LineFollower(DriveLine(PolylineEncoder.decode(route.encodedPolyline, precision: 6)))
        follower.update(fix)
        guard let along = follower.along, follower.metersAhead >= Self.leastAheadMeters,
              RouteGeometry.distance(from: follower.line.point(at: along + Self.splitAheadMeters), toPolyline: plan)
                  > DriveLine.sameRoadMeters
        else { return nil }
    }

    mutating func update(_ fix: CLLocation) { follower.update(fix) }
}

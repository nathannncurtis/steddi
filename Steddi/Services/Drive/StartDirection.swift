import Foundation
import CoreLocation

/// The first stretch of a drive. Pulling away from the route there is how the car was parked, not
/// a wrong turn.
struct StartDirection {
    static let settledMeters: Double = 152
    static let searchSeconds: TimeInterval = 8
    static let awayMeters: Double = 30
    private static let nearLineMeters: Double = 80
    private static let alongDegrees: Double = 60
    private static let awayDegrees: Double = 120

    private let line: DriveLine
    private var alongMeters = 0.0
    private var metersAway = 0.0
    private var last: CLLocationCoordinate2D?
    private(set) var searchSince: Date?
    private(set) var isOver = false

    init(_ line: DriveLine) { self.line = line }

    var isSearching: Bool { searchSince != nil && !isOver }

    mutating func finish() { isOver = true }

    /// Returns true once, when the car is driving off the other way and needs a route that begins there.
    mutating func update(_ fix: CLLocation, now: Date) -> Bool {
        guard !isOver else { return false }
        if let searchSince {
            if now.timeIntervalSince(searchSince) > Self.searchSeconds { isOver = true }
            return false
        }
        guard fix.speed >= NavigationEngine.courseMinimumSpeedMPS, fix.course >= 0, line.line.count >= 2 else { return false }
        defer { last = fix.coordinate }
        let along = RouteGeometry.alongDistance(of: fix.coordinate, polyline: line.line, cumulative: line.cumulative)
        guard let last,
              DriveGeometry.meters(line.point(at: along), fix.coordinate) <= Self.nearLineMeters,
              let bearing = RouteGeometry.bearing(
                  atDistance: along, polyline: line.line, cumulative: line.cumulative
              ) else { return false }
        let moved = DriveGeometry.meters(last, fix.coordinate)
        let angle = RouteGeometry.angularDifference(fix.course, bearing)
        if angle >= Self.awayDegrees {
            metersAway += moved
        } else {
            metersAway = 0
            if angle <= Self.alongDegrees { alongMeters += moved }
        }
        if alongMeters >= Self.settledMeters { isOver = true }
        guard metersAway >= Self.awayMeters else { return false }
        searchSince = now
        return true
    }
}

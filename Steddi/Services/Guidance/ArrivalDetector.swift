import Foundation
import CoreLocation

/// Decides when the drive has ended, including when the car parks away from the route's last point.
struct ArrivalDetector {

    struct Input {
        let coordinate: CLLocationCoordinate2D
        let along: Double
        let totalDistance: Double
        /// Distance from the fix to the route line.
        let offLine: Double
        /// Ground speed in m/s, nil when it is not known.
        let speed: Double?
        let time: Date
        let routeEnd: CLLocationCoordinate2D
        let pin: CLLocationCoordinate2D?
        /// A maneuver other than the arrival is still ahead of the car.
        let maneuverAhead: Bool
    }

    static let zoneMeters = 200.0
    static let reachMeters = 25.0
    static let parkedRadiusMeters = 250.0
    static let stoppedSpeed = 1.5
    static let parkedSeconds = 10.0
    static let longStopSeconds = 180.0

    /// Arrived because the car stood still, which a red light one street short does too.
    private(set) var isByStopping = false
    private var closestApproach = Double.greatestFiniteMagnitude
    private var stoppedSince: Date?
    private var lastTime: Date?

    /// Straight-line distance to the nearer of the route end and the destination pin.
    static func distanceToDestination(from coordinate: CLLocationCoordinate2D, routeEnd: CLLocationCoordinate2D, pin: CLLocationCoordinate2D?) -> Double {
        let toEnd = RouteGeometry.haversineDistance(from: coordinate, to: routeEnd)
        guard let pin else { return toEnd }
        return min(toEnd, RouteGeometry.haversineDistance(from: coordinate, to: pin))
    }

    static func inFinalZone(along: Double, totalDistance: Double) -> Bool {
        totalDistance > 0 && along >= totalDistance - zoneMeters
    }

    mutating func hasArrived(_ input: Input) -> Bool {
        let elapsed = lastTime.map { max(0, input.time.timeIntervalSince($0)) } ?? 0
        lastTime = input.time
        guard Self.inFinalZone(along: input.along, totalDistance: input.totalDistance) else {
            closestApproach = .greatestFiniteMagnitude
            stoppedSince = nil
            return false
        }
        let toEnd = RouteGeometry.haversineDistance(from: input.coordinate, to: input.routeEnd)
        let toPin = input.pin.map { RouteGeometry.haversineDistance(from: input.coordinate, to: $0) }
        let nearest = min(toEnd, toPin ?? .greatestFiniteMagnitude)
        let atEnd = input.along >= input.totalDistance - 5

        if let speed = input.speed {
            stoppedSince = speed < Self.stoppedSpeed ? stoppedSince ?? input.time : nil
        } else {
            // Neither stopped nor moving as far as anyone can tell: the wait pauses.
            stoppedSince = stoppedSince?.addingTimeInterval(elapsed)
        }
        let stoppedFor = stoppedSince.map { input.time.timeIntervalSince($0) } ?? 0

        let passed = closestApproach < 50 && nearest >= closestApproach + 15 && atEnd
        closestApproach = min(closestApproach, nearest)

        guard !input.maneuverAhead else { return false }

        if toEnd < Self.reachMeters && input.along >= input.totalDistance - 30 { return true }
        if let toPin, toPin < Self.reachMeters { return true }
        if passed { return true }
        if stoppedFor >= Self.parkedSeconds - 0.05, nearest <= Self.parkedRadiusMeters, input.offLine > 30 || atEnd {
            isByStopping = true
        }
        if stoppedFor >= Self.longStopSeconds { isByStopping = true }
        return isByStopping
    }
}

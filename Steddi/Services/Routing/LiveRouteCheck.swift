import Foundation
import CoreLocation

/// Checks a reroute found on the phone against live-traffic routes once there is signal. One
/// reroute gets one answer, keep or switch, so the route never flips back and forth.
struct LiveRouteCheck: Sendable {

    /// A route from the car to the destination.
    struct Option: Sendable {
        let polyline: [CLLocationCoordinate2D]
        let seconds: TimeInterval
        var beginsWithUTurn = false
    }

    struct Car: Sendable {
        let coordinate: CLLocationCoordinate2D
        let courseDegrees: Double?
        let speedMPS: Double
    }

    enum Verdict: Sendable, Equatable {
        case checkAgain(after: TimeInterval)
        case keep
        case switchTo(Int)
    }

    static let retrySeconds: [TimeInterval] = [10, 20, 40, 60]
    static let confirmSeconds: TimeInterval = 15
    static let minimumSavingSeconds: TimeInterval = 90
    static let minimumSavingShare: Double = 0.15
    static let recentSwitchWindow: TimeInterval = 600

    private static let sameRoadMeters: Double = 35
    private static let reactionSeconds: Double = 6
    private static let maxChecksWithoutMatch = 3
    /// Live routes this much slower than an unobstructed drive, none of them using it, mean it is blocked.
    private static let blockedRatio: Double = 1.5
    private static let blockedMargin: TimeInterval = 120

    private(set) var isSettled = true
    private var switchTimes: [Date] = []
    private var emptyChecks = 0
    private var checksWithoutMatch = 0
    private var switchesAgreed = 0

    /// Call when a reroute found on the phone starts being driven.
    mutating func begin() {
        isSettled = false
        emptyChecks = 0
        checksWithoutMatch = 0
        switchesAgreed = 0
    }

    /// - Parameters:
    ///   - current: What is left of the route being driven. Its time assumes no traffic.
    ///   - live: Live-traffic routes from the car to the destination; empty without signal.
    mutating func evaluate(current: Option, live: [Option], car: Car, now: Date) -> Verdict {
        guard !isSettled else { return .keep }
        guard !live.isEmpty else {
            let wait = Self.retrySeconds[min(emptyChecks, Self.retrySeconds.count - 1)]
            emptyChecks += 1
            switchesAgreed = 0
            return .checkAgain(after: wait)
        }
        emptyChecks = 0

        let sameWay = live.filter { Self.follows($0.polyline, current.polyline) }.map(\.seconds).min()
        let others = live.indices.filter { !Self.follows(live[$0].polyline, current.polyline) }
        let best = others
            .filter { Self.isDrivable(live[$0], insteadOf: current, car: car) }
            .min { live[$0].seconds < live[$1].seconds }

        let seconds = sameWay ?? current.seconds
        var isBetter = false
        var isDecisive = false
        if let best {
            let recent = switchTimes.filter { now.timeIntervalSince($0) < Self.recentSwitchWindow }.count
            let needed = max(Self.minimumSavingSeconds, seconds * Self.minimumSavingShare) * pow(2, Double(min(recent, 3)))
            let saving = seconds - live[best].seconds
            let looksBlocked = sameWay == nil
                && live[best].seconds > current.seconds * Self.blockedRatio + Self.blockedMargin
            isBetter = saving >= needed || looksBlocked
            isDecisive = saving >= 2 * needed
        }

        if isBetter, let best {
            switchesAgreed += 1
            if isDecisive || switchesAgreed >= 2 {
                isSettled = true
                switchTimes = switchTimes.filter { now.timeIntervalSince($0) < Self.recentSwitchWindow } + [now]
                return .switchTo(best)
            }
            return .checkAgain(after: Self.confirmSeconds)
        }

        switchesAgreed = 0
        checksWithoutMatch += 1
        if sameWay != nil || checksWithoutMatch >= Self.maxChecksWithoutMatch {
            isSettled = true
            return .keep
        }
        return .checkAgain(after: Self.confirmSeconds)
    }

    // MARK: - Geometry

    /// True when nearly all of `route` runs along `line`.
    private static func follows(_ line: [CLLocationCoordinate2D], _ route: [CLLocationCoordinate2D]) -> Bool {
        let samples = sampled(route, count: 60)
        guard !samples.isEmpty, line.count >= 2 else { return false }
        let near = samples.filter { RouteGeometry.distance(from: $0, toPolyline: line) <= sameRoadMeters }.count
        return Double(near) >= 0.95 * Double(samples.count)
    }

    private static func isDrivable(_ option: Option, insteadOf current: Option, car: Car) -> Bool {
        !option.beginsWithUTurn && isDrivable(option.polyline, insteadOf: current.polyline, car: car)
    }

    /// The car is on it, facing along it, and any split from the current route is still far enough ahead.
    static func isDrivable(
        _ line: [CLLocationCoordinate2D], insteadOf current: [CLLocationCoordinate2D], car: Car
    ) -> Bool {
        guard let position = place(of: car, on: line) else { return false }
        guard let ahead = RouteGeometry.coordinate(
            atDistance: position + car.speedMPS * reactionSeconds, polyline: line,
            cumulative: RouteGeometry.cumulativeDistances(line)
        ) else { return false }
        return RouteGeometry.distance(from: ahead, toPolyline: current) <= sameRoadMeters
    }

    /// The car's distance along a line it is on and facing along, else nil.
    static func place(of car: Car, on line: [CLLocationCoordinate2D]) -> Double? {
        guard line.count >= 2,
              RouteGeometry.distance(from: car.coordinate, toPolyline: line) <= sameRoadMeters else { return nil }
        let cumulative = RouteGeometry.cumulativeDistances(line)
        let position = RouteGeometry.alongDistance(of: car.coordinate, polyline: line, cumulative: cumulative)
        if car.speedMPS >= 3, let course = car.courseDegrees,
           let bearing = RouteGeometry.bearing(atDistance: position, polyline: line, cumulative: cumulative) {
            let turn = abs((bearing - course).truncatingRemainder(dividingBy: 360))
            guard min(turn, 360 - turn) <= 60 else { return nil }
        }
        return position
    }

    private static func sampled(_ line: [CLLocationCoordinate2D], count: Int) -> [CLLocationCoordinate2D] {
        let cumulative = RouteGeometry.cumulativeDistances(line)
        guard let total = cumulative.last, total > 0 else { return line }
        return (0..<count).compactMap {
            RouteGeometry.coordinate(
                atDistance: total * (Double($0) + 0.5) / Double(count), polyline: line, cumulative: cumulative
            )
        }
    }
}

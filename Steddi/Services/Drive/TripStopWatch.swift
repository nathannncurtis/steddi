import CoreLocation
import Foundation

/// A stop on a trip that goes on by itself: tells a driver who is still there from one who has left.
struct TripStopWatch {
    /// Faster than this, nobody is stopping.
    static let passSpeed = 11.176
    static let onRoadSpeed = 6.7056
    static let onRoadSeconds: TimeInterval = 3
    static let leaveMeters = 152.4
    /// A stop can be counted at a light one street short of it, so getting closer is not leaving.
    static let awayMeters = 20.0
    /// On foot the stop is never left, so the car must have rolled this recently.
    static let rolledSeconds: TimeInterval = 60
    /// The arrival stays on screen this long for a driver who keeps rolling through the lot.
    static let arrivalSeconds: TimeInterval = 60
    static let restSeconds: TimeInterval = 3 * 60
    static let pauseSeconds: TimeInterval = 4 * 60 * 60
    /// Farther than this from a stop that was passed, the driver is not coming back to it.
    static let forgetMeters = 1_609.0

    let place: CLLocationCoordinate2D
    let notice: TripArrivalNotice
    private let arrivedFrom: CLLocationCoordinate2D
    private(set) var since: Date
    private(set) var hasLeft: Bool
    /// Passed at speed, so the next leg took over before anyone stopped.
    let wasPassed: Bool
    private(set) var meters = 0.0
    private(set) var lastRolledAt: Date?
    private var nearest = Double.greatestFiniteMagnitude
    private var hasSlowed: Bool
    private var onRoadSince: Date?
    private var lastFixAt: Date?

    init(
        place: CLLocationCoordinate2D, position: CLLocationCoordinate2D, notice: TripArrivalNotice,
        speed: Double, now: Date
    ) {
        self.place = place
        arrivedFrom = position
        self.notice = notice
        since = now
        wasPassed = speed > Self.passSpeed
        hasLeft = wasPassed
        hasSlowed = speed < Self.onRoadSpeed
    }

    mutating func note(_ fix: CLLocation, lastRolledAt rolled: Date?) {
        if let change = ClockChange.seconds(from: lastFixAt, to: fix.timestamp) {
            since = since.addingTimeInterval(change)
            lastRolledAt = lastRolledAt?.addingTimeInterval(change)
            onRoadSince = onRoadSince?.addingTimeInterval(change)
        }
        lastFixAt = fix.timestamp
        if let rolled { lastRolledAt = rolled }
        if fix.horizontalAccuracy >= 0, fix.horizontalAccuracy <= FixGate.weakAccuracyMeters {
            meters = RouteGeometry.haversineDistance(from: fix.coordinate, to: place)
            nearest = min(nearest, meters)
        }
        if fix.speed >= Self.onRoadSpeed {
            if hasSlowed { onRoadSince = onRoadSince ?? fix.timestamp }
        } else if fix.speed >= 0 {
            hasSlowed = true
            onRoadSince = nil
        }
        let isOnRoad = onRoadSince.map { fix.timestamp.timeIntervalSince($0) >= Self.onRoadSeconds - 0.05 } ?? false
        let hasRolled = lastRolledAt.map { fix.timestamp.timeIntervalSince($0) <= Self.rolledSeconds } ?? false
        let isAway = meters > Self.leaveMeters
            && RouteGeometry.haversineDistance(from: fix.coordinate, to: arrivedFrom) > Self.leaveMeters
        if isOnRoad && meters > nearest + Self.awayMeters || isAway && hasRolled { hasLeft = true }
    }

    /// The driver turned around for it after all.
    mutating func comeBack(at now: Date) {
        since = now
        hasLeft = false
        hasSlowed = true
        onRoadSince = nil
    }

    func restingSeconds(at now: Date) -> TimeInterval {
        now.timeIntervalSince(max(since, lastRolledAt ?? .distantPast))
    }
}

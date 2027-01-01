import Foundation
import CoreLocation

/// Tells a parked car from one that only waits. The phone, the car and the voice all go by it.
/// "Not driving" allows for walking and creeping; "standing" is a car that does not move at all.
/// Stopped is standing for a few seconds near the door, and parked is standing for a minute there.
struct ParkingWatch {

    enum Verdict: Equatable {
        case driving
        /// Parked at the destination, though no arrival was seen.
        case arrived
        /// Parked somewhere else, and nobody ended the drive.
        case notFinished
    }

    static let drivingSpeed = 5.0
    static let drivingSeconds: TimeInterval = 3
    static let rollingSpeed = 2.5
    static let rollingSeconds: TimeInterval = 5
    /// Longer than this without a speed, and the run before it says nothing about now.
    static let speedGapSeconds: TimeInterval = 30

    static let standingSpeed = ArrivalDetector.stoppedSpeed
    static let stoppedSeconds = ArrivalDetector.parkedSeconds
    static let stoppedMeters = ArrivalDetector.parkedRadiusMeters
    /// As far as a driver stops from the entrance of a place they have found.
    static let atDoorMeters = 76.0
    /// Long enough to outlast most red lights.
    static let parkedSeconds: TimeInterval = 60

    static let carLeftMeters = 500.0
    static let carLeftSpeed = 3.13
    static let carLeftSeconds: TimeInterval = 70

    static let signalLostMeters = 244.0
    static let signalLostSpeed = 8.0
    static let signalLostSeconds: TimeInterval = 90

    static let nearDoorMeters = 400.0
    static let nearPlaceMeters = 150.0
    static let awayMeters = 400.0
    static let parkedNearbySeconds: TimeInterval = 10 * 60
    static let parkedAnywhereSeconds: TimeInterval = 90 * 60

    /// The end of the route and the destination itself.
    var doors: [CLLocationCoordinate2D]
    /// Home and the ends of every commute.
    let places: [CLLocationCoordinate2D]

    private(set) var isCarConnected: Bool
    /// When the car last rolled faster than a walk. The drive is over from then on.
    private(set) var lastRolledAt: Date?
    /// Set once the car has driven since the watch began, or since `forgetDriving()`.
    private(set) var lastDroveAt: Date?

    private(set) var position: CLLocationCoordinate2D?
    private var standingSince: Date?
    private var start: CLLocationCoordinate2D?
    private var clockStart: Date
    private var lastGoodAt: Date?
    private var lastGoodSpeed = 0.0
    private var lastSpeed = 0.0
    private var lastSpeedAt: Date?
    private var lastFixAt: Date?
    private var rollingSince: Date?
    private var drivingSince: Date?
    private var hasBeenAway = false
    private var carLeftNearDoorAt: Date?

    init(
        doors: [CLLocationCoordinate2D], places: [CLLocationCoordinate2D], start: CLLocationCoordinate2D?,
        isCarConnected: Bool, now: Date
    ) {
        self.doors = doors
        self.places = places
        self.start = start
        self.isCarConnected = isCarConnected
        clockStart = now
    }

    private mutating func noteClock(_ time: Date) {
        if let change = ClockChange.seconds(from: lastFixAt, to: time) {
            clockStart = clockStart.addingTimeInterval(change)
            lastRolledAt = lastRolledAt?.addingTimeInterval(change)
            lastDroveAt = lastDroveAt?.addingTimeInterval(change)
            standingSince = standingSince?.addingTimeInterval(change)
            lastGoodAt = lastGoodAt?.addingTimeInterval(change)
            lastSpeedAt = lastSpeedAt?.addingTimeInterval(change)
            rollingSince = rollingSince?.addingTimeInterval(change)
            drivingSince = drivingSince?.addingTimeInterval(change)
            carLeftNearDoorAt = carLeftNearDoorAt?.addingTimeInterval(change)
        }
        lastFixAt = time
    }

    mutating func note(_ fix: CLLocation) {
        noteClock(fix.timestamp)
        let isGood = fix.horizontalAccuracy >= 0 && fix.horizontalAccuracy <= FixGate.weakAccuracyMeters
        if isGood || position == nil { position = fix.coordinate }
        if isGood {
            lastGoodAt = fix.timestamp
            if start == nil { start = fix.coordinate }
            if let start, RouteGeometry.haversineDistance(from: start, to: fix.coordinate) > Self.awayMeters {
                hasBeenAway = true
            }
        }
        guard fix.speed >= 0 else { return }
        if isGood { lastGoodSpeed = fix.speed }
        if let lastSpeedAt, fix.timestamp.timeIntervalSince(lastSpeedAt) > Self.speedGapSeconds {
            rollingSince = nil
            drivingSince = nil
        }
        standingSince = fix.speed < Self.standingSpeed ? standingSince ?? fix.timestamp : nil
        lastSpeed = fix.speed
        lastSpeedAt = fix.timestamp

        rollingSince = fix.speed >= Self.rollingSpeed ? rollingSince ?? fix.timestamp : nil
        if let rollingSince, fix.timestamp.timeIntervalSince(rollingSince) >= Self.rollingSeconds - 0.05 {
            lastRolledAt = fix.timestamp
        }
        drivingSince = fix.speed >= Self.drivingSpeed ? drivingSince ?? fix.timestamp : nil
        if let drivingSince, fix.timestamp.timeIntervalSince(drivingSince) >= Self.drivingSeconds - 0.05 {
            lastDroveAt = fix.timestamp
            carLeftNearDoorAt = nil
        }
    }

    /// - Returns: true when the car was switched off at the destination, as far as anyone can tell.
    mutating func carLeft(at now: Date) -> Bool {
        isCarConnected = false
        clockStart = max(clockStart, now)
        guard let position, lastRolledAt != nil, distanceToDoor(from: position) <= Self.carLeftMeters,
              lastSpeed < Self.carLeftSpeed else { return false }
        carLeftNearDoorAt = now
        forgetDriving()
        return true
    }

    mutating func carCame() {
        isCarConnected = true
        carLeftNearDoorAt = nil
    }

    /// From here on only new driving counts.
    mutating func forgetDriving() {
        lastDroveAt = nil
        drivingSince = nil
    }

    /// Nil before the first position.
    var metersToDoor: Double? { position.map(distanceToDoor(from:)) }

    /// How long the car has not moved at all. Zero while it moves.
    func standingSeconds(at now: Date) -> TimeInterval {
        standingSince.map { now.timeIntervalSince($0) } ?? 0
    }

    /// How long the car has not been driven, with no car screen to say that someone is in it.
    func parkedSeconds(at now: Date) -> TimeInterval {
        guard !isCarConnected else { return 0 }
        return now.timeIntervalSince(max(clockStart, lastRolledAt ?? .distantPast))
    }

    func verdict(at now: Date, isPhoneLocked: Bool, isInTunnel: Bool) -> Verdict {
        guard let position else { return .driving }
        let toDoor = distanceToDoor(from: position)

        if let carLeftNearDoorAt, isPhoneLocked, now.timeIntervalSince(carLeftNearDoorAt) >= Self.carLeftSeconds {
            return .arrived
        }
        if let lastGoodAt, lastRolledAt != nil, !isInTunnel, toDoor <= Self.signalLostMeters,
           lastGoodSpeed < Self.signalLostSpeed, lastDroveAt.map({ $0 <= lastGoodAt }) ?? true,
           now.timeIntervalSince(lastGoodAt) >= Self.signalLostSeconds {
            return .arrived
        }

        let parked = parkedSeconds(at: now)
        if parked >= Self.parkedNearbySeconds {
            if lastRolledAt != nil, toDoor <= Self.nearDoorMeters { return .arrived }
            let nearby = places + [start].compactMap { $0 }
            if hasBeenAway, nearby.contains(where: {
                RouteGeometry.haversineDistance(from: position, to: $0) <= Self.nearPlaceMeters
            }) { return .notFinished }
        }
        return parked >= Self.parkedAnywhereSeconds ? .notFinished : .driving
    }

    private func distanceToDoor(from position: CLLocationCoordinate2D) -> Double {
        doors.map { RouteGeometry.haversineDistance(from: position, to: $0) }.min() ?? .greatestFiniteMagnitude
    }
}

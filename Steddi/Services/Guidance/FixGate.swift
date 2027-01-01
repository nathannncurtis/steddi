import Foundation
import CoreLocation

/// Decides whether a GPS fix may drive guidance.
struct FixGate {

    enum Reason: Equatable {
        case invalidAccuracy
        case invalidCoordinate
        /// Same or older timestamp than the last accepted fix.
        case notNewer
        /// Delivered long after it was taken, measured against the previous fix.
        case stale
    }

    enum Verdict: Equatable {
        case good
        /// Usable for coasting only: too imprecise to match, count off-route or advance guidance.
        case weak
        case rejected(Reason)
    }

    static let weakAccuracyMeters = 50.0
    static let staleSeconds = 10.0

    private var lastTimestamp: Date?
    private var lastReceivedAt: Date?

    mutating func reset() {
        lastTimestamp = nil
        lastReceivedAt = nil
    }

    mutating func evaluate(_ fix: CLLocation, receivedAt now: Date) -> Verdict {
        guard fix.horizontalAccuracy >= 0 else { return .rejected(.invalidAccuracy) }
        guard CLLocationCoordinate2DIsValid(fix.coordinate) else { return .rejected(.invalidCoordinate) }
        // After the phone's clock is set back, the last times would reject every fix until it catches up.
        if let lastTimestamp, let lastReceivedAt, now >= lastReceivedAt {
            guard fix.timestamp > lastTimestamp else { return .rejected(.notNewer) }
            let lag = now.timeIntervalSince(lastReceivedAt) - fix.timestamp.timeIntervalSince(lastTimestamp)
            guard lag <= Self.staleSeconds else { return .rejected(.stale) }
        }
        lastTimestamp = fix.timestamp
        lastReceivedAt = now
        return fix.horizontalAccuracy > Self.weakAccuracyMeters ? .weak : .good
    }
}

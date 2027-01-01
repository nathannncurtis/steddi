import Foundation
import CoreLocation

/// The place a drive was headed for, as the driver knows it.
struct DrivePlace: Codable, Equatable {
    let name: String
    var latitude: Double?
    var longitude: Double?

    var coordinate: CLLocationCoordinate2D? {
        guard let latitude, let longitude else { return nil }
        return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

/// The times of a recorded drive: driving, slow or stopped, and standing at a stop.
struct DriveMeasure: Equatable {
    /// 10 mph. Slower than this is red on the drive's map and counts as slow or stopped.
    static let slowSpeed = 4.47
    static let slowStartSeconds = 10.0
    static let slowEndSeconds = 15.0
    /// Gaps between samples longer than this are signal loss, not traffic.
    static let maxSampleGapSeconds = 30.0
    /// Standing this long in one spot is an errand; lights and jams are shorter.
    static let stopSeconds = 300.0
    static let stopRadius = 60.0
    /// A drive that never got this far from its start and never arrived did not happen.
    static let startedMeters = 400.0

    private(set) var drivingSeconds = 0.0
    private(set) var slowSeconds = 0.0
    private(set) var stoppedSeconds = 0.0
    private(set) var end: Date?

    /// Without an arrival, the drive ended the last time the car really moved.
    init(points: [GPSPoint], arrived: Bool) {
        guard let start = points.first else { return }
        let gotAway = points.contains {
            RouteGeometry.haversineDistance(from: start.coordinate, to: $0.coordinate) >= Self.startedMeters
        }
        guard arrived || gotAway else { return }
        let kept = arrived ? points : Self.upToLastMove(points)
        guard let first = kept.first?.timestamp, let last = kept.last?.timestamp else { return }
        let stops = Self.stops(in: kept)
        end = last
        stoppedSeconds = stops.reduce(0) { $0 + $1.upperBound.timeIntervalSince($1.lowerBound) }
        drivingSeconds = max(0, last.timeIntervalSince(first) - stoppedSeconds)
        slowSeconds = Self.slowStretches(in: kept).reduce(0) { sum, stretch in
            let standing = stops.reduce(0.0) { $0 + Self.overlap(stretch, $1) }
            return sum + max(0, stretch.upperBound.timeIntervalSince(stretch.lowerBound) - standing)
        }
    }

    static func upToLastMove(_ points: [GPSPoint]) -> [GPSPoint] {
        guard let last = points.lastIndex(where: { isPlausible($0.speed) && $0.speed >= slowSpeed }) else { return points }
        return Array(points[...last])
    }

    static func isPlausible(_ speed: Double) -> Bool {
        speed >= 0 && speed <= DriveRecord.maxPlausibleSpeedMps
    }

    static func stops(in points: [GPSPoint]) -> [ClosedRange<Date>] {
        var stops: [ClosedRange<Date>] = []
        var i = 0
        while i < points.count - 1 {
            var end = i
            while end + 1 < points.count,
                  RouteGeometry.haversineDistance(from: points[i].coordinate, to: points[end + 1].coordinate) <= stopRadius {
                end += 1
            }
            if points[end].timestamp.timeIntervalSince(points[i].timestamp) >= stopSeconds {
                stops.append(points[i].timestamp...points[end].timestamp)
                i = end
            } else {
                i += 1
            }
        }
        return stops
    }

    /// A stretch starts once the car has been slow for ten seconds and ends once it has been faster for
    /// fifteen, so a single gap in a jam does not split it.
    static func slowStretches(in points: [GPSPoint]) -> [ClosedRange<Date>] {
        let samples = points.filter { isPlausible($0.speed) }
        var stretches: [ClosedRange<Date>] = []
        var slowSince: Date?
        var fastSince: Date?

        func close(at end: Date) {
            if let start = slowSince, end.timeIntervalSince(start) >= slowStartSeconds { stretches.append(start...end) }
            slowSince = nil
            fastSince = nil
        }

        for (index, sample) in samples.enumerated() {
            let time = sample.timestamp
            if sample.speed < slowSpeed {
                slowSince = slowSince ?? time
                fastSince = nil
            } else if let start = slowSince {
                let fast = fastSince ?? time
                fastSince = fast
                if fast.timeIntervalSince(start) < slowStartSeconds || time.timeIntervalSince(fast) >= slowEndSeconds {
                    close(at: fast)
                }
            }
            let next = index + 1 < samples.count ? samples[index + 1].timestamp : nil
            let gap = next?.timeIntervalSince(time) ?? .infinity
            if gap <= 0 || gap > maxSampleGapSeconds { close(at: fastSince ?? time) }
        }
        return stretches
    }

    /// Red lights are part of every drive, so only a long slow stretch is worth a red number.
    static func isHeavy(slow: Double, driving: Double) -> Bool {
        slow >= 600 || (slow >= 300 && slow >= driving / 5)
    }

    private static func overlap(_ a: ClosedRange<Date>, _ b: ClosedRange<Date>) -> Double {
        max(0, min(a.upperBound, b.upperBound).timeIntervalSince(max(a.lowerBound, b.lowerBound)))
    }
}

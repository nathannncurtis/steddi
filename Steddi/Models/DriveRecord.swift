import Foundation
import SwiftData
import CoreLocation

@Model
final class DriveRecord {
    var id: UUID
    var startedAt: Date
    var endedAt: Date?
    var rawGPSPoints: [GPSPoint]     // Raw recorded trace
    var matchedPolyline: String?     // Encoded polyline after Map Matching
    /// Nullify: drives outlive a deleted commute.
    @Relationship(deleteRule: .nullify, inverse: \Commute.driveRecords)
    var associatedCommute: Commute?
    var wasConverted: Bool           // Whether this was saved as a Route

    // MARK: - Computed-on-Write Summary Fields
    // Optional: records from older versions have none and are backfilled.

    /// Seconds spent stopped or crawling (< 2 m/s) during the drive.
    var trafficDurationSeconds: Double?
    /// Total drive duration in seconds (endedAt - startedAt).
    var totalDurationSeconds: Double?
    /// Peak recorded speed in m/s, outliers (> 67 m/s / 150 mph) excluded.
    var maxSpeedMps: Double?
    /// Mean of valid speed samples in m/s.
    var averageSpeedMps: Double?

    // MARK: - Outcome

    /// The saved route driven from start to end, or nil when routes were switched or none was used.
    var routeID: UUID?
    var directionRaw: String?
    /// True when the drive went all the way to its destination.
    var completed: Bool?
    /// Drive time with traffic but without long stops such as an errand.
    var movingDurationSeconds: Double?
    var endLatitude: Double?
    var endLongitude: Double?

    var direction: CommuteDirection? { directionRaw.flatMap(CommuteDirection.init(rawValue:)) }

    init(startedAt: Date = Date()) {
        self.id = UUID()
        self.startedAt = startedAt
        self.rawGPSPoints = []
        self.wasConverted = false
    }

    /// Whether the cached summary fields have been computed.
    var hasSummary: Bool { totalDurationSeconds != nil }

    /// Speed below which a sample counts as "in traffic" (stopped/crawling).
    static let trafficSpeedThresholdMps: Double = 2.0
    /// Speeds above 150 mph are GPS glitches, not driving.
    static let maxPlausibleSpeedMps: Double = 67.0
    /// Gaps between samples longer than this are signal loss, not traffic.
    static let maxSampleGapSeconds: Double = 30.0

    /// Computes the cached summary fields from the raw trace. Set `endedAt` first; safe to run again.
    func finalizeSummary() {
        guard let endedAt else { return }
        // `startedAt` may have been set only when the drive was saved, so the trace has the true span.
        let traceSpan: Double = {
            guard let first = rawGPSPoints.first?.timestamp,
                  let last = rawGPSPoints.last?.timestamp else { return 0 }
            return max(0, last.timeIntervalSince(first))
        }()
        totalDurationSeconds = max(traceSpan, max(0, endedAt.timeIntervalSince(startedAt)))

        var trafficSeconds = 0.0
        var speedSum = 0.0
        var speedCount = 0
        var maxSpeed = 0.0

        for (index, point) in rawGPSPoints.enumerated() {
            let speed = point.speed
            guard speed >= 0, speed <= Self.maxPlausibleSpeedMps else { continue }
            speedSum += speed
            speedCount += 1
            maxSpeed = max(maxSpeed, speed)

            // Capped so GPS dropouts do not count as traffic.
            if speed < Self.trafficSpeedThresholdMps, index + 1 < rawGPSPoints.count {
                let dt = rawGPSPoints[index + 1].timestamp.timeIntervalSince(point.timestamp)
                if dt > 0, dt <= Self.maxSampleGapSeconds {
                    trafficSeconds += dt
                }
            }
        }

        trafficDurationSeconds = trafficSeconds
        maxSpeedMps = speedCount > 0 ? maxSpeed : nil
        averageSpeedMps = speedCount > 0 ? speedSum / Double(speedCount) : nil
    }
}

extension DriveRecord {
    /// Standing this long in one spot is an errand; lights and jams are shorter.
    static let stopSeconds: Double = 300
    static let stopRadius: Double = 60

    /// Fills the outcome fields. Call once the trace is set, before saving.
    func recordOutcome(commute: Commute?, direction: CommuteDirection?, routeID: UUID?, arrived: Bool) {
        let target = direction.flatMap { commute?.targetPlace(for: $0) }?.coordinate
        let drive = CommuteRouteCheck.trimmed(rawGPSPoints, target: target)
        self.routeID = routeID
        directionRaw = direction?.rawValue
        endLatitude = rawGPSPoints.last?.latitude
        endLongitude = rawGPSPoints.last?.longitude
        movingDurationSeconds = Self.movingDuration(of: drive)
        if let commute, let direction, !commute.needsPlace {
            completed = CommuteRouteCheck.verdict(points: drive, commute: commute, direction: direction) == .complete
        } else {
            completed = arrived
        }
    }

    static func movingDuration(of points: [GPSPoint]) -> Double {
        guard let first = points.first, let last = points.last else { return 0 }
        var stopped = 0.0
        var i = 0
        while i < points.count - 1 {
            var end = i
            while end + 1 < points.count,
                  RouteGeometry.haversineDistance(from: points[i].coordinate, to: points[end + 1].coordinate) <= stopRadius {
                end += 1
            }
            let seconds = points[end].timestamp.timeIntervalSince(points[i].timestamp)
            if seconds >= stopSeconds {
                stopped += seconds
                i = end
            } else {
                i += 1
            }
        }
        return max(0, last.timestamp.timeIntervalSince(first.timestamp) - stopped)
    }
}

/// Codable, stored inside DriveRecord: a model per fix would mean thousands of objects per drive.
struct GPSPoint: Codable, Hashable {
    let latitude: Double
    let longitude: Double
    let altitude: Double
    let horizontalAccuracy: Double
    let timestamp: Date
    let speed: Double // m/s, -1 if unavailable

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    init(from location: CLLocation) {
        self.latitude = location.coordinate.latitude
        self.longitude = location.coordinate.longitude
        self.altitude = location.altitude
        self.horizontalAccuracy = location.horizontalAccuracy
        self.timestamp = location.timestamp
        self.speed = location.speed
    }

    init(
        latitude: Double,
        longitude: Double,
        altitude: Double,
        horizontalAccuracy: Double,
        timestamp: Date,
        speed: Double
    ) {
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.horizontalAccuracy = horizontalAccuracy
        self.timestamp = timestamp
        self.speed = speed
    }
}

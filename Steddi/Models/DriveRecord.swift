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

    /// Seconds spent slow or stopped while driving.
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
    /// Where it went, kept by name so the history can still say it once the commute is gone.
    var placeName: String?
    /// True when it ended well short of that place.
    var endedEarly: Bool?
    /// The rules the numbers were worked out with.
    var summaryVersion: Int?

    var direction: CommuteDirection? { directionRaw.flatMap(CommuteDirection.init(rawValue:)) }

    init(startedAt: Date = Date()) {
        self.id = UUID()
        self.startedAt = startedAt
        self.rawGPSPoints = []
        self.wasConverted = false
    }

    /// Whether the cached summary fields have been computed.
    var hasSummary: Bool { totalDurationSeconds != nil }

    /// Speeds above 150 mph are GPS glitches, not driving.
    static let maxPlausibleSpeedMps: Double = 67.0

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

        var speedSum = 0.0
        var speedCount = 0
        var maxSpeed = 0.0

        for speed in rawGPSPoints.map(\.speed) where DriveMeasure.isPlausible(speed) {
            speedSum += speed
            speedCount += 1
            maxSpeed = max(maxSpeed, speed)
        }

        trafficDurationSeconds = DriveMeasure.slowStretches(in: rawGPSPoints)
            .reduce(0) { $0 + $1.upperBound.timeIntervalSince($1.lowerBound) }
        maxSpeedMps = speedCount > 0 ? maxSpeed : nil
        averageSpeedMps = speedCount > 0 ? speedSum / Double(speedCount) : nil
    }
}

extension DriveRecord {
    static let currentSummaryVersion = 1

    /// Fills the outcome fields. Call once the trace is set, before saving.
    func recordOutcome(
        commute: Commute?, direction: CommuteDirection?, routeID: UUID?, arrived: Bool, place: DrivePlace? = nil
    ) {
        let end = direction.flatMap { commute?.targetPlace(for: $0) }
        let drive = CommuteRouteCheck.trimmed(rawGPSPoints, target: end?.coordinate)
        self.routeID = routeID
        directionRaw = direction?.rawValue
        endLatitude = rawGPSPoints.last?.latitude
        endLongitude = rawGPSPoints.last?.longitude
        let isComplete: Bool
        if let commute, let direction, !commute.needsPlace {
            isComplete = CommuteRouteCheck.verdict(points: drive, commute: commute, direction: direction) == .complete
        } else {
            isComplete = arrived
        }
        completed = isComplete

        let reachedEnd = arrived || isComplete
        let measure = DriveMeasure(points: drive, arrived: reachedEnd)
        movingDurationSeconds = measure.drivingSeconds
        trafficDurationSeconds = measure.slowSeconds
        if let end = measure.end { endedAt = end }

        let name = end?.name ?? place?.name ?? ""
        placeName = name.isEmpty ? nil : name
        if reachedEnd {
            endedEarly = false
        } else if let target = end?.coordinate ?? place?.coordinate, let last = drive.last {
            endedEarly = RouteGeometry.haversineDistance(from: last.coordinate, to: target) > CommuteRouteCheck.endRadius
        } else {
            endedEarly = nil
        }
        summaryVersion = Self.currentSummaryVersion
    }

    static func movingDuration(of points: [GPSPoint]) -> Double {
        DriveMeasure(points: points, arrived: true).drivingSeconds
    }

    /// Time at the wheel, without stops. Drives saved with no recording only know their whole length.
    var drivingSeconds: Double { movingDurationSeconds ?? totalDurationSeconds ?? 0 }

    var title: String {
        guard let placeName else { return "Drive" }
        return endedEarly == true ? "Toward \(placeName)" : "To \(placeName)"
    }

    /// "Tue, Mar 3, 5:06 PM", with the year once it is not this one.
    func dateText(now: Date = Date(), calendar: Calendar = .current) -> String {
        let style = Date.FormatStyle.dateTime.weekday().month(.abbreviated).day().hour().minute()
        let isThisYear = calendar.component(.year, from: startedAt) == calendar.component(.year, from: now)
        return startedAt.formatted(isThisYear ? style : style.year())
    }

    var deletionRequest: DeletionRequest {
        let loss = "It no longer counts in your drive history."
        return DeletionRequest(
            id: id, title: "Delete the drive from \(dateText())?",
            message: wasConverted ? "\(loss) The route you saved from it stays." : loss
        )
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

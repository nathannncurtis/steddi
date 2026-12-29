import Foundation
import SwiftData
import CoreLocation

/// A no-go zone the router avoids. Rows saved before `geometryData` existed are circles
/// described by `latitude`, `longitude` and `radiusMeters`.
@Model
final class NoGoZone {
    var id: UUID
    var name: String?                // Optional label, e.g. "School zone on Main St"
    var latitude: Double
    var longitude: Double
    var radiusMeters: Double         // Legacy circular exclusion zone (also the .circle fallback)
    var isGlobal: Bool               // true = applies everywhere, false = route-specific
    var createdAt: Date

    var route: Route?                // nil if global

    /// JSON-encoded `ZoneGeometry`; nil on rows saved as a plain circle.
    var geometryData: Data?

    /// JSON-encoded `TimeWindow`. nil means the zone is always active.
    var timeWindowData: Data?

    /// Original circle center. nil when the zone is a corridor or polygon.
    var coordinate: CLLocationCoordinate2D? {
        if case .circle(let center, _) = geometry { return center }
        return nil
    }

    var geometry: ZoneGeometry {
        get {
            if let data = geometryData,
               let decoded = try? JSONDecoder().decode(ZoneGeometry.self, from: data) {
                return decoded
            }
            return .circle(
                center: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
                radiusMeters: radiusMeters
            )
        }
        set {
            geometryData = try? JSONEncoder().encode(newValue)
            switch newValue {
            case .circle(let center, let radius):
                latitude = center.latitude
                longitude = center.longitude
                radiusMeters = radius
            case .corridor(let encodedPolyline, _), .polygon(let encodedPolyline):
                if let first = PolylineEncoder.decode(encodedPolyline, precision: 6).first {
                    latitude = first.latitude
                    longitude = first.longitude
                }
            }
        }
    }

    /// Resolved time window, or nil when the zone is always active.
    var timeWindow: TimeWindow? {
        get {
            guard let data = timeWindowData else { return nil }
            return try? JSONDecoder().decode(TimeWindow.self, from: data)
        }
        set {
            timeWindowData = newValue.flatMap { try? JSONEncoder().encode($0) }
        }
    }

    /// Whether the zone is active at the given instant (always true with no
    /// time window).
    func isActive(now: Date = Date()) -> Bool {
        timeWindow?.isActive(now: now) ?? true
    }

    /// What a list row says about the zone: its shape and size, then its hours.
    var displayLabel: String {
        let unit = MeasurementUnit.current
        let shape: String
        switch geometry {
        case .circle(_, let radiusMeters):
            shape = "\(unit.formatNavDistance(meters: radiusMeters)) radius"
        case .corridor(let encodedPolyline, _):
            let line = PolylineEncoder.decode(encodedPolyline, precision: 6)
            let length = RouteGeometry.cumulativeDistances(line).last ?? 0
            shape = "\(unit.formatNavDistance(meters: length)) of road"
        case .polygon:
            shape = "Custom area"
        }
        return [shape, timeWindow?.summary].compactMap { $0 }.joined(separator: " · ")
    }

    var snapshot: ZoneSnapshot {
        ZoneSnapshot(id: id, name: name, geometry: geometry, timeWindow: timeWindow)
    }

    init(
        latitude: Double,
        longitude: Double,
        radiusMeters: Double = 200,
        name: String? = nil,
        isGlobal: Bool = true
    ) {
        self.id = UUID()
        self.name = name
        self.latitude = latitude
        self.longitude = longitude
        self.radiusMeters = radiusMeters
        self.isGlobal = isGlobal
        self.createdAt = Date()
    }

    init(
        geometry: ZoneGeometry,
        name: String? = nil,
        isGlobal: Bool = true,
        route: Route? = nil,
        timeWindow: TimeWindow? = nil
    ) {
        self.id = UUID()
        self.name = name
        self.isGlobal = isGlobal
        self.createdAt = Date()
        self.route = route

        switch geometry {
        case .circle(let center, let radius):
            self.latitude = center.latitude
            self.longitude = center.longitude
            self.radiusMeters = radius
        case .corridor(let encodedPolyline, _), .polygon(let encodedPolyline):
            let first = PolylineEncoder.decode(encodedPolyline, precision: 6).first
            self.latitude = first?.latitude ?? 0
            self.longitude = first?.longitude ?? 0
            self.radiusMeters = 0
        }

        self.geometryData = try? JSONEncoder().encode(geometry)
        self.timeWindowData = timeWindow.flatMap { try? JSONEncoder().encode($0) }
    }
}

/// A zone copied out of the store, safe to use off the main actor.
struct ZoneSnapshot: Sendable, Equatable, Identifiable {
    let id: UUID
    let name: String?
    let geometry: ZoneGeometry
    let timeWindow: TimeWindow?
}

// MARK: - Geometry

/// Unified no-go zone shape. Encoded into `NoGoZone.geometryData`.
enum ZoneGeometry: Codable, Equatable, Sendable {
    /// Circle: a center coordinate and a radius in meters.
    case circle(center: CLLocationCoordinate2D, radiusMeters: Double)

    /// Corridor: an encoded polyline (precision 6) with a buffer in meters on
    /// each side of the centerline. Used for road-traced and named-road zones.
    case corridor(encodedPolyline: String, bufferMeters: Double)

    /// Polygon: an encoded polyline (precision 6) that loops back to its start,
    /// describing an arbitrary closed area.
    case polygon(encodedPolyline: String)

    private enum Kind: String, Codable {
        case circle, corridor, polygon
    }

    private enum CodingKeys: String, CodingKey {
        case kind, latitude, longitude, radiusMeters, encodedPolyline, bufferMeters
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .circle(let center, let radiusMeters):
            try c.encode(Kind.circle, forKey: .kind)
            try c.encode(center.latitude, forKey: .latitude)
            try c.encode(center.longitude, forKey: .longitude)
            try c.encode(radiusMeters, forKey: .radiusMeters)
        case .corridor(let encodedPolyline, let bufferMeters):
            try c.encode(Kind.corridor, forKey: .kind)
            try c.encode(encodedPolyline, forKey: .encodedPolyline)
            try c.encode(bufferMeters, forKey: .bufferMeters)
        case .polygon(let encodedPolyline):
            try c.encode(Kind.polygon, forKey: .kind)
            try c.encode(encodedPolyline, forKey: .encodedPolyline)
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .circle:
            let lat = try c.decode(Double.self, forKey: .latitude)
            let lon = try c.decode(Double.self, forKey: .longitude)
            let radius = try c.decode(Double.self, forKey: .radiusMeters)
            self = .circle(
                center: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                radiusMeters: radius
            )
        case .corridor:
            let polyline = try c.decode(String.self, forKey: .encodedPolyline)
            let buffer = try c.decode(Double.self, forKey: .bufferMeters)
            self = .corridor(encodedPolyline: polyline, bufferMeters: buffer)
        case .polygon:
            let polyline = try c.decode(String.self, forKey: .encodedPolyline)
            self = .polygon(encodedPolyline: polyline)
        }
    }

    static func == (lhs: ZoneGeometry, rhs: ZoneGeometry) -> Bool {
        switch (lhs, rhs) {
        case let (.circle(c1, r1), .circle(c2, r2)):
            return c1.latitude == c2.latitude && c1.longitude == c2.longitude && r1 == r2
        case let (.corridor(p1, b1), .corridor(p2, b2)):
            return p1 == p2 && b1 == b2
        case let (.polygon(p1), .polygon(p2)):
            return p1 == p2
        default:
            return false
        }
    }
}

// MARK: - Time Window

/// Hours and days a zone applies, in the device's calendar.
struct TimeWindow: Codable, Equatable, Sendable {
    /// Active weekdays, using `Calendar` weekday numbering (Sun = 1 … Sat = 7).
    var daysOfWeek: Set<Int>
    /// Inclusive start hour, 0...23.
    var startHour: Int
    /// Exclusive end hour, 0...24. At or before `startHour` it falls on the next day,
    /// so equal hours last 24 hours.
    var endHour: Int

    init(daysOfWeek: Set<Int>, startHour: Int, endHour: Int) {
        self.daysOfWeek = daysOfWeek.filter { (1...7).contains($0) }
        self.startHour = min(max(startHour, 0), 24)
        self.endHour = min(max(endHour, 0), 24)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            daysOfWeek: try c.decode(Set<Int>.self, forKey: .daysOfWeek),
            startHour: try c.decode(Int.self, forKey: .startHour),
            endHour: try c.decode(Int.self, forKey: .endHour)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case daysOfWeek, startHour, endHour
    }

    /// Hours past midnight belong to the day the window started on.
    func isActive(now: Date, calendar: Calendar = .current) -> Bool {
        let hour = calendar.component(.hour, from: now)
        let day = calendar.component(.weekday, from: now)

        if startHour < endHour {
            return daysOfWeek.contains(day) && hour >= startHour && hour < endHour
        }
        if hour >= startHour { return daysOfWeek.contains(day) }
        if hour < endHour { return daysOfWeek.contains(day == 1 ? 7 : day - 1) }
        return false
    }

    /// "Weekdays, 7 AM to 6 PM"
    var summary: String {
        let hours = startHour == endHour
            ? "24 hours from \(Self.hourLabel(startHour))"
            : "\(Self.hourLabel(startHour)) to \(Self.hourLabel(endHour))"
        return "\(daysLabel), \(hours)"
    }

    private var daysLabel: String {
        if daysOfWeek.isEmpty { return "No days" }
        if daysOfWeek.count == 7 { return "Every day" }
        if daysOfWeek == [2, 3, 4, 5, 6] { return "Weekdays" }
        if daysOfWeek == [1, 7] { return "Weekends" }
        let names = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        return daysOfWeek.sorted().map { names[$0 - 1] }.joined(separator: " ")
    }

    /// Follows the phone's 24-Hour Time setting. On a 24-hour clock an end at midnight reads 24:00.
    static func hourLabel(_ hour: Int, locale: Locale = .autoupdatingCurrent) -> String {
        let clock = hour % 24
        switch locale.hourCycle {
        case .zeroToTwentyThree, .oneToTwentyFour:
            return String(format: "%02d:00", hour == 24 ? 24 : clock)
        default:
            return "\(clock % 12 == 0 ? 12 : clock % 12) \(clock < 12 ? "AM" : "PM")"
        }
    }
}

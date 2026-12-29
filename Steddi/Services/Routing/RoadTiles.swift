import Foundation
import CoreLocation

/// How much road detail to load, by distance from the trip. Freeways and arterials cover a wide
/// band so a bowed freeway is never missed; driveways load only at the two ends of the trip.
enum RoadTier: UInt8, CaseIterable, Sendable {
    case arterial = 0
    case connector = 1
    case local = 2
    case doorstep = 3

    var cellsPerDegree: Double {
        switch self {
        case .arterial: return 10
        case .connector: return 20
        case .local: return 50
        case .doorstep: return 100
        }
    }

    var filter: String {
        switch self {
        case .arterial: return #"["highway"~"^(motorway|trunk|primary)(_link)?$"]"#
        case .connector: return #"["highway"~"^(secondary|tertiary)(_link)?$"]"#
        case .local:
            return #"["highway"~"^(unclassified|residential|living_street|service)$"]"#
                + #"["service"!~"^(driveway|parking_aisle|drive-through|emergency_access)$"]"#
        case .doorstep: return #"["highway"="service"]["service"~"^(driveway|parking_aisle|drive-through)$"]"#
        }
    }
}

struct RoadTile: Hashable, Sendable, Codable {
    let tier: UInt8
    let row: Int
    let column: Int
}

enum RoadTiles {

    static let maxCorridorMeters: Double = 200_000
    private static let neighborhoodTripMeters: Double = 25_000
    private static let metersPerDegree: Double = 111_195

    private struct Reach {
        let needed: Double
        let fetched: Double
    }

    private static func reach(of tier: RoadTier, tripMeters: Double) -> Reach {
        switch tier {
        case .arterial:
            let band = min(10_000, max(4_000, tripMeters / 4))
            return Reach(needed: band, fetched: band + 2_000)
        case .connector: return Reach(needed: 1_500, fetched: 3_000)
        case .local: return Reach(needed: 1_500, fetched: 3_500)
        case .doorstep: return Reach(needed: 250, fetched: 600)
        }
    }

    /// Tiles a trip cannot do without, and the slightly larger set worth downloading so that
    /// moving a stop a few blocks needs nothing new. Nil when the trip is too long to hold.
    static func covering(
        stops: [CLLocationCoordinate2D],
        seeds: [[CLLocationCoordinate2D]]
    ) -> (needed: Set<RoadTile>, fetched: Set<RoadTile>)? {
        guard stops.count >= 2 else { return nil }
        let lines = ([stops] + seeds).filter { $0.count >= 2 }
        guard !lines.isEmpty, lines.allSatisfy({ $0.allSatisfy(GraphSpatialIndex.isIndexable) }) else { return nil }
        let tripMeters = lines.map(length).max() ?? 0
        guard tripMeters <= maxCorridorMeters else { return nil }

        let alongTrip = lines.flatMap { samples(along: $0, spacing: 1_000) }
        let localPoints = tripMeters <= neighborhoodTripMeters ? alongTrip : stops
        var needed = Set<RoadTile>()
        var fetched = Set<RoadTile>()
        for tier in RoadTier.allCases {
            let points: [CLLocationCoordinate2D]
            switch tier {
            case .arterial, .connector: points = alongTrip
            case .local: points = localPoints
            case .doorstep: points = [stops[0], stops[stops.count - 1]]
            }
            let radius = reach(of: tier, tripMeters: tripMeters)
            for point in points {
                insertTiles(around: point, meters: radius.needed, tier: tier, into: &needed)
                insertTiles(around: point, meters: radius.fetched, tier: tier, into: &fetched)
            }
        }
        return (needed, fetched)
    }

    private static func length(_ line: [CLLocationCoordinate2D]) -> Double {
        RouteGeometry.cumulativeDistances(line).last ?? 0
    }

    private static func samples(along line: [CLLocationCoordinate2D], spacing: Double) -> [CLLocationCoordinate2D] {
        var out = [line[0]]
        for (a, b) in zip(line, line.dropFirst()) {
            let pieces = max(1, Int((RouteGeometry.haversineDistance(from: a, to: b) / spacing).rounded(.up)))
            for piece in 1...pieces {
                let t = Double(piece) / Double(pieces)
                let point = RouteGeometry.interpolate(from: a, to: b, t: t)
                if piece == pieces || RouteGeometry.haversineDistance(from: out[out.count - 1], to: point) >= spacing / 2 {
                    out.append(point)
                }
            }
        }
        return out
    }

    private static func insertTiles(
        around point: CLLocationCoordinate2D,
        meters: Double,
        tier: RoadTier,
        into tiles: inout Set<RoadTile>
    ) {
        let latReach = meters / metersPerDegree
        let lonReach = latReach / max(0.1, cos(point.latitude * .pi / 180))
        let scale = tier.cellsPerDegree
        func cell(_ degrees: Double) -> Int { Int((degrees * scale).rounded(.down)) }
        for row in cell(point.latitude - latReach)...cell(point.latitude + latReach) {
            for column in cell(point.longitude - lonReach)...cell(point.longitude + lonReach) {
                tiles.insert(RoadTile(tier: tier.rawValue, row: row, column: column))
            }
        }
    }

    // MARK: - Query

    /// Ways, then their nodes with tags (signals, stop signs, gates), then turn restrictions.
    static func overpassQuery(for tiles: Set<RoadTile>) -> String {
        guard !tiles.isEmpty else { return "" }
        let clauses = RoadTier.allCases.flatMap { tier in
            boxes(tiles.filter { $0.tier == tier.rawValue }).map { box -> String in
                let scale = tier.cellsPerDegree
                let bounds = [
                    Double(box.rows.lowerBound) / scale, Double(box.columns.lowerBound) / scale,
                    Double(box.rows.upperBound + 1) / scale, Double(box.columns.upperBound + 1) / scale
                ]
                return "way\(tier.filter)(\(bounds.map { String(format: "%.2f", $0) }.joined(separator: ",")));"
            }
        }
        return "[out:json][timeout:60];(\(clauses.joined()))->.w;.w out body qt;node(w.w);out body qt;"
            + #"rel(bw.w)["type"="restriction"];out body qt;"#
    }

    private struct Box {
        var rows: ClosedRange<Int>
        let columns: ClosedRange<Int>
    }

    private static func boxes(_ tiles: Set<RoadTile>) -> [Box] {
        var finished: [Box] = []
        var open: [Box] = []
        for (row, tilesInRow) in Dictionary(grouping: tiles, by: \.row).sorted(by: { $0.key < $1.key }) {
            var continued: [Box] = []
            for columns in runs(tilesInRow.map(\.column).sorted()) {
                if let index = open.firstIndex(where: { $0.columns == columns && $0.rows.upperBound == row - 1 }) {
                    var box = open.remove(at: index)
                    box.rows = box.rows.lowerBound...row
                    continued.append(box)
                } else {
                    continued.append(Box(rows: row...row, columns: columns))
                }
            }
            finished += open
            open = continued
        }
        return finished + open
    }

    private static func runs(_ sorted: [Int]) -> [ClosedRange<Int>] {
        var out: [ClosedRange<Int>] = []
        for value in sorted {
            if let last = out.last, last.upperBound == value - 1 {
                out[out.count - 1] = last.lowerBound...value
            } else {
                out.append(value...value)
            }
        }
        return out
    }
}

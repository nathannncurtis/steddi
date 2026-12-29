import CoreLocation
import Foundation

/// A saved route with distances along it, and the spots that tell it apart from other routes.
struct DriveLine: Sendable {
    static let sameRoadMeters: Double = 40
    /// Shorter differences are ramps and carriageways, not another way to go.
    static let shortestDetour: Double = 300
    private static let sampleMeters: Double = 50

    let line: [CLLocationCoordinate2D]
    let cumulative: [Double]
    var length: Double { cumulative.last ?? 0 }

    init(_ line: [CLLocationCoordinate2D]) {
        self.line = line
        cumulative = RouteGeometry.cumulativeDistances(line)
    }

    func point(at distance: Double) -> CLLocationCoordinate2D {
        RouteGeometry.coordinate(atDistance: distance, polyline: line, cumulative: cumulative) ?? line[0]
    }

    /// Distances to pass through so that none of `routes` can stand in for this line.
    /// The first route is the likeliest substitute, so every place it leaves the line counts.
    func anchors(against routes: [[CLLocationCoordinate2D]], limit: Int) -> [Double] {
        var spots: [Double] = []
        for (index, route) in routes.enumerated() {
            let apart = stretches(awayFrom: route).sorted { $0.upperBound - $0.lowerBound > $1.upperBound - $1.lowerBound }
            for stretch in index == 0 ? apart : Array(apart.prefix(1)) {
                guard spots.count < limit, !spots.contains(where: { stretch.contains($0) }) else { continue }
                spots.append(straightSpot(between: stretch.lowerBound, and: stretch.upperBound))
            }
        }
        return spots.sorted()
    }

    /// The middle of the longest straight piece in the inner half, clear of junctions where a
    /// point could be placed on the wrong road.
    func straightSpot(between start: Double, and end: Double) -> Double {
        let quarter = (end - start) / 4
        let inner = (start + quarter)...max(start + quarter, end - quarter)
        var best = (spot: (start + end) / 2, length: 0.0)
        for (from, to) in zip(cumulative, cumulative.dropFirst()) {
            let low = max(from, inner.lowerBound), high = min(to, inner.upperBound)
            if high - low > best.length { best = ((low + high) / 2, high - low) }
        }
        return best.spot
    }

    /// Where the line runs on roads the other route doesn't use.
    func stretches(awayFrom other: [CLLocationCoordinate2D]) -> [ClosedRange<Double>] {
        let near = NearbyPoints(other)
        var found: [ClosedRange<Double>] = []
        var start: Double?
        var last = 0.0
        for distance in stride(from: 0, through: length, by: Self.sampleMeters) {
            if near.contains(point(at: distance), within: Self.sameRoadMeters) {
                if let begun = start, last - begun >= Self.shortestDetour { found.append(begun...last) }
                start = nil
            } else {
                start = start ?? distance
                last = distance
            }
        }
        if let begun = start, last - begun >= Self.shortestDetour { found.append(begun...last) }
        return found
    }
}

/// Answers whether a point is within about 80 m of a line, however long the line is.
struct NearbyPoints: Sendable {
    private struct Cell: Hashable {
        let row: Int
        let column: Int
    }

    private static let spacing: Double = 20
    private let cellDegrees = 0.001
    private let lonScale: Double
    private var cells: [Cell: [CLLocationCoordinate2D]] = [:]

    init(_ line: [CLLocationCoordinate2D]) {
        lonScale = max(0.1, cos((line.first?.latitude ?? 0) * .pi / 180))
        for (a, b) in zip(line, line.dropFirst()) {
            let pieces = max(1, Int((RouteGeometry.haversineDistance(from: a, to: b) / Self.spacing).rounded(.up)))
            for piece in 0...pieces {
                let point = RouteGeometry.interpolate(from: a, to: b, t: Double(piece) / Double(pieces))
                cells[cell(of: point), default: []].append(point)
            }
        }
    }

    func contains(_ point: CLLocationCoordinate2D, within meters: Double) -> Bool {
        let center = cell(of: point)
        for row in (center.row - 1)...(center.row + 1) {
            for column in (center.column - 1)...(center.column + 1) {
                for candidate in cells[Cell(row: row, column: column)] ?? []
                where RouteGeometry.haversineDistance(from: point, to: candidate) <= meters {
                    return true
                }
            }
        }
        return false
    }

    private func cell(of point: CLLocationCoordinate2D) -> Cell {
        Cell(
            row: Int((point.latitude / cellDegrees).rounded(.down)),
            column: Int((point.longitude * lonScale / cellDegrees).rounded(.down))
        )
    }
}

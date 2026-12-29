import Foundation
import CoreLocation

/// Builds maneuvers from bare geometry, for recorded routes and any route that has no saved steps.
final class CustomRouteBuilder {

    private static let window = 30.0
    private static let candidateDegrees = 20.0
    private static let sampleSpacing = 10.0
    private static let maneuverDegrees = 30.0
    private static let mergeMeters = 40.0
    /// A heading change spread over more than this is the road curving, not a maneuver.
    private static let maxCornerSpan = 100.0
    private static let endMargin = 10.0

    /// A depart, one step per corner and the arrival. Each step sits on its corner and carries
    /// the length of the leg leading up to it.
    static func buildSteps(from coords: [CLLocationCoordinate2D]) -> [NavStep] {
        guard coords.count >= 2 else { return [] }
        let line = simplify(coords, tolerance: 2)
        let cumulative = RouteGeometry.cumulativeDistances(line)
        guard line.count >= 2, let total = cumulative.last, total > 0 else { return [] }

        func point(_ distance: Double) -> CLLocationCoordinate2D {
            RouteGeometry.coordinate(atDistance: min(max(0, distance), total), polyline: line, cumulative: cumulative) ?? line[0]
        }
        func change(from start: Double, to end: Double) -> Double? {
            let a = point(start - window), b = point(start), c = point(end), d = point(end + window)
            guard RouteGeometry.haversineDistance(from: a, to: b) > 3,
                  RouteGeometry.haversineDistance(from: c, to: d) > 3 else { return nil }
            return angleDifference(from: bearing(from: a, to: b), to: bearing(from: c, to: d))
        }

        // Heading change is measured at every vertex and every few meters between them.
        var positions = Array(cumulative.dropFirst().dropLast())
        positions.append(contentsOf: stride(from: sampleSpacing, to: total, by: sampleSpacing))
        positions.sort()

        struct Candidate { let along: Double; let turn: Double }
        var clusters: [[Candidate]] = []
        for along in positions {
            guard along >= endMargin, along <= total - endMargin,
                  let turn = change(from: along, to: along), abs(turn) > candidateDegrees else { continue }
            let candidate = Candidate(along: along, turn: turn)
            // A reversal reads as +180 or -180 by rounding alone, so its sign is not compared.
            let sameWay = { (other: Double) in (other > 0) == (turn > 0) || abs(other) > 150 || abs(turn) > 150 }
            if let last = clusters.last?.last, along - last.along <= mergeMeters, sameWay(last.turn) {
                clusters[clusters.count - 1].append(candidate)
            } else {
                clusters.append([candidate])
            }
        }

        let headBearing = bearing(from: line[0], to: point(min(window, total)))
        var steps: [NavStep] = [NavStep(
            instruction: "Head \(cardinalDirection(headBearing))",
            distance: 0,
            coordinate: line[0],
            maneuverSymbol: "location.fill"
        )]
        var previousAlong = 0.0

        for cluster in clusters {
            guard let first = cluster.first, let last = cluster.last,
                  last.along - first.along <= maxCornerSpan,
                  let swing = change(from: first.along, to: last.along), abs(swing) >= maneuverDegrees,
                  let apex = cluster.max(by: { abs($0.turn) < abs($1.turn) }) else { continue }
            let instruction = turnDescription(angleDegrees: swing)
            steps.append(NavStep(
                instruction: instruction,
                distance: apex.along - previousAlong,
                coordinate: point(apex.along),
                maneuverSymbol: NavigationEngine.sfSymbolFromInstruction(instruction)
            ))
            previousAlong = apex.along
        }

        steps.append(NavStep(
            instruction: "Arrive at your destination",
            distance: total - previousAlong,
            coordinate: line[line.count - 1],
            maneuverSymbol: "flag.fill"
        ))
        return steps
    }

    // MARK: - Turn Detection

    private static func angleDifference(from a: Double, to b: Double) -> Double {
        var diff = b - a
        if diff > 180 { diff -= 360 }
        if diff < -180 { diff += 360 }
        return diff
    }

    private static func turnDescription(angleDegrees: Double) -> String {
        let a = Swift.abs(angleDegrees)
        let side = angleDegrees > 0 ? "right" : "left"
        if a > 150 { return "Make a U-turn" }
        if a > 110 { return "Turn sharp \(side)" }
        if a > 50 { return "Turn \(side)" }
        return "Bear \(side)"
    }

    static func cardinalDirection(_ degrees: Double) -> String {
        let n = ((degrees.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360)
        switch n {
        case 337.5..<360, 0..<22.5: return "north"
        case 22.5..<67.5: return "northeast"
        case 67.5..<112.5: return "east"
        case 112.5..<157.5: return "southeast"
        case 157.5..<202.5: return "south"
        case 202.5..<247.5: return "southwest"
        case 247.5..<292.5: return "west"
        case 292.5..<337.5: return "northwest"
        default: return "north"
        }
    }

    // MARK: - Geometry

    static func bearing(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> Double {
        RouteGeometry.bearing(from: a, to: b)
    }

    // MARK: - Simplification (Ramer-Douglas-Peucker)

    private static func simplify(_ coords: [CLLocationCoordinate2D], tolerance: Double) -> [CLLocationCoordinate2D] {
        guard coords.count > 2, let start = coords.first, let end = coords.last else { return coords }
        var maxDist: Double = 0
        var maxIndex = 0

        for i in 1..<(coords.count - 1) {
            let d = RouteGeometry.projectOntoSegment(point: coords[i], segStart: start, segEnd: end).distance
            if d > maxDist { maxDist = d; maxIndex = i }
        }

        if maxDist > tolerance {
            let left = simplify(Array(coords[0...maxIndex]), tolerance: tolerance)
            let right = simplify(Array(coords[maxIndex...]), tolerance: tolerance)
            return Array(left.dropLast()) + right
        }
        return [start, end]
    }
}

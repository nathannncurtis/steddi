import Foundation
import CoreLocation

/// The part of a saved route still to drive, laid over the road graph.
struct RouteAhead: Sendable {

    struct Point: Sendable {
        let distanceAlong: Double
        let coordinate: CLLocationCoordinate2D
        /// Seconds from here to the end of this stretch at the roads' own speeds.
        let secondsLeft: Double
    }

    struct Landing: Sendable {
        let fraction: Double
        let snapped: CLLocationCoordinate2D
        let point: Point
    }

    /// One edge the route follows, with the places along it where the route was matched.
    struct Run: Sendable {
        let edge: EdgeIndex
        var landings: [Landing]
    }

    let points: [Point]
    let runs: [Run]

    private static let matchMeters: Double = 25
    private static let matchDegrees: Double = 40
    private static let joinMeters: Double = 60
    private static let assumedSpeedMPS: Double = 13.4

    init(
        route: [CLLocationCoordinate2D],
        cumulative: [Double],
        from start: Double,
        to end: Double,
        spacing: Double,
        expectedSpeedMPS: Double?,
        in graph: RoadGraph
    ) {
        var distances = start < end ? Array(stride(from: start, to: end, by: spacing)) : []
        distances.append(end)

        var coordinates: [CLLocationCoordinate2D] = []
        var snaps: [GraphSnap?] = []
        for distance in distances {
            guard let coordinate = RouteGeometry.coordinate(
                atDistance: distance, polyline: route, cumulative: cumulative
            ) else { continue }
            coordinates.append(coordinate)
            let heading = RouteGeometry.bearing(
                atDistance: distance, polyline: route, cumulative: cumulative, lookAheadMeters: 20
            )
            snaps.append(heading.flatMap {
                graph.snap(
                    coordinate, heading: $0,
                    maxDistanceMeters: Self.matchMeters, headingToleranceDegrees: Self.matchDegrees
                )
            })
        }
        guard coordinates.count == distances.count else {
            self.points = []
            self.runs = []
            return
        }

        func roadSpeed(_ index: Int) -> Double? {
            guard let snap = snaps[index] else { return nil }
            let speed = Double(graph.edges[Int(snap.edge)].freeFlowSpeedMPS)
            return speed > 0 ? speed : nil
        }
        var matchedMeters = 0.0
        var matchedSeconds = 0.0
        for index in distances.indices.dropFirst() {
            guard let speed = roadSpeed(index) else { continue }
            matchedMeters += distances[index] - distances[index - 1]
            matchedSeconds += (distances[index] - distances[index - 1]) / speed
        }
        let usualSpeed = matchedSeconds > 0
            ? matchedMeters / matchedSeconds
            : max(1, expectedSpeedMPS ?? Self.assumedSpeedMPS)

        var secondsLeft = [Double](repeating: 0, count: distances.count)
        for index in distances.indices.dropLast().reversed() {
            let meters = distances[index + 1] - distances[index]
            secondsLeft[index] = secondsLeft[index + 1] + meters / (roadSpeed(index + 1) ?? usualSpeed)
        }
        let points = distances.indices.map {
            Point(distanceAlong: distances[$0], coordinate: coordinates[$0], secondsLeft: secondsLeft[$0])
        }

        var found: [Run] = []
        for index in distances.indices {
            guard let snap = snaps[index] else { continue }
            let landing = Landing(fraction: snap.fraction, snapped: snap.snapped, point: points[index])
            if let last = found.last, last.edge == snap.edge,
               let previous = last.landings.last, previous.fraction <= snap.fraction {
                found[found.count - 1].landings.append(landing)
            } else {
                found.append(Run(edge: snap.edge, landings: [landing]))
            }
        }
        self.points = points
        self.runs = start < end ? Self.connected(found, in: graph) : []
    }

    func secondsLeft(from distanceAlong: Double) -> Double {
        (points.first { $0.distanceAlong >= distanceAlong } ?? points.last)?.secondsLeft ?? 0
    }

    /// Drops an edge that joins neither neighbor: a frontage road beside the real one.
    private static func connected(_ runs: [Run], in graph: RoadGraph) -> [Run] {
        guard runs.count > 1 else { return runs }
        let joins = zip(runs, runs.dropFirst()).map { a, b -> Bool in
            let end = graph.nodes[Int(graph.edges[Int(a.edge)].to)].coordinate
            let start = graph.nodes[Int(graph.edges[Int(b.edge)].from)].coordinate
            return RouteGeometry.haversineDistance(from: end, to: start) <= joinMeters
        }
        return runs.indices.filter { index in
            (index > 0 && joins[index - 1]) || (index < joins.count && joins[index])
        }.map { runs[$0] }
    }
}

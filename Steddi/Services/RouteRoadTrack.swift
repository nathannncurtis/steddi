import Foundation
import CoreLocation

/// The roads a route takes, laid out by distance along the route, for telling whether a matched
/// road position is on them. Build it off the main thread when a route starts.
struct RouteRoadTrack: Sendable {

    enum Place: Sendable, Equatable {
        case onRoute
        /// On the route's own road, against the route's direction.
        case againstRoute
        case otherRoad
    }

    fileprivate struct Piece: Sendable {
        let a: CLLocationCoordinate2D
        let b: CLLocationCoordinate2D
        let bearing: Double
        let start: Double
        let end: Double
    }

    private static let matchedReachMeters = 3.0
    private static let drawnReachMeters = 8.0
    private static let behindMeters = 300.0
    private static let aheadMeters = 1500.0
    private static let trustedMatchConfidence = 0.6
    private static let strayMeters = 40.0
    private static let tunnelMarginMeters = 60.0

    let polyline: [CLLocationCoordinate2D]
    private let cumulative: [Double]
    private let drawn: [Piece]
    private let matched: [Piece]
    /// Where another road leaves the route's road, in meters along the route. Nil when the
    /// route could not be matched, so nothing is known about its junctions.
    private let junctions: [Double]?
    private let tunnels: [ClosedRange<Double>]

    /// - Parameters:
    ///   - match: the route line matched on `graph`; nil compares positions with the drawn line alone.
    ///   - graph: the graph `match` was made on.
    ///   - start: where along the route the matched part begins, in meters.
    init(polyline: [CLLocationCoordinate2D], match: RoadMatch? = nil, graph: RoadGraph? = nil, from start: Double = 0) {
        self.polyline = polyline
        cumulative = RouteGeometry.cumulativeDistances(polyline)
        drawn = Self.pieces(of: polyline, alongs: cumulative)

        guard let match, match.confidence >= Self.trustedMatchConfidence, match.line.count >= 2, polyline.count >= 2 else {
            matched = []
            junctions = nil
            tunnels = []
            return
        }

        let startPlace = RouteGeometry.coordinate(atDistance: start, polyline: polyline, cumulative: cumulative)
        var walker = Walker(pieces: drawn, from: start, at: startPlace)
        let anchors = match.line.map { walker.advance(to: $0) }
        var kept: [Piece] = []
        for i in 0..<(match.line.count - 1)
        where anchors[i].distance <= Self.strayMeters && anchors[i + 1].distance <= Self.strayMeters {
            guard RouteGeometry.haversineDistance(from: match.line[i], to: match.line[i + 1]) > 0.1 else { continue }
            kept.append(Piece(
                a: match.line[i], b: match.line[i + 1],
                bearing: RouteGeometry.bearing(from: match.line[i], to: match.line[i + 1]),
                start: anchors[i].along, end: max(anchors[i].along, anchors[i + 1].along)
            ))
        }
        matched = kept

        guard let graph, !kept.isEmpty else {
            junctions = nil
            tunnels = []
            return
        }

        let stretches = match.stretches.filter { $0.edge >= 0 && Int($0.edge) < graph.edges.count }
        var routeRoads = Set<NodePair>()
        for stretch in stretches {
            let road = graph.edges[Int(stretch.edge)]
            routeRoads.insert(NodePair(road.from, road.to))
            routeRoads.insert(NodePair(road.to, road.from))
        }
        var leaving: [Double] = []
        var covered: [ClosedRange<Double>] = []
        walker = Walker(pieces: drawn, from: start, at: startPlace)
        for (index, stretch) in stretches.enumerated() {
            let road = graph.edges[Int(stretch.edge)]
            // The first road can begin behind the route, near a place the route only comes to later.
            let start = walker.advance(
                to: index == 0 && stretch.start > 0 ? match.line[0] : graph.nodes[Int(road.from)].coordinate
            )
            let end = walker.advance(to: graph.nodes[Int(road.to)].coordinate)
            for (node, place) in [(road.from, start), (road.to, end)] {
                let hasExit = graph.outEdgeRange(of: node).contains {
                    !routeRoads.contains(NodePair(graph.edges[Int($0)].from, graph.edges[Int($0)].to))
                }
                if hasExit { leaving.append(place.along) }
            }
            if road.attrs.contains(.tunnel) {
                covered.append(min(start.along, end.along)...max(start.along, end.along))
            }
        }
        junctions = leaving
        tunnels = covered
    }

    /// False when the route's roads are not known, only its drawn line.
    var isMatched: Bool { !matched.isEmpty }

    // MARK: - Questions

    func place(of position: RoadPosition, near along: Double) -> Place {
        let window = (along - Self.behindMeters)...(along + Self.aheadMeters)
        let nearby = directions(at: position, within: window)
        if nearby.with { return .onRoute }
        if nearby.against { return .againstRoute }
        let anywhere = directions(at: position, within: -Double.infinity...Double.infinity)
        return anywhere.with ? .onRoute : .otherRoad
    }

    /// Distance to the center of the route's road around `along`.
    func distance(from point: CLLocationCoordinate2D, near along: Double) -> Double {
        let line = matched.isEmpty ? drawn : matched
        var best = Double.greatestFiniteMagnitude
        for piece in line where piece.end >= along - Self.behindMeters && piece.start <= along + Self.aheadMeters {
            best = min(best, RouteGeometry.projectOntoSegment(point: point, segStart: piece.a, segEnd: piece.b).distance)
        }
        return best
    }

    func bearing(at along: Double) -> Double? {
        RouteGeometry.bearing(atDistance: along, polyline: polyline, cumulative: cumulative)
    }

    /// Where the tunnel at `along` ends, nil outside one. A road cut into pieces is one tunnel.
    func tunnelEnd(at along: Double) -> Double? {
        guard isInTunnel(at: along) else { return nil }
        var end = along
        for tunnel in tunnels.sorted(by: { $0.lowerBound < $1.lowerBound })
        where tunnel.upperBound > end && tunnel.lowerBound <= end + Self.tunnelMarginMeters {
            end = tunnel.upperBound
        }
        return end
    }

    func isInTunnel(at along: Double) -> Bool {
        tunnels.contains {
            along >= $0.lowerBound - Self.tunnelMarginMeters && along <= $0.upperBound + Self.tunnelMarginMeters
        }
    }

    /// Whether the car passed a place where it could have left the route's road. True when unknown.
    func hasJunction(from start: Double, to end: Double) -> Bool {
        guard let junctions else { return true }
        return junctions.contains { $0 >= start && $0 <= end }
    }

    private func directions(at position: RoadPosition, within window: ClosedRange<Double>) -> (with: Bool, against: Bool) {
        var with = false
        var against = false
        for (line, reach) in [(matched, Self.matchedReachMeters), (drawn, Self.drawnReachMeters)] {
            for piece in line where piece.end >= window.lowerBound && piece.start <= window.upperBound {
                let turn = Self.angle(piece.bearing, position.bearing)
                guard turn <= 45 || turn >= 135 else { continue }
                let distance = RouteGeometry.projectOntoSegment(
                    point: position.coordinate, segStart: piece.a, segEnd: piece.b
                ).distance
                guard distance <= reach else { continue }
                if turn <= 45 { with = true } else { against = true }
            }
        }
        return (with, against)
    }

    /// Smallest angle between two bearings, 0...180.
    static func angle(_ a: Double, _ b: Double) -> Double {
        let difference = abs(a - b).truncatingRemainder(dividingBy: 360)
        return difference > 180 ? 360 - difference : difference
    }

    // MARK: - Building

    private static func pieces(of line: [CLLocationCoordinate2D], alongs: [Double]) -> [Piece] {
        guard line.count >= 2 else { return [] }
        return (0..<(line.count - 1)).compactMap { i in
            guard alongs[i + 1] - alongs[i] > 0.1 else { return nil }
            return Piece(
                a: line[i], b: line[i + 1],
                bearing: RouteGeometry.bearing(from: line[i], to: line[i + 1]),
                start: alongs[i], end: alongs[i + 1]
            )
        }
    }

    private struct NodePair: Hashable {
        let from: NodeIndex
        let to: NodeIndex

        init(_ from: NodeIndex, _ to: NodeIndex) {
            self.from = from
            self.to = to
        }
    }

    /// Finds points along the drawn route in driving order, so a route that crosses or retraces
    /// itself resolves to the pass being walked.
    private struct Walker {
        let pieces: [Piece]
        private var index: Int
        private var last: CLLocationCoordinate2D?

        init(pieces: [Piece], from start: Double, at place: CLLocationCoordinate2D?) {
            self.pieces = pieces
            index = pieces.firstIndex { $0.end >= start } ?? max(0, pieces.count - 1)
            last = place
        }

        mutating func advance(to point: CLLocationCoordinate2D) -> (along: Double, distance: Double) {
            guard !pieces.isEmpty else { return (0, .greatestFiniteMagnitude) }
            let moved = last.map { RouteGeometry.haversineDistance(from: $0, to: point) } ?? .greatestFiniteMagnitude
            last = point
            let limit = pieces[index].end + 2 * moved + 100
            var best = (index: index, along: pieces[index].start, distance: Double.greatestFiniteMagnitude)
            var i = index
            while i < pieces.count, pieces[i].start <= limit {
                let piece = pieces[i]
                let found = RouteGeometry.projectOntoSegment(point: point, segStart: piece.a, segEnd: piece.b)
                if found.distance < best.distance - 0.5 {
                    best = (i, piece.start + found.t * (piece.end - piece.start), found.distance)
                }
                i += 1
            }
            index = best.index
            return (best.along, best.distance)
        }
    }
}

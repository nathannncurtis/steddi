import Foundation
import CoreLocation

struct CostWeights: Sendable, Equatable {
    var straightPenalty: Double = 0
    var rightTurnPenalty: Double = 4
    var protectedLeftPenalty: Double = 6
    var unprotectedLeftBase: Double = 25
    var unprotectedLeftPerOncomingLane: Double = 9
    var slightLeftPenalty: Double = 5
    var uTurnPenalty: Double = 140
    /// At a corner with no light, for each lane of a bigger road that is crossed or joined.
    var biggerRoadPerLane: Double = 6
    var biggerRoadLimit: Double = 60
    var biggerRoadRushFactor: Double = 2
    var stopSignPenalty: Double = 5
    var trafficSignalPenalty: Double = 8

    var roadClassMultiplier: [Double] = [
        1.0,  // 0 motorway
        1.0,  // 1 trunk
        1.0,  // 2 primary
        1.02, // 3 secondary
        1.05, // 4 tertiary
        1.08, // 5 unclassified
        1.12, // 6 residential
        1.25, // 7 livingStreet
        1.4,  // 8 service
        1.0,  // 9 link
    ]
    var avoidHighwayMultiplier: Double = 4
    /// Charged once, where a toll road begins.
    var tollPenalty: Double = 600
    var tollSecondsPerMile: Double = 60
    var destinationOnlyPenalty: Double = 1200
    var rushHourMultiplier: Double = 1.35
    var softZoneTimeMultiplier: Double = 6

    static let `default` = CostWeights()
}

private struct GeoBounds: Sendable {
    private var minLat = Double.infinity
    private var maxLat = -Double.infinity
    private var minLon = Double.infinity
    private var maxLon = -Double.infinity

    init(_ coords: some Sequence<CLLocationCoordinate2D>, paddedBy meters: Double) {
        for coord in coords {
            minLat = min(minLat, coord.latitude)
            maxLat = max(maxLat, coord.latitude)
            minLon = min(minLon, coord.longitude)
            maxLon = max(maxLon, coord.longitude)
        }
        guard meters > 0, minLat <= maxLat else { return }
        let latPad = (meters + 1) / 110_000
        let widest = min(89, max(abs(minLat), abs(maxLat)) + latPad)
        let lonPad = latPad / cos(widest * .pi / 180)
        minLat -= latPad
        maxLat += latPad
        minLon -= lonPad
        maxLon += lonPad
    }

    func overlaps(_ other: GeoBounds) -> Bool {
        minLat <= other.maxLat && other.minLat <= maxLat && minLon <= other.maxLon && other.minLon <= maxLon
    }
}

struct RoutedZone: Sendable, Equatable {
    enum Shape: Sendable {
        case circle(center: CLLocationCoordinate2D, radiusMeters: Double)
        case polygon(vertices: [CLLocationCoordinate2D])
        case corridor(polyline: [CLLocationCoordinate2D], widthMeters: Double)
    }
    let shape: Shape
    private let bounds: GeoBounds
    private let corridor: ZoneShape?

    init(shape: Shape) {
        self.shape = shape
        if case let .corridor(polyline, width) = shape {
            corridor = ZoneShape(.corridor(
                encodedPolyline: PolylineEncoder.encode(polyline, precision: 6), bufferMeters: width
            ))
        } else {
            corridor = nil
        }
        switch shape {
        case let .circle(center, radius): bounds = GeoBounds([center], paddedBy: radius)
        case let .polygon(vertices): bounds = GeoBounds(vertices, paddedBy: Self.containedVertexToleranceMeters)
        case let .corridor(polyline, width): bounds = GeoBounds(polyline, paddedBy: width)
        }
    }

    static func == (lhs: RoutedZone, rhs: RoutedZone) -> Bool {
        switch (lhs.shape, rhs.shape) {
        case let (.circle(c1, r1), .circle(c2, r2)):
            return c1.latitude == c2.latitude && c1.longitude == c2.longitude && r1 == r2
        case let (.polygon(v1), .polygon(v2)):
            return v1.count == v2.count && zip(v1, v2).allSatisfy { $0.latitude == $1.latitude && $0.longitude == $1.longitude }
        case let (.corridor(p1, w1), .corridor(p2, w2)):
            return w1 == w2 && p1.count == p2.count && zip(p1, p2).allSatisfy { $0.latitude == $1.latitude && $0.longitude == $1.longitude }
        default:
            return false
        }
    }

    func intersects(_ coords: ArraySlice<CLLocationCoordinate2D>) -> Bool {
        guard !coords.isEmpty, bounds.overlaps(GeoBounds(coords, paddedBy: 0)) else { return false }
        let pts = Array(coords)
        switch shape {
        case let .circle(center, radius):
            for i in 0..<pts.count {
                if RouteGeometry.haversineDistance(from: pts[i], to: center) <= radius { return true }
                if i + 1 < pts.count {
                    let d = RouteGeometry.projectOntoSegment(point: center, segStart: pts[i], segEnd: pts[i + 1]).distance
                    if d <= radius { return true }
                }
            }
            return false
        case let .polygon(vertices):
            if pts.contains(where: { RoutedZone.polygonContains(vertices, $0) }) { return true }
            guard vertices.count >= 3 else { return false }
            for i in 0..<(pts.count - 1) {
                let a = pts[i], b = pts[i + 1]
                var k = vertices.count - 1
                for j in 0..<vertices.count {
                    if RoutedZone.segmentsIntersect(a, b, vertices[k], vertices[j]) { return true }
                    k = j
                }
            }
            if pts.count >= 2 {
                for v in vertices {
                    for i in 0..<(pts.count - 1) {
                        let proj = RouteGeometry.projectOntoSegment(point: v, segStart: pts[i], segEnd: pts[i + 1])
                        if proj.distance <= RoutedZone.containedVertexToleranceMeters { return true }
                    }
                }
            }
            return false
        case .corridor:
            // Edges are often shorter than a full run, so half an edge along the corridor counts.
            let length = RouteGeometry.cumulativeDistances(pts).last ?? 0
            let run = min(ZoneShape.minimumRunMeters, length / 2)
            return corridor?.visits(by: pts, minimumRunMeters: run).isEmpty == false
        }
    }

    static func polygonContains(_ vertices: [CLLocationCoordinate2D], _ p: CLLocationCoordinate2D) -> Bool {
        guard vertices.count >= 3 else { return false }
        var inside = false
        var j = vertices.count - 1
        for i in 0..<vertices.count {
            let vi = vertices[i], vj = vertices[j]
            if (vi.longitude > p.longitude) != (vj.longitude > p.longitude) {
                let slope = (p.longitude - vi.longitude) / (vj.longitude - vi.longitude)
                let latAtCrossing = vi.latitude + slope * (vj.latitude - vi.latitude)
                if p.latitude < latAtCrossing { inside.toggle() }
            }
            j = i
        }
        return inside
    }

    static let containedVertexToleranceMeters: Double = 1.0

    static func segmentsIntersect(
        _ p1: CLLocationCoordinate2D, _ p2: CLLocationCoordinate2D,
        _ p3: CLLocationCoordinate2D, _ p4: CLLocationCoordinate2D
    ) -> Bool {
        let d1 = orientation(p3, p4, p1)
        let d2 = orientation(p3, p4, p2)
        let d3 = orientation(p1, p2, p3)
        let d4 = orientation(p1, p2, p4)
        if ((d1 > 0 && d2 < 0) || (d1 < 0 && d2 > 0)) &&
           ((d3 > 0 && d4 < 0) || (d3 < 0 && d4 > 0)) {
            return true
        }
        if d1 == 0 && onSegment(p3, p4, p1) { return true }
        if d2 == 0 && onSegment(p3, p4, p2) { return true }
        if d3 == 0 && onSegment(p1, p2, p3) { return true }
        if d4 == 0 && onSegment(p1, p2, p4) { return true }
        return false
    }

    private static func orientation(
        _ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, _ c: CLLocationCoordinate2D
    ) -> Double {
        (b.longitude - a.longitude) * (c.latitude - a.latitude)
            - (b.latitude - a.latitude) * (c.longitude - a.longitude)
    }

    private static func onSegment(
        _ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, _ p: CLLocationCoordinate2D
    ) -> Bool {
        p.longitude >= min(a.longitude, b.longitude) && p.longitude <= max(a.longitude, b.longitude)
            && p.latitude >= min(a.latitude, b.latitude) && p.latitude <= max(a.latitude, b.latitude)
    }
}

struct RoutingContext: Sendable, Equatable {
    var avoidsTolls: Bool = false
    var avoidsHighways: Bool = false
    var departureHour: Int?
    var isWeekend = false
    var rushWindows: [ClosedRange<Int>] = [6...9, 16...19]
    var hardZones: [RoutedZone] = []
    var softZones: [RoutedZone] = []

    var isRushHour: Bool {
        guard !isWeekend, let h = departureHour else { return false }
        return rushWindows.contains { $0.contains(h) }
    }
}

enum TurnDirection: Sendable, Equatable {
    case straight, slightLeft, slightRight, left, right, uTurn
}

struct DefaultCostModel: SearchCost {
    let weights: CostWeights
    let context: RoutingContext

    init(weights: CostWeights = .default, context: RoutingContext = RoutingContext()) {
        self.weights = weights
        self.context = context
    }

    func edgeCost(_ edge: GraphEdge, in graph: RoadGraph) -> Double {
        let speed = Double(edge.freeFlowSpeedMPS)
        guard speed > 0 else { return .infinity }

        if edge.attrs.contains(.privateAccess) { return .infinity }

        var time = Double(edge.lengthMeters) / speed   // free-flow seconds (the floor)

        let geom: ArraySlice<CLLocationCoordinate2D>?
        if !context.hardZones.isEmpty || !context.softZones.isEmpty {
            geom = Self.geometry(of: edge, in: graph)
        } else {
            geom = nil
        }

        if let geom {
            for zone in context.hardZones where zone.intersects(geom) { return .infinity }
        }

        let rc = Int(edge.roadClass.rawValue)
        if rc >= 0 && rc < weights.roadClassMultiplier.count {
            time *= weights.roadClassMultiplier[rc]
        }

        if context.avoidsHighways &&
            (edge.attrs.contains(.isMotorway) || edge.roadClass == .motorway || edge.roadClass == .trunk || edge.attrs.contains(.highwayRamp)) {
            time *= weights.avoidHighwayMultiplier
        }

        if context.isRushHour { time *= weights.rushHourMultiplier }

        if !context.softZones.isEmpty, let geom {
            let baseTime = Double(edge.lengthMeters) / speed
            for zone in context.softZones where zone.intersects(geom) {
                time += baseTime * weights.softZoneTimeMultiplier
            }
        }

        if context.avoidsTolls && edge.attrs.contains(.toll) {
            time += Double(edge.lengthMeters) / 1609.344 * weights.tollSecondsPerMile
        }

        if edge.controls.contains(.signalAlong) { time += weights.trafficSignalPenalty }

        if edge.attrs.contains(.destinationOnly) {
            time += weights.destinationOnlyPenalty
        }

        return time
    }

    func turnCost(from incoming: GraphEdge?, to outgoing: GraphEdge, at node: GraphNode, in graph: RoadGraph) -> Double {
        let startsToll = context.avoidsTolls && outgoing.attrs.contains(.toll) && incoming?.attrs.contains(.toll) != true
        let toll = startsToll ? weights.tollPenalty : 0
        guard let incoming else { return toll }   // origin: no maneuver
        let turn = Self.classifyTurn(from: incoming, to: outgoing, in: graph)

        var cost: Double
        switch turn {
        case .straight:
            cost = weights.straightPenalty
        case .slightRight, .right:
            cost = weights.rightTurnPenalty
        case .slightLeft:
            cost = weights.slightLeftPenalty
        case .left:
            cost = leftTurnCost(from: incoming, to: outgoing, node: node, in: graph)
        case .uTurn:
            cost = weights.uTurnPenalty
        }

        cost += biggerRoadCost(turn, from: incoming, to: outgoing, node: node, in: graph)

        if isSignalized(incoming, node: node) {
            if !crossesSameJunction(incoming, in: graph) { cost += weights.trafficSignalPenalty }
        } else if node.hasStopSign || incoming.controls.contains(.stopAtEnd) {
            cost += weights.stopSignPenalty
        }
        if node.barrier == .gate, turn != .uTurn { cost += Self.gatePenalty }
        return cost + toll
    }

    /// High enough that a gate is passed only when the trip starts or ends behind it.
    static let gatePenalty: Double = 1800
    private static let junctionSpanMeters: Double = 40
    private static let medianSpanMeters: Double = 60
    private static let assumedOpposingLanes = 2

    private func isSignalized(_ incoming: GraphEdge, node: GraphNode) -> Bool {
        node.hasTrafficSignal || incoming.controls.contains(.signalAtEnd)
    }

    /// True on the short piece between the two halves of a divided road, where one light covers both.
    private func crossesSameJunction(_ incoming: GraphEdge, in graph: RoadGraph) -> Bool {
        guard incoming.lengthMeters <= Self.junctionSpanMeters,
              incoming.from >= 0, Int(incoming.from) < graph.nodes.count else { return false }
        return graph.nodes[Int(incoming.from)].hasTrafficSignal
    }

    private func leftTurnCost(from incoming: GraphEdge, to outgoing: GraphEdge, node: GraphNode, in graph: RoadGraph) -> Double {
        if isSignalized(incoming, node: node), incoming.attrs.contains(.dedicatedLeftLane) {
            return weights.protectedLeftPenalty
        }
        return weights.unprotectedLeftBase
            + weights.unprotectedLeftPerOncomingLane * Double(opposingLanes(leaving: incoming, onto: outgoing, in: graph))
    }

    private func biggerRoadCost(
        _ turn: TurnDirection, from incoming: GraphEdge, to outgoing: GraphEdge, node: GraphNode, in graph: RoadGraph
    ) -> Double {
        guard turn == .left || turn == .straight, !isSignalized(incoming, node: node),
              !crossesSameJunction(incoming, in: graph),
              !incoming.attrs.contains(.roundabout), !outgoing.attrs.contains(.roundabout) else { return 0 }
        let isLeft = turn == .left
        if isLeft, outgoing.roadClass >= incoming.roadClass || outgoing.roadClass >= .link { return 0 }
        let size = isLeft ? incoming.roadClass : min(incoming.roadClass, outgoing.roadClass)

        var lanes = isLeft ? 1 : 0
        for index in graph.outEdgeRange(of: incoming.to) {
            let road = graph.edges[Int(index)]
            guard road.roadClass < .link, road.roadClass < size else { continue }
            let side = Self.classifyTurn(from: incoming, to: road, in: graph)
            if side == .right || (side == .left && !isLeft) { lanes += Self.laneCount(road) }
        }
        let rush = context.isRushHour ? weights.biggerRoadRushFactor : 1
        return min(weights.biggerRoadLimit, Double(lanes) * weights.biggerRoadPerLane * rush)
    }

    private static func laneCount(_ road: GraphEdge) -> Int {
        if road.lanes > 0 { return Int(road.lanes) }
        return road.roadClass <= .secondary ? 2 : 1
    }

    private func opposingLanes(leaving incoming: GraphEdge, onto outgoing: GraphEdge, in graph: RoadGraph) -> Int {
        guard incoming.attrs.contains(.oneway) else { return Int(incoming.oncomingLanes) }
        guard outgoing.lengthMeters <= Self.medianSpanMeters,
              outgoing.to >= 0, Int(outgoing.to) < graph.nodes.count,
              let approach = Self.approachBearing(of: incoming, in: graph) else { return 0 }
        for index in graph.outEdgeRange(of: outgoing.to) {
            let opposite = graph.edges[Int(index)]
            guard opposite.attrs.contains(.oneway), opposite.roadClass == incoming.roadClass,
                  let departure = Self.departureBearing(of: opposite, in: graph) else { continue }
            let difference = abs((departure - approach).truncatingRemainder(dividingBy: 360))
            if min(difference, 360 - difference) >= 150 {
                return opposite.lanes > 0 ? Int(opposite.lanes) : Self.assumedOpposingLanes
            }
        }
        return 0
    }

    func heuristic(from coordinate: CLLocationCoordinate2D, to target: CLLocationCoordinate2D, in graph: RoadGraph) -> Double {
        let maxSpeed = Double(graph.graphMaxSpeedMPS)
        guard maxSpeed > 0 else { return 0 }
        return RouteGeometry.haversineDistance(from: coordinate, to: target) / maxSpeed
    }

    static func signedTurnAngle(from incoming: GraphEdge, to outgoing: GraphEdge, in graph: RoadGraph) -> Double {
        guard let approach = approachBearing(of: incoming, in: graph),
              let depart = departureBearing(of: outgoing, in: graph) else {
            return 0
        }
        var delta = depart - approach
        while delta > 180 { delta -= 360 }
        while delta <= -180 { delta += 360 }
        return delta
    }

    static func classifyTurn(from incoming: GraphEdge, to outgoing: GraphEdge, in graph: RoadGraph) -> TurnDirection {
        let a = signedTurnAngle(from: incoming, to: outgoing, in: graph)
        let m = abs(a)
        if m >= 150 { return .uTurn }
        if m <= 12 { return .straight }
        if a > 0 { return m < 40 ? .slightRight : .right }
        return m < 40 ? .slightLeft : .left
    }

    static func approachBearing(of edge: GraphEdge, in graph: RoadGraph) -> Double? {
        let pts = geometry(of: edge, in: graph)
        guard pts.count >= 2 else { return nil }
        let end = pts[pts.endIndex - 1]
        var i = pts.endIndex - 2
        while i >= pts.startIndex {
            if RouteGeometry.haversineDistance(from: pts[i], to: end) > 0 {
                return RouteGeometry.bearing(from: pts[i], to: end)
            }
            i -= 1
        }
        return nil
    }

    static func departureBearing(of edge: GraphEdge, in graph: RoadGraph) -> Double? {
        let pts = geometry(of: edge, in: graph)
        guard pts.count >= 2 else { return nil }
        let begin = pts[pts.startIndex]
        var i = pts.startIndex + 1
        while i < pts.endIndex {
            if RouteGeometry.haversineDistance(from: begin, to: pts[i]) > 0 {
                return RouteGeometry.bearing(from: begin, to: pts[i])
            }
            i += 1
        }
        return nil
    }

    static func geometry(of edge: GraphEdge, in graph: RoadGraph) -> ArraySlice<CLLocationCoordinate2D> {
        let range = edge.geometryRange
        guard range.lowerBound >= 0, range.upperBound <= Int32(graph.geometry.count),
              range.lowerBound <= range.upperBound else { return ArraySlice() }
        return graph.geometry[Int(range.lowerBound)..<Int(range.upperBound)]
    }
}

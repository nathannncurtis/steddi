import Foundation
import CoreLocation

typealias OSMNodeID = Int64
typealias NodeIndex = Int32
typealias EdgeIndex = Int32

typealias RoadClass = OSMTagParsing.RoadClass

struct EdgeAttributes: OptionSet, Sendable, Hashable, Codable {
    let rawValue: UInt16

    init(rawValue: UInt16) { self.rawValue = rawValue }

    static let oneway          = EdgeAttributes(rawValue: 1 << 0)
    static let tunnel          = EdgeAttributes(rawValue: 1 << 1)
    static let bridge          = EdgeAttributes(rawValue: 1 << 2)
    static let toll            = EdgeAttributes(rawValue: 1 << 3)
    static let roundabout      = EdgeAttributes(rawValue: 1 << 4)
    static let link            = EdgeAttributes(rawValue: 1 << 5)   // *_link ramp
    static let isMotorway      = EdgeAttributes(rawValue: 1 << 6)
    static let isResidential   = EdgeAttributes(rawValue: 1 << 7)
    static let isService       = EdgeAttributes(rawValue: 1 << 8)
    static let privateAccess   = EdgeAttributes(rawValue: 1 << 9)   // access=private/no
    static let destinationOnly = EdgeAttributes(rawValue: 1 << 10)  // access=destination
    static let dedicatedLeftLane = EdgeAttributes(rawValue: 1 << 11)
    static let isolated        = EdgeAttributes(rawValue: 1 << 12)  // not in the largest connected network
    static let highwayRamp     = EdgeAttributes(rawValue: 1 << 13)  // motorway_link or trunk_link

    static let limitedAccess: EdgeAttributes = [.privateAccess, .destinationOnly]
}

/// Signals and stop signs mapped between two graph nodes, for one travel direction.
struct EdgeControls: OptionSet, Sendable, Hashable {
    let rawValue: UInt8

    init(rawValue: UInt8) { self.rawValue = rawValue }

    static let signalAtEnd = EdgeControls(rawValue: 1 << 0)
    static let stopAtEnd   = EdgeControls(rawValue: 1 << 1)
    static let signalAlong = EdgeControls(rawValue: 1 << 2)
}

/// Text a driver would read on signs for one travel direction of a road.
struct EdgeLabel: Sendable, Hashable {
    var name: String?
    var ref: String?
    var destination: String?
    var destinationRef: String?
    var exitNumber: String?

    var isEmpty: Bool {
        name == nil && ref == nil && destination == nil && destinationRef == nil && exitNumber == nil
    }
}

enum NodeBarrier: UInt8, Sendable {
    case open = 0
    case gate = 1
    case blocked = 2
}

struct GraphNode: Sendable, Equatable {
    let osmID: OSMNodeID
    let coordinate: CLLocationCoordinate2D
    let firstEdge: EdgeIndex
    let edgeCount: Int32
    let isIntersection: Bool
    let hasTrafficSignal: Bool
    let hasStopSign: Bool
    var barrier: NodeBarrier = .open

    static func == (lhs: GraphNode, rhs: GraphNode) -> Bool {
        lhs.osmID == rhs.osmID
            && lhs.coordinate.latitude == rhs.coordinate.latitude
            && lhs.coordinate.longitude == rhs.coordinate.longitude
            && lhs.firstEdge == rhs.firstEdge
            && lhs.edgeCount == rhs.edgeCount
            && lhs.isIntersection == rhs.isIntersection
            && lhs.hasTrafficSignal == rhs.hasTrafficSignal
            && lhs.hasStopSign == rhs.hasStopSign
            && lhs.barrier == rhs.barrier
    }
}

struct GraphEdge: Sendable, Equatable {
    let from: NodeIndex
    let to: NodeIndex
    let geometryRange: Range<Int32>
    let lengthMeters: Double
    let freeFlowSpeedMPS: Float
    let osmWayID: OSMNodeID
    let roadClass: RoadClass
    let attrs: EdgeAttributes
    let oncomingLanes: UInt8
    var label: Int32 = -1
    var lanes: UInt8 = 0
    var controls: EdgeControls = []

    var withoutAccessLimits: GraphEdge {
        GraphEdge(
            from: from, to: to, geometryRange: geometryRange, lengthMeters: lengthMeters,
            freeFlowSpeedMPS: freeFlowSpeedMPS, osmWayID: osmWayID, roadClass: roadClass,
            attrs: attrs.subtracting(.limitedAccess), oncomingLanes: oncomingLanes,
            label: label, lanes: lanes, controls: controls
        )
    }
}

struct GraphSpatialIndex: Sendable {
    static let cellSizeDegrees = 0.001
    static let maxCellSpanPerSegment = 1000

    static let latRange = -90.0...90.0
    static let lonRange = -180.0...180.0

    static func isIndexable(_ coord: CLLocationCoordinate2D) -> Bool {
        coord.latitude.isFinite && coord.longitude.isFinite
            && latRange.contains(coord.latitude) && lonRange.contains(coord.longitude)
    }

    struct Cell: Hashable, Sendable {
        let lat: Int
        let lon: Int
    }

    let grid: [Cell: [EdgeIndex]]

    static func cellIndex(_ degrees: Double) -> Int {
        let safe = degrees.isFinite ? min(max(degrees, lonRange.lowerBound), lonRange.upperBound) : 0
        return Int(floor(safe / cellSizeDegrees))
    }

    static func cellRange(_ a: Double, _ b: Double) -> ClosedRange<Int> {
        cellIndex(min(a, b))...cellIndex(max(a, b))
    }

    static func cellSearchRadius(forMaxDistanceMeters maxDistanceMeters: Double, atLatitude latitude: Double) -> Int {
        guard maxDistanceMeters > 0 else { return 1 }
        let metersPerDegreeLat = 111_320.0
        let cosLat = max(0.1, cos(latitude * .pi / 180))
        let metersPerCell = cellSizeDegrees * metersPerDegreeLat * cosLat
        guard metersPerCell > 0 else { return 1 }
        return max(1, Int(ceil(maxDistanceMeters / metersPerCell)))
    }
}

struct GraphSnap: Sendable, Equatable {
    let edge: EdgeIndex
    let fraction: Double
    let snapped: CLLocationCoordinate2D
    let distanceMeters: Double

    static func == (lhs: GraphSnap, rhs: GraphSnap) -> Bool {
        lhs.edge == rhs.edge
            && lhs.fraction == rhs.fraction
            && lhs.snapped.latitude == rhs.snapped.latitude
            && lhs.snapped.longitude == rhs.snapped.longitude
            && lhs.distanceMeters == rhs.distanceMeters
    }
}

struct RoadGraph: Sendable {
    let nodes: [GraphNode]
    let edges: [GraphEdge]
    let geometry: [CLLocationCoordinate2D]
    let osmToIndex: [OSMNodeID: NodeIndex]
    let snapIndex: GraphSpatialIndex
    let graphMaxSpeedMPS: Float
    var labels: [EdgeLabel] = []
    var restrictions = TurnRestrictions()

    func label(of edge: EdgeIndex) -> EdgeLabel? {
        guard edge >= 0, Int(edge) < edges.count else { return nil }
        let index = Int(edges[Int(edge)].label)
        guard index >= 0, index < labels.count else { return nil }
        return labels[index]
    }

    func isTurnBanned(from incoming: EdgeIndex, to outgoing: EdgeIndex) -> Bool {
        restrictions.advance(restrictions.rootState(for: incoming), from: incoming, to: outgoing) == nil
    }

    func outEdgeRange(of node: NodeIndex) -> Range<EdgeIndex> {
        let n = nodes[Int(node)]
        return n.firstEdge ..< (n.firstEdge + EdgeIndex(n.edgeCount))
    }

    func geometry(of edge: EdgeIndex) -> ArraySlice<CLLocationCoordinate2D> {
        guard edge >= 0, Int(edge) < edges.count else { return ArraySlice() }
        let range = edges[Int(edge)].geometryRange
        guard range.lowerBound >= 0, range.upperBound <= Int32(geometry.count),
              range.lowerBound <= range.upperBound else { return ArraySlice() }
        return geometry[Int(range.lowerBound)..<Int(range.upperBound)]
    }

    func snap(
        _ coord: CLLocationCoordinate2D,
        heading: Double? = nil,
        maxDistanceMeters: Double = 50,
        headingToleranceDegrees: Double = 50
    ) -> GraphSnap? {
        var best: GraphSnap?
        for edge in edgesNear(coord, maxDistanceMeters: maxDistanceMeters) {
            guard let candidate = project(
                coord, onto: edge, heading: heading,
                maxDistanceMeters: maxDistanceMeters, headingToleranceDegrees: headingToleranceDegrees
            ) else { continue }
            guard let current = best else { best = candidate; continue }
            let gap = candidate.distanceMeters - current.distanceMeters
            if gap < -1e-6 || (abs(gap) <= 1e-6 && candidate.edge < current.edge) { best = candidate }
        }
        return best
    }

    /// Places a trip could begin or end near `coord`, nearest first. Freeways, ramps and
    /// tunnels never qualify; stretches cut off from the main network only when nothing else does.
    func endpointCandidates(
        near coord: CLLocationCoordinate2D,
        heading: Double? = nil,
        maxDistanceMeters: Double,
        headingToleranceDegrees: Double = 50,
        spreadMeters: Double = 60,
        limit: Int = 16
    ) -> [GraphSnap] {
        let excluded: EdgeAttributes = [.isMotorway, .link, .tunnel]
        let snaps = edgesNear(coord, maxDistanceMeters: maxDistanceMeters)
            .filter { edges[Int($0)].attrs.isDisjoint(with: excluded) }
            .compactMap {
                project(
                    coord, onto: $0, heading: heading,
                    maxDistanceMeters: maxDistanceMeters, headingToleranceDegrees: headingToleranceDegrees
                )
            }
        let connected = snaps.filter { !edges[Int($0.edge)].attrs.contains(.isolated) }
        let pool = (connected.isEmpty ? snaps : connected).sorted {
            $0.distanceMeters == $1.distanceMeters ? $0.edge < $1.edge : $0.distanceMeters < $1.distanceMeters
        }
        guard let nearest = pool.first else { return [] }
        return Array(pool.prefix { $0.distanceMeters <= nearest.distanceMeters + spreadMeters }.prefix(limit))
    }

    private func edgesNear(_ coord: CLLocationCoordinate2D, maxDistanceMeters: Double) -> Set<EdgeIndex> {
        guard !edges.isEmpty, GraphSpatialIndex.isIndexable(coord) else { return [] }
        let centerLat = GraphSpatialIndex.cellIndex(coord.latitude)
        let centerLon = GraphSpatialIndex.cellIndex(coord.longitude)
        let radius = GraphSpatialIndex.cellSearchRadius(
            forMaxDistanceMeters: maxDistanceMeters,
            atLatitude: coord.latitude
        )
        var found = Set<EdgeIndex>()
        for dLat in -radius...radius {
            for dLon in -radius...radius {
                if let cell = snapIndex.grid[GraphSpatialIndex.Cell(lat: centerLat + dLat, lon: centerLon + dLon)] {
                    found.formUnion(cell)
                }
            }
        }
        return found
    }

    private func project(
        _ coord: CLLocationCoordinate2D,
        onto edge: EdgeIndex,
        heading: Double?,
        maxDistanceMeters: Double,
        headingToleranceDegrees: Double
    ) -> GraphSnap? {
        let coords = geometry(of: edge)
        guard coords.count >= 2 else { return nil }
        let base = coords.startIndex
        let total = edges[Int(edge)].lengthMeters
        var cumulative: Double = 0
        var best: GraphSnap?
        for i in 0..<(coords.count - 1) {
            let a = coords[base + i]
            let b = coords[base + i + 1]
            let segLen = RouteGeometry.haversineDistance(from: a, to: b)
            defer { cumulative += segLen }
            if let heading,
               OSMSpeedLimitService.bearingDelta(RouteGeometry.bearing(from: a, to: b), heading) > headingToleranceDegrees {
                continue
            }
            let (snapped, t, distance) = Self.projectOntoSegment(coord, a, b)
            guard distance <= maxDistanceMeters,
                  distance < (best?.distanceMeters ?? .infinity) - 1e-6 else { continue }
            let fraction = total > 0 ? min(1, max(0, (cumulative + segLen * t) / total)) : 0
            best = GraphSnap(edge: edge, fraction: fraction, snapped: snapped, distanceMeters: distance)
        }
        return best
    }

    static func projectOntoSegment(
        _ point: CLLocationCoordinate2D,
        _ a: CLLocationCoordinate2D,
        _ b: CLLocationCoordinate2D
    ) -> (snapped: CLLocationCoordinate2D, t: Double, distanceMeters: Double) {
        let cosLat = cos(point.latitude * .pi / 180)
        let px = (point.longitude - a.longitude) * cosLat
        let py = point.latitude - a.latitude
        let dx = (b.longitude - a.longitude) * cosLat
        let dy = b.latitude - a.latitude
        let segLenSq = dx * dx + dy * dy
        var t: Double = 0
        if segLenSq > 0 { t = max(0, min(1, (px * dx + py * dy) / segLenSq)) }
        let snapped = CLLocationCoordinate2D(
            latitude: a.latitude + t * (b.latitude - a.latitude),
            longitude: a.longitude + t * (b.longitude - a.longitude)
        )
        return (snapped, t, RouteGeometry.haversineDistance(from: point, to: snapped))
    }
}

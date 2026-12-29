import Foundation
import CoreLocation

/// Roads already on the phone.
struct CachedRoads: Sendable {
    let graph: RoadGraph
    /// True where every road a car can use is loaded, so a road that ends there really ends.
    let covers: @Sendable (CLLocationCoordinate2D) -> Bool

    init(graph: RoadGraph, covers: @escaping @Sendable (CLLocationCoordinate2D) -> Bool) {
        self.graph = graph
        self.covers = covers
    }

    init(graph: RoadGraph, tiles: Set<RoadTile>) {
        self.init(graph: graph, covers: { coordinate in
            let tier = RoadTier.local
            func cell(_ degrees: Double) -> Int { Int((degrees * tier.cellsPerDegree).rounded(.down)) }
            return tiles.contains(RoadTile(
                tier: tier.rawValue, row: cell(coordinate.latitude), column: cell(coordinate.longitude)
            ))
        })
    }
}

/// Where a car is on a road, in map ids that hold in any graph.
struct RoadSpot: Sendable, Equatable {
    let wayID: OSMNodeID
    let fromNode: OSMNodeID
    let toNode: OSMNodeID
    let fraction: Double

    init(wayID: OSMNodeID, fromNode: OSMNodeID, toNode: OSMNodeID, fraction: Double) {
        self.wayID = wayID
        self.fromNode = fromNode
        self.toNode = toNode
        self.fraction = fraction
    }

    init(_ position: RoadPosition) {
        self.init(
            wayID: position.wayID, fromNode: position.fromNode,
            toNode: position.toNode, fraction: position.fraction
        )
    }

    func edge(in graph: RoadGraph) -> EdgeIndex? {
        guard let from = graph.osmToIndex[fromNode], let to = graph.osmToIndex[toNode] else { return nil }
        return graph.outEdgeRange(of: from).first {
            let edge = graph.edges[Int($0)]
            return edge.to == to && edge.osmWayID == wayID
        }
    }
}

@MainActor
protocol CachedRoadProviding: AnyObject {
    /// Roads around the car and along the route ahead. Never touches the network.
    func cachedRoads(
        near coordinate: CLLocationCoordinate2D,
        along route: [CLLocationCoordinate2D]
    ) async -> CachedRoads?
}

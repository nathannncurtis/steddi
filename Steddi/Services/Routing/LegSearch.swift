import Foundation
import CoreLocation

/// Solves a multi-stop trip one leg at a time. Every leg after the first starts from the exact
/// spot and direction the previous leg ended on.
enum LegSearch {

    private static let maxDelayPerJunctionSeconds: Double = 45

    static func solve(
        stops: [CLLocationCoordinate2D],
        in graph: RoadGraph,
        search: AStarSearch,
        cost: SearchCost
    ) -> [SearchResult]? {
        guard stops.count >= 2 else { return nil }
        var legs: [SearchResult] = []
        for stop in stops.dropFirst() {
            let origin: SearchEndpoint
            if let previous = legs.last, let edge = previous.edgePath.last {
                origin = .continuing(edge: edge, fraction: previous.endFraction)
            } else {
                origin = .coordinate(stops[0])
            }
            guard let leg = search.search(from: origin, to: .coordinate(stop), in: graph, cost: cost),
                  !leg.edgePath.isEmpty else { return nil }
            legs.append(leg)
        }
        return legs
    }

    /// Time lost to turns, signals and stop signs, on top of driving at the speed limit.
    static func delaySeconds(_ legs: [SearchResult], in graph: RoadGraph) -> TimeInterval {
        let model = DefaultCostModel()
        let path = legs.flatMap(\.edgePath)
        var seconds: TimeInterval = 0
        for (index, edgeIndex) in path.enumerated() {
            let edge = graph.edges[Int(edgeIndex)]
            if edge.controls.contains(.signalAlong) { seconds += model.weights.trafficSignalPenalty }
            guard index > 0, path[index - 1] != edgeIndex else { continue }
            let incoming = graph.edges[Int(path[index - 1])]
            let delay = model.turnCost(from: incoming, to: edge, at: graph.nodes[Int(incoming.to)], in: graph)
            seconds += min(delay, maxDelayPerJunctionSeconds)
        }
        return seconds
    }
}

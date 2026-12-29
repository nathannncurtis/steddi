import Foundation
import CoreLocation

/// Finds the roads under a finished line. The road cache's matcher conforms.
protocol RoadLineMatching: Sendable {
    func match(_ line: [CLLocationCoordinate2D], in graph: RoadGraph) -> RoadMatch?
}

/// Real turns for a line that carries none: recorded drives, planned routes and routes saved earlier.
@MainActor
struct SavedRouteTurns {
    private let roads: any RoadLookup
    private let matcher: any RoadLineMatching

    init(roads: any RoadLookup, matcher: any RoadLineMatching) {
        self.roads = roads
        self.matcher = matcher
    }

    /// Nil until the roads along the line are cached, or when the line does not follow them;
    /// the caller then keeps the turns it has. Never downloads.
    func maneuvers(along line: [CLLocationCoordinate2D]) async -> [Maneuver]? {
        guard line.count >= 2, let graph = await roads.roads(along: line, download: false) else { return nil }
        let matcher = self.matcher
        return await Task.detached(priority: .userInitiated) {
            matcher.match(line, in: graph).flatMap { Self.maneuvers(from: $0, in: graph, line: line) }
        }.value
    }

    nonisolated static func maneuvers(
        from match: RoadMatch,
        in graph: RoadGraph,
        line: [CLLocationCoordinate2D]
    ) -> [Maneuver]? {
        let doubtful = match.offRoadMeters + match.uncertainMeters
        guard doubtful <= max(150, match.distanceMeters * 0.1) else { return nil }
        return RoadTurnBuilder.maneuvers(along: RoadPath(match, in: graph), in: graph, line: line)
    }
}

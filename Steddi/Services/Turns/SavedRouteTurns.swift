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

    static var live: SavedRouteTurns {
        SavedRouteTurns(roads: RoadAheadCache.shared, matcher: RoadLineMatcher())
    }

    /// Fetches the roads along a saved route and stores the turns they give it. Without them the
    /// route keeps the turns it has, and its next drive looks again.
    func update(_ route: Route) async {
        guard route.roadTurnsVersion != SavedStep.roadTurns, let context = route.modelContext else { return }
        let id = route.id
        let encoded = route.encodedPolyline
        guard let found = await maneuvers(
            along: PolylineEncoder.decode(encoded, precision: 6), download: true
        ) else { return }
        // The route may have been deleted or redrawn while its roads were loading.
        guard let saved = NavigationStateManager.fetchLiveRoute(id: id, in: context),
              saved.encodedPolyline == encoded else { return }
        saved.useRoadTurns(found)
    }

    /// Nil until the roads along the line are cached, or when the line does not follow them;
    /// the caller then keeps the turns it has.
    func maneuvers(along line: [CLLocationCoordinate2D], download: Bool = false) async -> [Maneuver]? {
        guard line.count >= 2, let graph = await roads.roads(along: line, download: download) else { return nil }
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

import Foundation
import CoreLocation

/// The roads kept on the phone, as a drive uses them.
@MainActor
protocol DriveRoadSource: RoadLookup, CachedRoadProviding {
    func follow(_ line: [CLLocationCoordinate2D])
    func stop()
    func position(for location: CLLocation) -> RoadPosition?
}

extension RoadAheadCache: DriveRoadSource {
    func cachedRoads(
        near coordinate: CLLocationCoordinate2D,
        along route: [CLLocationCoordinate2D]
    ) async -> CachedRoads? {
        roads(near: coordinate, radiusMeters: RoadMatcher.Tuning.reachMax)
            .map { CachedRoads(graph: $0, tiles: loadedTiles) }
    }
}

extension RoadLineMatcher: RoadLineMatching {}

/// The road the car was last surely on, and the way it was going.
struct RoadSighting {
    let name: String
    let heading: Double
    let coordinate: CLLocationCoordinate2D
    let at: Date
}

/// The roads around one drive: where the car is on them, which of them the route takes, and the
/// way back to it.
@MainActor
final class DriveRoads {

    enum FoundTurns {
        case notCached
        /// The line does not follow the roads closely enough to say.
        case unclear
        case turns([Maneuver])
    }

    private static let behindMeters = 1_500.0
    private static let aheadMeters = 30_000.0
    private static let sampleMeters = 100.0
    private static let movingMPS = 2.5

    private let source: DriveRoadSource
    private let rerouter: OfflineRerouter
    private var line: [CLLocationCoordinate2D] = []
    private var cumulative: [Double] = []
    private var checkedTiles: Set<RoadTile> = []
    private var covered: ClosedRange<Double>?
    private(set) var position: RoadPosition?
    private(set) var sighting: RoadSighting?
    private var movingCourse: Double?
    private(set) var trackTask: Task<Void, Never>?

    init(source: DriveRoadSource) {
        self.source = source
        rerouter = OfflineRerouter(roads: source)
    }

    func follow(_ line: [CLLocationCoordinate2D]) {
        trackTask?.cancel()
        trackTask = nil
        self.line = line
        cumulative = RouteGeometry.cumulativeDistances(line)
        checkedTiles = []
        covered = nil
        source.follow(line)
    }

    func stop() {
        follow([])
        position = nil
        sighting = nil
        movingCourse = nil
        source.stop()
    }

    func name(of position: RoadPosition) -> String? {
        let label = source.roads(near: position.coordinate, radiusMeters: RoadMatcher.Tuning.reachMax)?
            .label(of: position.edge)
        return label?.name ?? label?.ref
    }

    /// Call once per fix, before guidance sees it.
    func read(_ fix: CLLocation) -> RoadReading {
        position = source.position(for: fix)
        let graph = source.roads(near: fix.coordinate, radiusMeters: RoadMatcher.Tuning.reachMax)
        if fix.speed >= Self.movingMPS, fix.course >= 0 { movingCourse = fix.course }
        if let graph, let name = name(in: graph), let movingCourse {
            sighting = RoadSighting(name: name, heading: movingCourse, coordinate: fix.coordinate, at: fix.timestamp)
        }
        return RoadReading(position: position, graph: graph)
    }

    /// Nil unless the match is strong and on a real road, not a parking lot or a driveway.
    private func name(in graph: RoadGraph) -> String? {
        guard let position, position.confidence >= NavigationEngine.placementConfidence,
              let node = graph.osmToIndex[position.fromNode],
              let edge = graph.outEdgeRange(of: node).first(where: {
                  graph.edges[Int($0)].osmWayID == position.wayID
              }) else { return nil }
        let roadClass = graph.edges[Int(edge)].roadClass
        guard roadClass != .service, roadClass != .unknown else { return nil }
        let label = graph.label(of: edge)
        return [label?.name, label?.ref].compactMap { $0 }.first { !$0.isEmpty }
    }

    /// Lays the route out on its roads each time more of them are loaded.
    func trackRoute(around along: Double, whenReady: @escaping (RouteRoadTrack) -> Void) {
        guard trackTask == nil, source.loadedTiles != checkedTiles else { return }
        checkedTiles = source.loadedTiles
        guard let held = heldStretch(around: along), let graph = held.graph else { return }
        if let covered, covered.contains(held.range.lowerBound), covered.contains(held.range.upperBound) { return }
        let line = self.line
        let part = Self.slice(line, cumulative: cumulative, held.range)
        guard part.count >= 2 else { return }
        trackTask = Task { [weak self] in
            let track = await Task.detached(priority: .userInitiated) { () -> RouteRoadTrack? in
                guard let match = RoadLineMatcher().match(part, in: graph) else { return nil }
                let track = RouteRoadTrack(polyline: line, match: match, graph: graph, from: held.range.lowerBound)
                return track.isMatched ? track : nil
            }.value
            guard let self, !Task.isCancelled else { return }
            self.trackTask = nil
            guard let track else { return }
            self.covered = held.range
            whenReady(track)
        }
    }

    /// Never downloads.
    func turns(along line: [CLLocationCoordinate2D]) async -> FoundTurns {
        guard let graph = await source.roads(along: line, download: false) else { return .notCached }
        let turns = await Task.detached(priority: .utility) {
            RoadLineMatcher().match(line, in: graph).flatMap {
                SavedRouteTurns.maneuvers(from: $0, in: graph, line: line)
            }
        }.value
        return turns.map(FoundTurns.turns) ?? .unclear
    }

    func wayBack(_ request: WayBackRequest) async -> WayBack? {
        await rerouter.wayBack(request)
    }

    private func heldStretch(around along: Double) -> (range: ClosedRange<Double>, graph: RoadGraph?)? {
        guard line.count >= 2, let total = cumulative.last, total > 0 else { return nil }
        func roads(at distance: Double) -> RoadGraph? {
            RouteGeometry.coordinate(atDistance: distance, polyline: line, cumulative: cumulative)
                .flatMap { source.roads(near: $0, radiusMeters: RoadLineMatcher.spacing) }
        }
        let here = min(max(0, along), total)
        guard let graph = roads(at: here) else { return nil }
        var start = here
        var end = here
        while start > max(0, here - Self.behindMeters) {
            let next = max(0, start - Self.sampleMeters)
            guard roads(at: next) != nil else { break }
            start = next
        }
        while end < min(total, here + Self.aheadMeters) {
            let next = min(total, end + Self.sampleMeters)
            guard roads(at: next) != nil else { break }
            end = next
        }
        return start < end ? (start...end, graph) : nil
    }

    private static func slice(
        _ line: [CLLocationCoordinate2D], cumulative: [Double], _ range: ClosedRange<Double>
    ) -> [CLLocationCoordinate2D] {
        func point(_ distance: Double) -> [CLLocationCoordinate2D] {
            RouteGeometry.coordinate(atDistance: distance, polyline: line, cumulative: cumulative).map { [$0] } ?? []
        }
        let inside = line.indices.filter { cumulative[$0] > range.lowerBound && cumulative[$0] < range.upperBound }
        return point(range.lowerBound) + inside.map { line[$0] } + point(range.upperBound)
    }
}

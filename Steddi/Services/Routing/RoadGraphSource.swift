import Foundation
import CoreLocation
import Observation

/// Supplies the road graph around a trip: from memory, then disk, then a download of only the
/// tiles that are missing.
@Observable
@MainActor
final class RoadGraphSource {

    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private(set) var isLoading = false
    private(set) var graph: RoadGraph?

    private var graphTiles: Set<RoadTile> = []
    private var graphFetchedAt = Date.distantPast
    private var loadGeneration = 0

    private let transport: Transport
    private let cache: RoadDataCache
    private let now: () -> Date
    private let queue: OverpassQueue?
    private let refusals: OverpassRefusals?

    init(
        transport: @escaping Transport = { try await URLSession.shared.data(for: $0) },
        cacheDirectory: URL? = nil,
        now: @escaping () -> Date = { Date() },
        queue: OverpassQueue? = nil,
        refusals: OverpassRefusals? = nil
    ) {
        self.transport = transport
        self.queue = queue
        self.refusals = refusals
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        cache = RoadDataCache(directory: cacheDirectory ?? caches.appendingPathComponent("RoadGraphs", isDirectory: true))
        self.now = now
    }

    /// - Parameter seeds: Known routes for the trip; roads near them load along with those near the stops.
    @discardableResult
    func load(
        stops: [CLLocationCoordinate2D],
        seeds: [[CLLocationCoordinate2D]] = []
    ) async -> RoadGraph? {
        guard stops.count >= 2 else { return nil }
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        defer {
            if generation == loadGeneration { isLoading = false }
        }

        guard let tiles = await Task.detached(priority: .userInitiated, operation: {
            RoadTiles.covering(stops: stops, seeds: seeds)
        }).value else { return nil }

        let date = now()
        if let graph, graphTiles.isSuperset(of: tiles.needed),
           date.timeIntervalSince(graphFetchedAt) < RoadDataCache.timeToLive {
            return graph
        }

        guard let loaded = await Self.loadGraph(
            stops: stops, needed: tiles.needed, fetched: tiles.fetched, cache: cache, transport: transport,
            queue: queue, refusals: refusals, now: date
        ), generation == loadGeneration else { return nil }
        graph = loaded.graph
        graphTiles = loaded.tiles
        graphFetchedAt = loaded.fetchedAt
        return loaded.graph
    }

    // MARK: - Loading

    private struct Loaded: Sendable {
        let graph: RoadGraph
        let tiles: Set<RoadTile>
        let fetchedAt: Date
    }

    private nonisolated static func loadGraph(
        stops: [CLLocationCoordinate2D],
        needed: Set<RoadTile>,
        fetched: Set<RoadTile>,
        cache: RoadDataCache,
        transport: Transport,
        queue: OverpassQueue?,
        refusals: OverpassRefusals?,
        now: Date
    ) async -> Loaded? {
        if let saved = await offMain({ cache.graph(for: needed, now: now) }) {
            return Loaded(graph: saved.graph, tiles: needed, fetchedAt: saved.fetchedAt)
        }

        var downloads = await offMain { cache.downloads(covering: needed, now: now) }
        let covered = downloads.reduce(into: Set<RoadTile>()) { $0.formUnion($1.tiles) }
        var fresh: (raw: Data, tiles: Set<RoadTile>)?
        if !needed.isSubset(of: covered) {
            let wanted = fetched.union(needed).subtracting(covered)
            let query = RoadTiles.overpassQuery(for: wanted)
            guard let result = await download(
                query: query, acceptsNoRoads: !downloads.isEmpty, transport: transport,
                queue: queue, refusals: refusals, now: now
            ) else {
                return await offMain { expiredGraph(needed: needed, cache: cache, now: now) }
            }
            downloads.insert(.init(fetchedAt: now, tiles: wanted, roads: result.roads), at: 0)
            fresh = (result.raw, wanted)
        }

        let combined = downloads
        let newlyFetched = fresh
        return await offMain {
            let graph = RoadGraphBuilder.buildGraph(from: OverpassGraphResponse(combining: combined.map(\.roads)))
            guard reachesEnds(of: stops, in: graph) else { return nil }
            let fetchedAt = combined.map(\.fetchedAt).min() ?? now
            if let newlyFetched { cache.save(raw: newlyFetched.raw, tiles: newlyFetched.tiles, fetchedAt: now) }
            cache.save(graph, for: needed, fetchedAt: fetchedAt)
            let tiles = combined.reduce(into: Set<RoadTile>()) { $0.formUnion($1.tiles) }
            return Loaded(graph: graph, tiles: tiles, fetchedAt: fetchedAt)
        }
    }

    private nonisolated static func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await Task.detached(priority: .userInitiated, operation: work).value
    }

    private nonisolated static func expiredGraph(needed: Set<RoadTile>, cache: RoadDataCache, now: Date) -> Loaded? {
        if let saved = cache.graph(for: needed, now: now, allowExpired: true) {
            return Loaded(graph: saved.graph, tiles: needed, fetchedAt: saved.fetchedAt)
        }
        let downloads = cache.downloads(covering: needed, now: now, allowExpired: true)
        let tiles = downloads.reduce(into: Set<RoadTile>()) { $0.formUnion($1.tiles) }
        guard needed.isSubset(of: tiles), let oldest = downloads.map(\.fetchedAt).min() else { return nil }
        let graph = RoadGraphBuilder.buildGraph(from: OverpassGraphResponse(combining: downloads.map(\.roads)))
        return Loaded(graph: graph, tiles: tiles, fetchedAt: oldest)
    }

    private nonisolated static func reachesEnds(of stops: [CLLocationCoordinate2D], in graph: RoadGraph) -> Bool {
        let reach = AStarSearch().snapMaxDistanceMeters
        return stops.allSatisfy { !graph.endpointCandidates(near: $0, maxDistanceMeters: reach).isEmpty }
    }

    // MARK: - Network

    /// One request at a time through `queue`, skipping servers that `refusals` says are resting.
    nonisolated static func download(
        query: String,
        acceptsNoRoads: Bool,
        transport: Transport,
        queue: OverpassQueue? = nil,
        refusals: OverpassRefusals? = nil,
        now: Date = Date()
    ) async -> (raw: Data, roads: OverpassGraphResponse)? {
        await queue?.enter()
        let result = await request(
            query: query, acceptsNoRoads: acceptsNoRoads, transport: transport, refusals: refusals, now: now
        )
        await queue?.leave()
        return result
    }

    private nonisolated static func request(
        query: String,
        acceptsNoRoads: Bool,
        transport: Transport,
        refusals: OverpassRefusals?,
        now: Date
    ) async -> (raw: Data, roads: OverpassGraphResponse)? {
        guard let encoded = formURLEncoded(query) else { return nil }
        let body = Data("data=\(encoded)".utf8)

        for endpoint in endpoints {
            guard let url = URL(string: endpoint) else { continue }
            if let refusals, await refusals.isResting(endpoint, at: now) { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.setValue(OverpassEndpoints.userAgent, forHTTPHeaderField: "User-Agent")
            request.httpBody = body
            request.timeoutInterval = requestTimeout

            do {
                let (data, response) = try await transport(request)
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    // Only 400 is about the query itself; the rest are one server's refusal.
                    if http.statusCode == 400 { return nil }
                    await refusals?.note(http, from: endpoint, at: now)
                    continue
                }
                let roads = try JSONDecoder().decode(OverpassGraphResponse.self, from: data)
                guard !roads.wasCutShort, acceptsNoRoads || roads.elements.contains(where: { $0.type == "way" }) else {
                    continue
                }
                return (data, roads)
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled { return nil }
            }
        }
        return nil
    }

    nonisolated static func formURLEncoded(_ string: String) -> String? {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._")
        return string.addingPercentEncoding(withAllowedCharacters: allowed)
    }

    nonisolated static let endpoints = OverpassEndpoints.all
    private nonisolated static let requestTimeout: TimeInterval = 60
}

extension OverpassGraphResponse {

    /// Overpass reports a query it had to abandon in `remark`, with status 200 and partial data.
    var wasCutShort: Bool {
        remark?.lowercased().contains("runtime error") ?? false
    }

    /// Joins downloads that may overlap; the first copy of an element wins.
    init(combining parts: [OverpassGraphResponse]) {
        if parts.count == 1 {
            self = parts[0]
            return
        }
        struct Key: Hashable {
            let type: String
            let id: Int64
        }
        var seen = Set<Key>()
        self.init(elements: parts.flatMap(\.elements).filter { seen.insert(Key(type: $0.type, id: $0.id)).inserted })
    }
}

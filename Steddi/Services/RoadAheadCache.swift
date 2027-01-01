import Foundation
import CoreLocation

struct OverpassRoadSource: RoadTileSource {
    let transport: RoadGraphSource.Transport
    let queue: OverpassQueue?
    let refusals: OverpassRefusals?

    func roads(for tiles: Set<RoadTile>) async -> RoadTileData? {
        // Small tiles in open country truly hold no roads; refusing that answer would hold up every later piece.
        let mayBeEmpty = tiles.allSatisfy { $0.tier != RoadTier.arterial.rawValue }
        guard !tiles.isEmpty, let found = await RoadGraphSource.download(
            query: RoadTiles.overpassQuery(for: tiles), acceptsNoRoads: mayBeEmpty,
            transport: transport, queue: queue, refusals: refusals, now: Date()
        ) else { return nil }
        return RoadTileData(tiles: tiles, raw: found.raw, roads: found.roads)
    }
}

enum RoadBand {
    static let meters = 350.0
    static let doorstepMeters = 250.0
    static let sampleSpacing = 250.0
    static let tiers: [RoadTier] = [.arterial, .connector, .local]
    private static let metersPerDegree = 111_195.0

    static func tiles(around point: CLLocationCoordinate2D, meters: Double, tier: RoadTier) -> Set<RoadTile> {
        guard GraphSpatialIndex.isIndexable(point) else { return [] }
        let latReach = meters / metersPerDegree
        let lonReach = latReach / max(0.1, cos(point.latitude * .pi / 180))
        let scale = tier.cellsPerDegree
        func cell(_ degrees: Double) -> Int { Int((degrees * scale).rounded(.down)) }
        var tiles = Set<RoadTile>()
        for row in cell(point.latitude - latReach)...cell(point.latitude + latReach) {
            for column in cell(point.longitude - lonReach)...cell(point.longitude + lonReach) {
                tiles.insert(RoadTile(tier: tier.rawValue, row: row, column: column))
            }
        }
        return tiles
    }

    static func tiles(near point: CLLocationCoordinate2D) -> Set<RoadTile> {
        tiers.reduce(into: Set<RoadTile>()) { $0.formUnion(tiles(around: point, meters: meters, tier: $1)) }
    }

    static func doorstepTiles(near point: CLLocationCoordinate2D) -> Set<RoadTile> {
        tiles(around: point, meters: doorstepMeters, tier: .doorstep)
    }

    static func tiles(along line: [CLLocationCoordinate2D], withEnds: Bool) -> Set<RoadTile> {
        var tiles = samples(along: line).reduce(into: Set<RoadTile>()) { $0.formUnion(self.tiles(near: $1)) }
        if withEnds, let first = line.first, let last = line.last {
            tiles.formUnion(doorstepTiles(near: first))
            tiles.formUnion(doorstepTiles(near: last))
        }
        return tiles
    }

    static func samples(along line: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
        guard var last = line.first else { return [] }
        var out = [last]
        for point in line.dropFirst() {
            let pieces = max(1, Int((RouteGeometry.haversineDistance(from: last, to: point) / sampleSpacing).rounded(.up)))
            for piece in 1...pieces {
                out.append(RouteGeometry.interpolate(from: last, to: point, t: Double(piece) / Double(pieces)))
            }
            last = point
        }
        return out
    }
}

/// The whole trip's roads go to disk in short pieces, nearest first; memory holds only the part around and ahead of the car.
@MainActor
final class RoadAheadCache: RoadLookup {
    typealias RouteFinder = @Sendable (CLLocationCoordinate2D, CLLocationCoordinate2D) async -> [CLLocationCoordinate2D]?

    static let shared = RoadAheadCache()
    /// Everything saved about roads for a drive is in here, and is erased with it.
    nonisolated static let folder = URL.cachesDirectory.appending(path: "RoadAhead", directoryHint: .isDirectory)

    nonisolated static let pieceMeters = 6_000.0
    static let behindMeters = 1_500.0
    static let aheadShare = 0.3
    static let aheadMinMeters = 8_000.0
    static let aheadMaxMeters = 30_000.0
    static let strayAheadMeters = 3_000.0
    static let strayStepMeters = 500.0
    static let maxDiskBytes = 200 * 1024 * 1024
    static let firstWait: TimeInterval = 15
    static let longestWait: TimeInterval = 120
    static let checkEvery: TimeInterval = 2

    private struct Piece {
        let start: Double
        let end: Double
        let tiles: Set<RoadTile>
    }

    private(set) var graph: RoadGraph?
    private(set) var loadedTiles: Set<RoadTile> = []
    /// Requests to the public map servers, which are asked only for what the hosted road files lack.
    private(set) var serverRequests = 0

    private let sources: [any RoadTileSource]
    private let store: RoadDataCache
    private let now: () -> Date
    private let routeFinder: RouteFinder
    private let networkReturns: @MainActor () -> Int

    private var line: [CLLocationCoordinate2D] = []
    private var cumulative: [Double] = []
    private var pieces: [Piece] = []
    private var along: Double?
    private var stray: Set<RoadTile> = []
    private var strayFrom: CLLocationCoordinate2D?

    private var saved: [RoadTile: Date]?
    private var task: Task<Void, Never>?
    private var generation = 0
    private var erases = 0
    private var failures = 0
    private var nextAttempt = Date.distantPast
    private var returnsAtFailure = 0
    private var lastCheck = Date.distantPast
    private var live = LiveRoadMatcher()

    init(
        sources: [any RoadTileSource]? = nil,
        directory: URL? = nil,
        now: @escaping () -> Date = { Date() },
        routeFinder: RouteFinder? = nil,
        networkReturns: (@MainActor () -> Int)? = nil
    ) {
        let servers: any RoadTileSource = OverpassRoadSource(
            transport: { try await URLSession.shared.data(for: $0) }, queue: .shared, refusals: .shared
        )
        // Steddi's own road files answer first when the app was built with their address.
        let files: [any RoadTileSource] = RoadFiles.shared.map { [$0] } ?? []
        self.sources = sources ?? files + [servers]
        store = RoadDataCache(directory: directory ?? Self.folder, maxFiles: nil)
        self.now = now
        self.routeFinder = routeFinder ?? { start, end in
            guard let route = try? await DirectionsService().fetchRoute(from: start, to: end) else { return nil }
            return PolylineEncoder.decode(route.encodedPolyline, precision: 6)
        }
        self.networkReturns = networkReturns ?? { NetworkReturns.shared.count }
    }

    func follow(_ line: [CLLocationCoordinate2D]) {
        task?.cancel()
        task = nil
        generation += 1
        self.line = line.count >= 2 ? line : []
        cumulative = RouteGeometry.cumulativeDistances(self.line)
        pieces = Self.pieces(of: self.line, cumulative: cumulative)
        along = self.line.isEmpty ? nil : 0
        stray = []
        strayFrom = nil
        failures = 0
        nextAttempt = .distantPast
        wake()
    }

    /// For a drive with no route. Off that line, roads load ahead of the car along its course.
    func follow(from start: CLLocationCoordinate2D, to end: CLLocationCoordinate2D) async {
        follow([])
        let asked = generation
        guard let route = await routeFinder(start, end), asked == generation, route.count >= 2 else { return }
        follow(route)
    }

    func stop() {
        follow([])
        task?.cancel()
        task = nil
        graph = nil
        loadedTiles = []
        live.reset()
    }

    /// Drops every road, on disk too. A download still on its way is not kept.
    func forget() async {
        stop()
        erases += 1
        saved = [:]
        await removeFiles()
    }

    private func removeFiles() async {
        let directory = store.directory
        await Task.detached(priority: .userInitiated) {
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            for file in files { try? FileManager.default.removeItem(at: file) }
        }.value
    }

    func moved(to coordinate: CLLocationCoordinate2D, course: Double?) {
        var onLine = false
        if line.count >= 2, CommuteRouteCheck.distance(from: coordinate, to: line) <= RoadBand.meters {
            along = RouteGeometry.alongDistance(of: coordinate, polyline: line, cumulative: cumulative)
            onLine = true
        }
        if onLine {
            stray = []
            strayFrom = nil
        } else if strayFrom.map({ RouteGeometry.haversineDistance(from: $0, to: coordinate) >= Self.strayStepMeters }) ?? true {
            var reach = [coordinate]
            if let course, course >= 0 {
                reach.append(RouteGeometry.offsetCoordinate(coordinate, distanceMeters: Self.strayAheadMeters, bearingDegrees: course))
            }
            stray = reach.count == 2 ? RoadBand.tiles(along: reach, withEnds: false) : RoadBand.tiles(near: coordinate)
            strayFrom = coordinate
            lastCheck = .distantPast
        }
        guard now().timeIntervalSince(lastCheck) >= Self.checkEvery else { return }
        wake()
    }

    /// Nil when no roads are held here or none is within reach.
    func position(for location: CLLocation) -> RoadPosition? {
        guard location.horizontalAccuracy >= 0 else { return nil }
        moved(to: location.coordinate, course: location.course >= 0 ? location.course : nil)
        guard let graph = roads(near: location.coordinate, radiusMeters: RoadMatcher.Tuning.reachMax) else {
            live.reset()
            return nil
        }
        return live.update(RoadFix(
            coordinate: location.coordinate,
            accuracy: location.horizontalAccuracy,
            timestamp: location.timestamp,
            speed: location.speed >= 0 ? location.speed : nil,
            course: location.course >= 0 ? location.course : nil
        ), on: graph)
    }

    func roads(near coordinate: CLLocationCoordinate2D, radiusMeters: Double) -> RoadGraph? {
        guard let graph else { return nil }
        let needed = RoadBand.tiers.reduce(into: Set<RoadTile>()) {
            $0.formUnion(RoadBand.tiles(around: coordinate, meters: radiusMeters, tier: $1))
        }
        return !needed.isEmpty && needed.isSubset(of: loadedTiles) ? graph : nil
    }

    func roads(along line: [CLLocationCoordinate2D], download: Bool) async -> RoadGraph? {
        guard line.count >= 2 else { return nil }
        let cumulative = RouteGeometry.cumulativeDistances(line)
        let pieces = Self.pieces(of: line, cumulative: cumulative)
        let needed = pieces.reduce(into: Set<RoadTile>()) { $0.formUnion($1.tiles) }
        await loadIndex()
        if download {
            for piece in pieces {
                let missing = piece.tiles.filter { !isFresh($0) }
                if !missing.isEmpty, await fetch(missing) == false { break }
            }
        }
        guard needed.allSatisfy({ saved?[$0] != nil }) else { return nil }
        guard let built = await build(needed), needed.isSubset(of: built.tiles) else { return nil }
        return built.graph
    }

    /// Saves roads for a trip that is not being driven. False when some of them did not come.
    func keep(_ tiles: Set<RoadTile>) async -> Bool {
        await loadIndex()
        let missing = tiles.filter { !isFresh($0) }
        return missing.isEmpty ? true : await fetch(missing)
    }

    private static func pieces(of line: [CLLocationCoordinate2D], cumulative: [Double]) -> [Piece] {
        guard line.count >= 2, let total = cumulative.last, total > 0 else { return [] }
        let count = max(1, Int((total / pieceMeters).rounded(.up)))
        var pieces: [Piece] = []
        for index in 0..<count {
            let start = total * Double(index) / Double(count), end = total * Double(index + 1) / Double(count)
            var part: [CLLocationCoordinate2D] = []
            if let first = RouteGeometry.coordinate(atDistance: start, polyline: line, cumulative: cumulative) {
                part.append(first)
            }
            part += line.indices.filter { cumulative[$0] > start && cumulative[$0] < end }.map { line[$0] }
            if let last = RouteGeometry.coordinate(atDistance: end, polyline: line, cumulative: cumulative) {
                part.append(last)
            }
            var tiles = RoadBand.tiles(along: part, withEnds: false)
            if index == 0 { tiles.formUnion(RoadBand.doorstepTiles(near: line[0])) }
            if index == count - 1 { tiles.formUnion(RoadBand.doorstepTiles(near: line[line.count - 1])) }
            pieces.append(Piece(start: start, end: end, tiles: tiles))
        }
        return pieces
    }

    private func isFresh(_ tile: RoadTile) -> Bool {
        saved?[tile].map { now().timeIntervalSince($0) < RoadDataCache.timeToLive } ?? false
    }

    private func plan() -> (window: Set<RoadTile>, order: [Set<RoadTile>]) {
        var window = stray
        var order: [Set<RoadTile>] = stray.isEmpty ? [] : [stray]
        guard let along, let total = cumulative.last, !pieces.isEmpty else { return (window, order) }
        let ahead = min(Self.aheadMaxMeters, max(Self.aheadMinMeters, total * Self.aheadShare))
        for piece in pieces where piece.end >= along - Self.behindMeters && piece.start <= along + ahead {
            window.formUnion(piece.tiles)
        }
        let here = pieces.firstIndex { $0.end >= along } ?? pieces.count - 1
        order += pieces[here...].map(\.tiles)
        order += pieces[..<here].reversed().map(\.tiles)
        return (window, order)
    }

    /// Waits for the work in hand, for callers that need its result.
    func settle() async {
        if let task { await task.value }
    }

    private func wake() {
        lastCheck = now()
        guard task == nil else { return }
        let generation = self.generation
        task = Task { [weak self] in
            await self?.advance(generation)
            guard let self, self.generation == generation else { return }
            self.task = nil
        }
    }

    private func advance(_ generation: Int) async {
        await loadIndex()
        while generation == self.generation, !Task.isCancelled {
            let wanted = plan()
            let held = wanted.window.filter { saved?[$0] != nil }
            if held != loadedTiles {
                let built = held.isEmpty ? nil : await build(held)
                guard generation == self.generation else { return }
                graph = built?.graph
                loadedTiles = built.map { held.intersection($0.tiles) } ?? []
                // Files the store has since removed are no longer on disk.
                for tile in held.subtracting(loadedTiles) { saved?[tile] = nil }
            }
            guard let next = wanted.order.first(where: { tiles in tiles.contains { !isFresh($0) } }) else { return }
            guard now() >= nextAttempt || networkReturns() != returnsAtFailure else { return }
            if await fetch(next.filter { !isFresh($0) }) {
                failures = 0
            } else {
                failures += 1
                nextAttempt = now().addingTimeInterval(min(Self.longestWait, Self.firstWait * pow(2, Double(failures - 1))))
                returnsAtFailure = networkReturns()
                return
            }
        }
    }

    private func fetch(_ tiles: Set<RoadTile>) async -> Bool {
        let asked = erases
        var remaining = tiles
        for source in sources where !remaining.isEmpty {
            if source is OverpassRoadSource { serverRequests += 1 }
            guard let data = await source.roads(for: remaining), !data.tiles.isDisjoint(with: remaining) else { continue }
            guard asked == erases else { return false }
            let time = now()
            let store = self.store
            let isSaved = await Task.detached(priority: .utility) { () -> Bool in
                store.save(raw: data.raw, tiles: data.tiles, fetchedAt: time)
                return store.savedFiles().contains { $0.tiles == data.tiles && abs($0.fetchedAt.timeIntervalSince(time)) < 1 }
            }.value
            guard asked == erases else {
                await removeFiles()
                return false
            }
            // On a full phone nothing is written; counting it as fetched would download it again at once, forever.
            guard isSaved else { return false }
            for tile in data.tiles { saved?[tile] = time }
            remaining.subtract(data.tiles)
        }
        if remaining.count < tiles.count { await trim(to: Self.maxDiskBytes, givingUp: .savedRoutes) }
        guard asked == erases else {
            await removeFiles()
            return false
        }
        return remaining.isEmpty
    }

    private func build(_ tiles: Set<RoadTile>) async -> (graph: RoadGraph, tiles: Set<RoadTile>)? {
        let store = self.store
        let time = now()
        return await Task.detached(priority: .userInitiated) { () -> (graph: RoadGraph, tiles: Set<RoadTile>)? in
            let downloads = store.downloads(covering: tiles, now: time, allowExpired: true)
            guard !downloads.isEmpty else { return nil }
            let graph = RoadGraphBuilder.buildGraph(from: OverpassGraphResponse(combining: downloads.map(\.roads)))
            return (graph, downloads.reduce(into: Set<RoadTile>()) { $0.formUnion($1.tiles) })
        }.value
    }

    private func loadIndex() async {
        guard saved == nil else { return }
        let store = self.store
        let found = await Task.detached(priority: .userInitiated) { RoadShelf.newestCopies(in: store.savedFiles()) }.value
        if saved == nil { saved = found }
    }

    /// Gives up roads nobody planned for. False when what is left still reaches the limit.
    func makeRoom(under limit: Int) async -> Bool {
        await trim(to: limit, givingUp: .unplanned) < limit
    }

    @discardableResult
    private func trim(to limit: Int, givingUp most: RoadShelf.Need) async -> Int {
        let store = self.store
        let driving = pieces.reduce(into: stray) { $0.formUnion($1.tiles) }
        let (removed, bytes) = await Task.detached(priority: .utility) { () -> (Set<RoadTile>, Int) in
            let removed = RoadShelf.trim(store, to: limit, driving: driving, givingUp: most)
            return (removed, store.savedFiles().reduce(0) { $0 + $1.bytes })
        }.value
        for tile in removed { saved?[tile] = nil }
        return bytes
    }
}

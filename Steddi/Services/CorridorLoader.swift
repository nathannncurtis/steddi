import CoreLocation
import Foundation

/// One stretch of a route that is fetched and cached on its own.
struct CorridorPiece: Sendable {
    let key: String
    let points: [CLLocationCoordinate2D]
    /// Meters along the route.
    let start: Double
    let end: Double
}

/// Geometry shared by everything that is looked up along a route.
enum RouteCorridor {
    /// A place where the route goes by a point.
    struct Pass {
        let along: Double
        let bearing: Double
        let distance: Double
    }

    static let simplifyToleranceMeters: Double = 8
    static let maxPointsPerClause = 250
    private static let tileDegrees = 0.1
    private static let tileMarginDegrees = 0.01

    /// Cut a route where it crosses map tiles, so two routes that share a road share its pieces.
    static func split(_ polyline: [CLLocationCoordinate2D]) -> [CorridorPiece] {
        guard polyline.count >= 2 else { return [] }
        let cumulative = RouteGeometry.cumulativeDistances(polyline)
        var pieces: [CorridorPiece] = []
        var first = 0
        for i in 1..<polyline.count {
            guard i == polyline.count - 1 || !tile(of: polyline[first], holds: polyline[i]) else { continue }
            let points = Array(polyline[first...i])
            pieces.append(CorridorPiece(
                key: OSMSpeedLimitService.cacheKey(for: points),
                points: points,
                start: cumulative[first],
                end: cumulative[i]
            ))
            first = i
        }
        return pieces
    }

    // The margin keeps a road that weaves along a tile edge from being cut at every crossing.
    private static func tile(of origin: CLLocationCoordinate2D, holds point: CLLocationCoordinate2D) -> Bool {
        let south = floor(origin.latitude / tileDegrees) * tileDegrees
        let west = floor(origin.longitude / tileDegrees) * tileDegrees
        return point.latitude >= south - tileMarginDegrees
            && point.latitude <= south + tileDegrees + tileMarginDegrees
            && point.longitude >= west - tileMarginDegrees
            && point.longitude <= west + tileDegrees + tileMarginDegrees
    }

    static func simplify(_ points: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
        OSMSpeedLimitService.downsample(points, tolerance: simplifyToleranceMeters, maxPoints: .max)
    }

    /// `lat,lon,...` lists for Overpass `around`, each overlapping the last by one point.
    static func coordinateLists(for points: [CLLocationCoordinate2D]) -> [String] {
        guard !points.isEmpty else { return [] }
        var lists: [String] = []
        var start = 0
        while true {
            let end = min(start + maxPointsPerClause, points.count)
            lists.append(points[start..<end]
                .map { String(format: "%.6f,%.6f", $0.latitude, $0.longitude) }
                .joined(separator: ","))
            if end == points.count { return lists }
            start = end - 1
        }
    }

    /// Every time the route comes within `radius` meters of a point, in travel order.
    static func passes(
        of point: CLLocationCoordinate2D,
        polyline: [CLLocationCoordinate2D],
        cumulative: [Double],
        within radius: Double
    ) -> [Pass] {
        guard polyline.count >= 2, cumulative.count == polyline.count else { return [] }
        let padLat = radius / 110_000
        let padLon = padLat / max(0.1, cos(point.latitude * .pi / 180))
        var passes: [Pass] = []
        var lastAlong = 0.0
        for i in 0..<(polyline.count - 1) {
            let a = polyline[i], b = polyline[i + 1]
            guard cumulative[i + 1] > cumulative[i],
                  min(a.latitude, b.latitude) - padLat <= point.latitude,
                  max(a.latitude, b.latitude) + padLat >= point.latitude,
                  min(a.longitude, b.longitude) - padLon <= point.longitude,
                  max(a.longitude, b.longitude) + padLon >= point.longitude else { continue }
            let hit = RouteGeometry.projectOntoSegment(point: point, segStart: a, segEnd: b)
            guard hit.distance <= radius else { continue }
            let pass = Pass(
                along: cumulative[i] + hit.t * (cumulative[i + 1] - cumulative[i]),
                bearing: RouteGeometry.bearing(from: a, to: b),
                distance: hit.distance
            )
            if let last = passes.last, pass.along - lastAlong <= radius * 4 {
                if pass.distance < last.distance { passes[passes.count - 1] = pass }
            } else {
                passes.append(pass)
            }
            lastAlong = pass.along
        }
        return passes
    }
}

private struct CachedCorridorPiece<Element: Codable>: Codable {
    let version: Int
    let elements: [Element]
    let fetchedAt: Date
}

/// Loads map data for a route piece by piece, keeps what a reroute still shares, and
/// retries missing pieces for as long as the drive keeps asking.
@MainActor
final class CorridorLoader<Element: Codable & Sendable> {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    typealias Change = @MainActor () async -> Void

    struct Source: Sendable {
        /// Raise when the query or the parser changes, so older files are fetched again.
        let version: Int
        let cachesEmpty: Bool
        let query: @Sendable ([CLLocationCoordinate2D]) -> String
        let parse: @Sendable (Data) throws -> [Element]
    }

    private enum Outcome {
        case loaded([Element]), rejected, failed, cancelled
    }

    private(set) var pieces: [CorridorPiece] = []
    private(set) var loaded: [String: [Element]] = [:]
    private(set) var isLoading = false
    private(set) var retryTask: Task<Void, Never>?

    private let source: Source
    private let transport: Transport
    private let files: RoadFiles?
    private let cacheDirectory: URL
    private let now: () -> Date
    private let queue: OverpassQueue?
    private let refusals: OverpassRefusals
    private let networkReturns: @MainActor () -> Int
    private let phoneRoads: PhoneRoadLimits?

    private var change: Change?
    private var generation = 0
    private var rejected: Set<String> = []
    /// Saved pieces past their age limit, used only while the servers cannot be reached.
    private var old: [String: [Element]] = [:]
    private(set) var usingOld: Set<String> = []
    private var failures = 0
    private var nextAttempt = Date.distantPast
    private var returnsAtFailure = 0
    private var lastAsked = Date.distantPast

    init(
        source: Source,
        transport: @escaping Transport,
        cacheDirectory: URL,
        now: @escaping () -> Date,
        queue: OverpassQueue?,
        refusals: OverpassRefusals?,
        networkReturns: @escaping @MainActor () -> Int,
        phoneRoads: PhoneRoadLimits? = nil,
        files: RoadFiles? = nil
    ) {
        self.phoneRoads = phoneRoads
        self.files = files
        self.source = source
        self.transport = transport
        self.cacheDirectory = cacheDirectory
        self.now = now
        self.queue = queue
        self.refusals = refusals ?? OverpassRefusals()
        self.networkReturns = networkReturns
    }

    /// Switch to a route. `onChange` runs once when saved data is in, then after each fetched piece.
    func load(_ polyline: [CLLocationCoordinate2D], onChange: @escaping Change) async {
        self.generation += 1
        let generation = self.generation
        change = onChange
        isLoading = true
        defer { if generation == self.generation { isLoading = false } }

        let held = loaded
        let directory = cacheDirectory
        let time = now()
        let version = source.version
        let (split, saved, expired) = await Task.detached(priority: .userInitiated) {
            () -> ([CorridorPiece], [String: [Element]], [String: [Element]]) in
            let split = RouteCorridor.split(polyline)
            var saved: [String: [Element]] = [:]
            var expired: [String: [Element]] = [:]
            for piece in split where held[piece.key] == nil {
                guard let found = Self.read(piece.key, in: directory, version: version, now: time) else { continue }
                if found.isFresh {
                    saved[piece.key] = found.elements
                } else {
                    expired[piece.key] = found.elements
                }
            }
            return (split, saved, expired)
        }.value
        guard generation == self.generation else { return }

        let keys = Set(split.map(\.key))
        pieces = split
        loaded = held.filter { keys.contains($0.key) }.merging(saved) { current, _ in current }
        old = expired
        usingOld = usingOld.intersection(keys)
        rejected = []
        failures = 0
        await onChange()
        guard generation == self.generation else { return }
        lastAsked = now()
        await fetchMissing(from: 0, generation: generation)
    }

    /// Called on every fix with the car's position along the route.
    func retryIfDue(from along: Double) {
        lastAsked = now()
        guard !isLoading, failures > 0,
              now() >= nextAttempt || networkReturns() != returnsAtFailure,
              pieces.contains(where: { isMissing($0) && $0.end >= along }) else { return }
        isLoading = true
        let generation = self.generation
        retryTask = Task {
            await fetchMissing(from: along, generation: generation)
            if generation == self.generation { isLoading = false }
        }
    }

    private func isMissing(_ piece: CorridorPiece) -> Bool {
        (loaded[piece.key] == nil || usingOld.contains(piece.key)) && !rejected.contains(piece.key)
    }

    /// The phone's own copies and Steddi's road files never wait behind the public map servers.
    private func readOwnFiles(from along: Double, generation: Int) async {
        for piece in pieces where piece.end >= along {
            guard now().timeIntervalSince(lastAsked) < CorridorTuning.abandonAfter else { return }
            guard isMissing(piece), let elements = await ownFiles(piece) else { continue }
            if source.cachesEmpty || !elements.isEmpty { await save(elements, for: piece) }
            guard generation == self.generation else { return }
            failures = 0
            loaded[piece.key] = elements
            usingOld.remove(piece.key)
            await change?()
            guard generation == self.generation else { return }
        }
    }

    private func ownFiles(_ piece: CorridorPiece) async -> [Element]? {
        if let kept = await onPhone(piece, allowExpired: false) { return kept }
        guard let data = await hosted(piece) else { return nil }
        let source = self.source
        return try? await Task.detached(priority: .userInitiated) { try source.parse(data) }.value
    }

    private func fetchMissing(from along: Double, generation: Int) async {
        await readOwnFiles(from: along, generation: generation)
        guard generation == self.generation else { return }
        var failedInARow = 0
        for piece in pieces where piece.end >= along {
            // No fix has asked for a while: the drive is over.
            guard now().timeIntervalSince(lastAsked) < CorridorTuning.abandonAfter else { break }
            guard isMissing(piece) else { continue }
            let outcome = await fetch(piece)
            guard generation == self.generation else { return }
            switch outcome {
            case .loaded(let elements):
                failedInARow = 0
                failures = 0
                loaded[piece.key] = elements
                usingOld.remove(piece.key)
                await change?()
                guard generation == self.generation else { return }
            case .rejected:
                rejected.insert(piece.key)
            case .failed:
                failedInARow += 1
                if loaded[piece.key] == nil, let kept = old[piece.key] {
                    loaded[piece.key] = kept
                    usingOld.insert(piece.key)
                    await change?()
                    guard generation == self.generation else { return }
                }
            case .cancelled:
                return
            }
            if failedInARow == CorridorTuning.failuresPerPass { break }
        }
        guard pieces.contains(where: { isMissing($0) && $0.end >= along }) else { return }
        failures += 1
        let wait = min(CorridorTuning.longestWait, CorridorTuning.firstWait * pow(2, Double(failures - 1)))
        nextAttempt = now().addingTimeInterval(wait)
        returnsAtFailure = networkReturns()
    }

    private func fetch(_ piece: CorridorPiece) async -> Outcome {
        await queue?.enter()
        let outcome = await request(piece)
        await queue?.leave()
        if case .failed = outcome, old[piece.key] == nil, let kept = await onPhone(piece, allowExpired: true) {
            return .loaded(kept)
        }
        return outcome
    }

    private func request(_ piece: CorridorPiece) async -> Outcome {
        let source = self.source
        let body = await Task.detached(priority: .userInitiated) { () -> Data? in
            let query = source.query(RouteCorridor.simplify(piece.points))
            return OSMSpeedLimitService.formURLEncoded(query).map { Data("data=\($0)".utf8) }
        }.value
        guard let body else { return .rejected }

        for endpoint in OverpassEndpoints.all {
            guard let url = URL(string: endpoint),
                  !refusals.isResting(endpoint, at: now()) else { continue }
            if Task.isCancelled { return .cancelled }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.setValue(OverpassEndpoints.userAgent, forHTTPHeaderField: "User-Agent")
            request.httpBody = body
            request.timeoutInterval = CorridorTuning.requestTimeout

            do {
                let (data, response) = try await transport(request)
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    // Only 400 means the query itself is bad and would fail on every server.
                    if http.statusCode == 400 { return .rejected }
                    refusals.note(http, from: endpoint, at: now())
                    continue
                }
                let elements = try await Task.detached(priority: .userInitiated) { try source.parse(data) }.value
                if source.cachesEmpty || !elements.isEmpty { await save(elements, for: piece) }
                return .loaded(elements)
            } catch is CancellationError {
                return .cancelled
            } catch {
                if (error as? URLError)?.code == .cancelled || Task.isCancelled { return .cancelled }
            }
        }
        return .failed
    }

    /// The roads saved for driving carry their limits, so a route over them asks no server.
    private func onPhone(_ piece: CorridorPiece, allowExpired: Bool) async -> [Element]? {
        guard let phoneRoads else { return nil }
        let source = self.source
        let time = now()
        return await Task.detached(priority: .userInitiated) { () -> [Element]? in
            guard let data = phoneRoads.document(along: piece.points, now: time, allowExpired: allowExpired),
                  let elements = try? source.parse(data), !elements.isEmpty else { return nil }
            return elements
        }.value
    }

    /// Steddi's own road files hold limits and cameras too; nil sends the piece to the map servers.
    private func hosted(_ piece: CorridorPiece) async -> Data? {
        guard let files else { return nil }
        if Element.self == SpeedLimitWay.self { return await files.limits(along: piece.points, radiusMeters: 35) }
        if Element.self == SpeedCameraNode.self { return await files.cameras(along: piece.points, radiusMeters: 40) }
        return nil
    }

    private func save(_ elements: [Element], for piece: CorridorPiece) async {
        let saved = CachedCorridorPiece(version: source.version, elements: elements, fetchedAt: now())
        let directory = cacheDirectory
        await Task.detached(priority: .utility) {
            Self.write(saved, key: piece.key, in: directory)
        }.value
    }

    private nonisolated static func read(
        _ key: String, in directory: URL, version: Int, now: Date
    ) -> (elements: [Element], isFresh: Bool)? {
        let file = directory.appendingPathComponent("\(key).json")
        guard let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode(CachedCorridorPiece<Element>.self, from: data),
              saved.version == version else { return nil }
        let age = now.timeIntervalSince(saved.fetchedAt)
        guard age < CorridorTuning.oldestUsable else {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        return (saved.elements, age < CorridorTuning.cacheTTL)
    }

    private nonisolated static func write(
        _ saved: CachedCorridorPiece<Element>, key: String, in directory: URL
    ) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(saved) else { return }
        try? data.write(to: directory.appendingPathComponent("\(key).json"), options: .atomic)
    }
}

private enum CorridorTuning {
    static let cacheTTL: TimeInterval = 30 * 24 * 3600
    static let oldestUsable: TimeInterval = 120 * 24 * 3600
    /// Longer than the 15 s a server may queue a request plus its own 25 s limit.
    static let requestTimeout: TimeInterval = 45
    static let failuresPerPass = 2
    static let firstWait: TimeInterval = 15
    static let longestWait: TimeInterval = 120
    static let abandonAfter: TimeInterval = 90
}

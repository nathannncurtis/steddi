import Foundation
import CoreLocation
import CryptoKit
import Observation

/// A single way geometry vertex. Field names match Overpass `out geom` output.
struct SpeedLimitPoint: Codable {
    let lat: Double
    let lon: Double
}

struct RoadLimit: Codable, Equatable {
    let mph: Double
    /// True when no usable sign value is mapped and this is the usual limit for the road class.
    let isEstimated: Bool
}

/// A road segment with a known or estimated speed limit, sourced from OpenStreetMap.
struct SpeedLimitWay: Codable {
    let wayID: Int
    /// Limit when driving in the order of `geometry`.
    let limitMph: Double
    let isEstimated: Bool
    let geometry: [SpeedLimitPoint]
    /// Limit against the order of `geometry`, when it differs.
    var opposite: RoadLimit? = nil
    var isOneway = false
    var isTunnel = false
    /// Name, or number without one, to tell where one road ends and the next begins.
    var road: String? = nil
    /// A ramp or a turn lane between two roads.
    var isLink: Bool? = nil
    /// The map holds no number at all here, so the limit comes from the road class alone.
    var isUnsigned: Bool? = nil
}

/// What is known about the roads under a route, in meters along it.
struct RouteRoads {
    let polyline: [CLLocationCoordinate2D]
    /// Stretches whose map data has arrived.
    let loaded: [ClosedRange<Double>]
    let tunnels: [ClosedRange<Double>]
}

/// Speed limits along a route from OpenStreetMap. Each road is matched to the route once, when
/// its data arrives, so a lookup on the route reads a limit by distance along it.
@Observable
@MainActor
final class OSMSpeedLimitService {
    static let shared = OSMSpeedLimitService(
        queue: .shared,
        refusals: .shared,
        networkReturns: { NetworkReturns.shared.count },
        phoneRoads: PhoneRoadLimits(directory: RoadAheadCache.folder),
        files: RoadFiles.shared,
        onRoads: { TunnelDetectionService.shared.install($0) }
    )

    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    /// Route whose limits are available, nil until any part of it has loaded.
    private(set) var loadedRouteKey: String?
    var isPrefetching: Bool { loader.isLoading }
    var retryTask: Task<Void, Never>? { loader.retryTask }

    private let loader: CorridorLoader<SpeedLimitWay>
    private let onRoads: @MainActor (RouteRoads) -> Void

    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var publishedGeneration = 0
    @ObservationIgnored private var roads: [String: PieceRoads] = [:]
    /// Stretches of this route answered by roads loaded for the previous one.
    @ObservationIgnored private var carried: [String: [RouteStretch]] = [:]
    @ObservationIgnored private var carriedIndexes: [RoadIndex] = []
    @ObservationIgnored private var limits: [RouteStretch] = []
    @ObservationIgnored private var projector: RouteProjector?
    @ObservationIgnored private var isOnRoute = true

    /// Off the route, stick with the last matched way unless the same challenger stays
    /// closer for several consecutive lookups.
    @ObservationIgnored private var lastWayID: Int?
    @ObservationIgnored private var challengerID: Int?
    @ObservationIgnored private var challengerStreak = 0
    @ObservationIgnored private var staleChallengerID: Int?
    @ObservationIgnored private var staleChallengerStreak = 0

    init(
        transport: @escaping Transport = { try await URLSession.shared.data(for: $0) },
        cacheDirectory: URL? = nil,
        now: @escaping () -> Date = { Date() },
        queue: OverpassQueue? = nil,
        refusals: OverpassRefusals? = nil,
        networkReturns: @escaping @MainActor () -> Int = { 0 },
        phoneRoads: PhoneRoadLimits? = nil,
        files: RoadFiles? = nil,
        onRoads: @escaping @MainActor (RouteRoads) -> Void = { _ in }
    ) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.loader = CorridorLoader(
            source: .init(
                version: 2,
                cachesEmpty: false,
                query: { OSMSpeedLimitService.overpassQuery(for: $0) },
                parse: { try OSMSpeedLimitService.parseOverpassResponse($0) }
            ),
            transport: transport,
            cacheDirectory: cacheDirectory
                ?? caches.appendingPathComponent("SpeedLimits", isDirectory: true),
            now: now,
            queue: queue,
            refusals: refusals,
            networkReturns: networkReturns,
            phoneRoads: phoneRoads,
            files: files
        )
        self.onRoads = onRoads
    }

    // MARK: - Prefetch

    /// Load the roads along a route. Returns after the first pass; pieces that failed are
    /// retried from `speedLimit(at:heading:)` while the drive goes on.
    func prefetch(for polyline: [CLLocationCoordinate2D], routeKey: String) async {
        guard polyline.count >= 2 else { return }
        self.generation += 1
        let generation = self.generation
        let previous = roads.values.map(\.index) + carriedIndexes
        await loader.load(polyline) { [weak self] in
            await self?.publish(polyline, routeKey: routeKey, previous: previous, generation: generation)
        }
    }

    /// Replace the roads used for lookups, without a route.
    func loadWays(_ ways: [SpeedLimitWay], routeKey: String) {
        self.generation += 1
        roads = [routeKey: PieceRoads(index: Self.buildIndex(for: ways), stretches: [])]
        carried = [:]
        carriedIndexes = []
        limits = []
        projector = nil
        loadedRouteKey = routeKey
        forgetWay()
    }

    private func publish(
        _ polyline: [CLLocationCoordinate2D],
        routeKey: String,
        previous: [RoadIndex],
        generation: Int
    ) async {
        let pieces = loader.pieces
        let loaded = loader.loaded
        let expired = loader.usingOld
        let known = self.roads
        let knownCarried = publishedGeneration == generation ? self.carried : [:]

        let (matched, borrowed) = await Task.detached(priority: .userInitiated) {
            () -> ([String: PieceRoads], [String: [RouteStretch]]) in
            var roads: [String: PieceRoads] = [:]
            var carried: [String: [RouteStretch]] = [:]
            for piece in pieces {
                if let ways = loaded[piece.key] {
                    let isOld = expired.contains(piece.key)
                    if let same = known[piece.key], same.isOld == isOld {
                        roads[piece.key] = same
                    } else {
                        let index = Self.buildIndex(for: ways)
                        roads[piece.key] = PieceRoads(
                            index: index, stretches: Self.match(piece.points, to: [index]), isOld: isOld
                        )
                    }
                } else if let same = knownCarried[piece.key] {
                    carried[piece.key] = same
                } else if !previous.isEmpty {
                    carried[piece.key] = Self.match(piece.points, to: previous)
                }
            }
            return (roads, carried)
        }.value
        guard generation == self.generation else { return }

        roads = matched
        carried = borrowed
        carriedIndexes = borrowed.isEmpty ? [] : previous
        let found = Self.joined(pieces.flatMap { piece in
            (matched[piece.key]?.stretches ?? borrowed[piece.key] ?? []).map { $0.shifted(by: piece.start) }
        })
        limits = Self.keepingSigns(found)
        loadedRouteKey = loaded.isEmpty ? nil : routeKey
        if publishedGeneration != generation {
            publishedGeneration = generation
            projector = RouteProjector(polyline: polyline)
            isOnRoute = true
            forgetWay()
        }
        onRoads(RouteRoads(
            polyline: polyline,
            loaded: pieces.filter { loaded[$0.key] != nil }.map { $0.start...$0.end },
            tunnels: found.filter(\.isTunnel).reduce(into: []) { tunnels, next in
                if let open = tunnels.last, next.start - open.upperBound < 1 {
                    tunnels[tunnels.count - 1] = open.lowerBound...max(open.upperBound, next.end)
                } else {
                    tunnels.append(next.start...next.end)
                }
            }
        ))
    }

    // MARK: - Lookup

    /// Speed limit at a position. On the route this is the limit of the matched road; away
    /// from it, the nearest road that runs the same way. nil means nothing is known here.
    ///
    /// `directionAware` asks about a place the car has not reached yet: it rejects roads that
    /// run the opposite way and leaves the state of the live lookup alone.
    func speedLimit(
        at coordinate: CLLocationCoordinate2D,
        heading: Double?,
        directionAware: Bool = false
    ) -> (mph: Double, isEstimated: Bool)? {
        if directionAware {
            var probe = projector
            if let hit = probe?.project(coordinate), hit.perpendicularDistance <= Tuning.leaveRouteMeters {
                let total = probe?.totalDistance ?? 0
                return limit(atRouteDistance: min(total, hit.distanceAlongRoute + Tuning.probeAheadMeters))
            }
            let near = nearbyRoads(to: coordinate, heading: heading, directionAware: true)
            return near.values.min { $0.distance < $1.distance }.map { ($0.limit.mph, $0.limit.isEstimated) }
        }

        if let hit = projector?.project(coordinate) {
            loader.retryIfDue(from: hit.distanceAlongRoute)
            let reach = isOnRoute ? Tuning.leaveRouteMeters : Tuning.joinRouteMeters
            isOnRoute = hit.perpendicularDistance <= reach
            if isOnRoute {
                forgetWay()
                return limit(atRouteDistance: hit.distanceAlongRoute)
            }
        }
        return nearestRoad(to: coordinate, heading: heading).map { ($0.mph, $0.isEstimated) }
    }

    /// The limit of the road the car was matched to, and no other's.
    func speedLimit(of position: RoadPosition) -> (mph: Double, isEstimated: Bool)? {
        nearbyRoads(to: position.coordinate, heading: position.bearing, directionAware: false)[Int(position.wayID)]
            .map { ($0.limit.mph, $0.limit.isEstimated) }
    }

    private func limit(atRouteDistance distance: Double) -> (mph: Double, isEstimated: Bool)? {
        limits.first { distance >= $0.start && distance <= $0.end }
            .map { ($0.limit.mph, $0.limit.isEstimated) }
    }

    private func nearbyRoads(
        to coordinate: CLLocationCoordinate2D,
        heading: Double?,
        directionAware: Bool
    ) -> [Int: (distance: Double, limit: RoadLimit)] {
        var found: [Int: (distance: Double, limit: RoadLimit)] = [:]
        for piece in roads.values {
            let index = piece.index
            for i in index.segments(near: coordinate) {
                let segment = index.segments[i]
                if let heading {
                    let fits = directionAware
                        ? Self.signedBearingDelta(segment.bearing, heading) <= Tuning.directionAwareToleranceDegrees
                        : Self.bearingDelta(segment.bearing, heading) <= Tuning.headingToleranceDegrees
                    if !fits { continue }
                }
                let way = index.ways[segment.way]
                let distance = Self.distanceToSegment(coordinate, segment.start, segment.end)
                guard distance <= Tuning.matchRadiusMeters,
                      distance < found[way.id]?.distance ?? .infinity else { continue }
                found[way.id] = (distance, way.posted(heading: heading, along: segment))
            }
        }
        return found
    }

    private func nearestRoad(to coordinate: CLLocationCoordinate2D, heading: Double?) -> RoadLimit? {
        let near = nearbyRoads(to: coordinate, heading: heading, directionAware: false)
        guard let nearest = near.min(by: { $0.value.distance < $1.value.distance }) else {
            forgetWay()
            return nil
        }

        var chosen = nearest.key
        if let last = lastWayID, last != nearest.key, let held = near[last] {
            if nearest.value.distance < held.distance - Tuning.hysteresisMarginMeters {
                challengerStreak = challengerID == nearest.key ? challengerStreak + 1 : 1
                challengerID = nearest.key
                if challengerStreak < Tuning.hysteresisLookups { chosen = last }
            } else if nearest.value.distance < held.distance {
                challengerID = nil
                challengerStreak = 0
                staleChallengerStreak = staleChallengerID == nearest.key ? staleChallengerStreak + 1 : 1
                staleChallengerID = nearest.key
                if staleChallengerStreak < Tuning.staleWayLookups { chosen = last }
            } else {
                forgetWay()
                chosen = last
            }
        }
        if chosen == nearest.key { forgetWay() }
        lastWayID = chosen
        return near[chosen]?.limit
    }

    private func forgetWay() {
        lastWayID = nil
        challengerID = nil
        challengerStreak = 0
        staleChallengerID = nil
        staleChallengerStreak = 0
    }

    /// Angular difference between two bearings, ignoring direction of travel (mod 180).
    nonisolated static func bearingDelta(_ a: Double, _ b: Double) -> Double {
        var diff = abs(a - b).truncatingRemainder(dividingBy: 180)
        if diff > 90 { diff = 180 - diff }
        return diff
    }

    /// Angular difference between two bearings (0...180), keeping direction of travel.
    nonisolated static func signedBearingDelta(_ a: Double, _ b: Double) -> Double {
        var diff = abs(a - b).truncatingRemainder(dividingBy: 360)
        if diff > 180 { diff = 360 - diff }
        return diff
    }

    // MARK: - Matching roads to the route

    private nonisolated static func buildIndex(for ways: [SpeedLimitWay]) -> RoadIndex {
        var roads: [IndexedWay] = []
        var segments: [Segment] = []
        var grid: [GridCell: [Int]] = [:]

        for way in ways where way.geometry.count >= 2 {
            roads.append(IndexedWay(
                id: way.wayID,
                limit: RoadLimit(mph: way.limitMph, isEstimated: way.isEstimated),
                opposite: way.opposite,
                isOneway: way.isOneway,
                isTunnel: way.isTunnel,
                road: way.road,
                isLink: way.isLink ?? false,
                isUnsigned: way.isUnsigned ?? false,
                nodes: Set(way.geometry.map(MapNode.init))
            ))
            for i in 0..<(way.geometry.count - 1) {
                let a = CLLocationCoordinate2D(latitude: way.geometry[i].lat, longitude: way.geometry[i].lon)
                let b = CLLocationCoordinate2D(latitude: way.geometry[i + 1].lat, longitude: way.geometry[i + 1].lon)
                segments.append(Segment(
                    way: roads.count - 1, start: a, end: b, bearing: CustomRouteBuilder.bearing(from: a, to: b)
                ))
                // Corrupt data or an antimeridian crossing would fill hundreds of thousands of cells.
                let rows = GridCell.range(a.latitude, b.latitude)
                let columns = GridCell.range(a.longitude, b.longitude)
                guard rows.count <= Tuning.maxCellSpanPerSegment,
                      columns.count <= Tuning.maxCellSpanPerSegment else { continue }
                for lat in rows {
                    for lon in columns {
                        grid[GridCell(lat: lat, lon: lon), default: []].append(segments.count - 1)
                    }
                }
            }
        }
        return RoadIndex(ways: roads, segments: segments, grid: grid)
    }

    /// The road under each part of a route piece. Chosen over the whole piece at once, by
    /// distance and by which roads connect, so a ramp or a frontage road beside the route
    /// never wins for a few meters.
    private nonisolated static func match(
        _ points: [CLLocationCoordinate2D], to indexes: [RoadIndex]
    ) -> [RouteStretch] {
        let cumulative = RouteGeometry.cumulativeDistances(points)
        guard let total = cumulative.last, total > 0 else { return [] }

        var stretches: [RouteStretch] = []
        var run: [(at: Double, choices: [Choice])] = []

        func closeRun() {
            guard let last = run.last,
                  var pick = last.choices.indices.min(by: { last.choices[$0].cost < last.choices[$1].cost })
            else { return }
            var path: [(at: Double, road: Candidate)] = []
            for step in run.reversed() {
                let choice = step.choices[pick]
                path.append((step.at, choice.road))
                pick = choice.previous
            }
            run = []
            let half = Tuning.matchStepMeters / 2
            for (at, road) in path.reversed() {
                let start = max(0, at - half), end = min(total, at + half)
                if let open = stretches.last, open.limit == road.limit, open.isTunnel == road.way.isTunnel,
                   open.road == road.way.road, open.isLink == road.way.isLink,
                   open.isUnsigned == road.way.isUnsigned, start - open.end < 1 {
                    stretches[stretches.count - 1].end = end
                } else {
                    stretches.append(RouteStretch(
                        start: start, end: end, limit: road.limit, isTunnel: road.way.isTunnel,
                        road: road.way.road, isLink: road.way.isLink, isUnsigned: road.way.isUnsigned
                    ))
                }
            }
        }

        for at in stride(from: 0, through: total, by: Tuning.matchStepMeters) {
            guard let point = RouteGeometry.coordinate(atDistance: at, polyline: points, cumulative: cumulative),
                  let bearing = RouteGeometry.bearing(
                    atDistance: at, polyline: points, cumulative: cumulative,
                    lookAheadMeters: Tuning.matchStepMeters
                  ) else { continue }
            let roads = candidates(at: point, bearing: bearing, in: indexes)
            if roads.isEmpty {
                closeRun()
                continue
            }
            let before = run.last?.choices ?? []
            run.append((at, roads.map { road in
                let off = road.distance * road.distance / Tuning.matchSpread
                var best = Choice(road: road, cost: before.isEmpty ? off : .infinity, previous: 0)
                for (i, choice) in before.enumerated() {
                    let cost = choice.cost + off + switchCost(from: choice.road.way, to: road.way)
                    if cost < best.cost { best = Choice(road: road, cost: cost, previous: i) }
                }
                return best
            }))
        }
        closeRun()
        return stretches
    }

    private nonisolated static func switchCost(from a: IndexedWay, to b: IndexedWay) -> Double {
        if a.id == b.id { return 0 }
        return a.nodes.isDisjoint(with: b.nodes) ? Tuning.jumpCost : Tuning.junctionCost
    }

    private nonisolated static func candidates(
        at point: CLLocationCoordinate2D, bearing: Double, in indexes: [RoadIndex]
    ) -> [Candidate] {
        var nearest: [Int: Candidate] = [:]
        for index in indexes {
            for i in index.segments(near: point) {
                let segment = index.segments[i]
                let way = index.ways[segment.way]
                let turn = way.isOneway
                    ? signedBearingDelta(segment.bearing, bearing)
                    : bearingDelta(segment.bearing, bearing)
                guard turn <= Tuning.matchToleranceDegrees else { continue }
                let distance = distanceToSegment(point, segment.start, segment.end)
                guard distance <= Double(Tuning.aroundRadiusMeters),
                      distance < nearest[way.id]?.distance ?? .infinity else { continue }
                nearest[way.id] = Candidate(
                    way: way, distance: distance, limit: way.posted(heading: bearing, along: segment)
                )
            }
        }
        return nearest.values.sorted { $0.way.id < $1.way.id }
    }

    /// Close the small gaps left at junctions, where no road runs along the turn itself.
    private nonisolated static func joined(_ stretches: [RouteStretch]) -> [RouteStretch] {
        var result = stretches
        for i in result.indices.dropLast() where (0...Tuning.bridgeMeters).contains(result[i + 1].start - result[i].end) {
            result[i].end = result[i + 1].start
        }
        return result
    }

    /// Where the map leaves out a limit, the last sign the driver passed on this road still counts.
    private nonisolated static func keepingSigns(_ stretches: [RouteStretch]) -> [RouteStretch] {
        var result: [RouteStretch] = []
        var sign: RouteStretch?
        var next = 0
        while next < stretches.count {
            let here = stretches[next]
            guard here.limit.isEstimated, let before = result.last, before.touches(here) else {
                sign = here.limit.isEstimated ? nil : here
                result.append(here)
                next += 1
                continue
            }
            let isTurnLane = here.isLink
            var end = next + 1
            while end < stretches.count, stretches[end].limit.isEstimated, stretches[end - 1].touches(stretches[end]),
                  isTurnLane ? stretches[end].isLink : !stretches[end].isLink && stretches[end].road == here.road {
                end += 1
            }
            let run = stretches[next..<end]
            let runEnd = stretches[end - 1].end
            next = end

            if isTurnLane {
                let isShort = runEnd - here.start <= Tuning.turnLaneMeters
                result += run.map { isShort ? $0.posted(before.limit) : $0 }
                continue
            }
            guard let last = sign, here.road != nil, last.road == here.road else {
                sign = nil
                result += run
                continue
            }
            let after = end < stretches.count ? stretches[end] : nil
            if let after, !after.limit.isEstimated, after.road == last.road, after.limit == last.limit,
               stretches[end - 1].touches(after), after.start - last.end <= Tuning.signReachMeters {
                result += run.map { $0.posted(last.limit) }
                continue
            }
            let guess = RoadLimit(mph: last.limit.mph, isEstimated: true)
            let reach = last.end + Tuning.signReachMeters
            for stretch in run {
                guard stretch.isUnsigned, stretch.start < reach else {
                    result.append(stretch)
                    continue
                }
                var near = stretch.posted(guess)
                near.end = min(stretch.end, reach)
                result.append(near)
                if stretch.end > reach {
                    var far = stretch
                    far.start = reach
                    result.append(far)
                }
            }
            sign = nil
        }
        return result
    }

    // MARK: - Overpass

    nonisolated static func overpassQuery(for points: [CLLocationCoordinate2D]) -> String {
        guard !points.isEmpty else { return "" }
        let highwayFilter = #"["highway"~"^(motorway|trunk|primary|secondary|tertiary|unclassified|residential|motorway_link|trunk_link|primary_link|secondary_link|tertiary_link)$"]"#
        let clauses = RouteCorridor.coordinateLists(for: points)
            .map { "way(around:\(Tuning.aroundRadiusMeters),\($0))\(highwayFilter);" }
        return "[out:json][timeout:25];(\(clauses.joined()));out tags geom;"
    }

    nonisolated static func formURLEncoded(_ string: String) -> String? {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._")
        return string.addingPercentEncoding(withAllowedCharacters: allowed)
    }

    // MARK: - Parsing

    /// Ways without a usable maxspeed fall back to highway-class defaults, marked estimated.
    nonisolated static func parseOverpassResponse(_ data: Data) throws -> [SpeedLimitWay] {
        let response = try JSONDecoder().decode(OverpassResponse.self, from: data)
        try OverpassError.check(remark: response.remark)

        let signs = response.elements.compactMap { $0.tags?["maxspeed"] }
        let mphSigns = signs.filter { $0.lowercased().contains("mph") }.count
        let bareSigns = signs.filter { Double($0.trimmingCharacters(in: .whitespaces)) != nil }.count
        let usesMph = mphSigns > bareSigns

        return response.elements.compactMap { element in
            guard let tags = element.tags,
                  let highway = tags["highway"],
                  let geometry = element.geometry,
                  geometry.count >= 2 else { return nil }

            let both = signedLimit(tags["maxspeed"], usesMph: usesMph)
                ?? defaultSpeedMph(forHighwayClass: highway).map { RoadLimit(mph: $0, isEstimated: true) }
            guard let forward = signedLimit(tags["maxspeed:forward"], usesMph: usesMph) ?? both,
                  let backward = signedLimit(tags["maxspeed:backward"], usesMph: usesMph) ?? both
            else { return nil }

            let direction = OSMTagParsing.parseOneway(
                oneway: tags["oneway"], junction: tags["junction"], highway: highway
            )
            let isReversed = direction == .reverse
            let limit = isReversed ? backward : forward
            let hasNumber = ["maxspeed", "maxspeed:forward", "maxspeed:backward"]
                .contains { signedLimit(tags[$0], usesMph: usesMph) != nil }
            return SpeedLimitWay(
                wayID: element.id,
                limitMph: limit.mph,
                isEstimated: limit.isEstimated,
                geometry: isReversed ? geometry.reversed() : geometry,
                opposite: direction == .both && backward != forward ? backward : nil,
                isOneway: direction != .both,
                isTunnel: ["yes", "building_passage"].contains(tags["tunnel"]?.lowercased()),
                road: tags["name"] ?? tags["ref"],
                isLink: highway.hasSuffix("_link"),
                isUnsigned: !hasNumber
            )
        }
    }

    private nonisolated static func signedLimit(_ raw: String?, usesMph: Bool) -> RoadLimit? {
        guard let raw, let mph = parseMaxspeed(raw) else { return nil }
        // A bare number means km/h, but among mph signs a round one is a missing unit.
        if usesMph, let bare = Double(raw.trimmingCharacters(in: .whitespaces)),
           bare.truncatingRemainder(dividingBy: 5) == 0 {
            return RoadLimit(mph: bare, isEstimated: true)
        }
        return RoadLimit(mph: mph, isEstimated: false)
    }

    nonisolated static func parseMaxspeed(_ raw: String?) -> Double? {
        OSMTagParsing.parseMaxspeed(raw)
    }

    /// Typical US speed limit for the highway classes this service queries.
    nonisolated static func defaultSpeedMph(forHighwayClass highway: String) -> Double? {
        switch highway {
        case "service", "living_street":
            return nil
        default:
            return OSMTagParsing.defaultSpeedMph(forHighwayClass: highway)
        }
    }

    // MARK: - Geometry

    /// Ramer-Douglas-Peucker simplification with a hard cap on point count.
    nonisolated static func downsample(
        _ coords: [CLLocationCoordinate2D],
        tolerance: Double,
        maxPoints: Int
    ) -> [CLLocationCoordinate2D] {
        guard coords.count > 2, maxPoints >= 2 else { return coords }
        var simplified = rdpSimplify(coords, tolerance: tolerance)

        if simplified.count > maxPoints {
            let step = Double(simplified.count - 1) / Double(maxPoints - 1)
            var capped: [CLLocationCoordinate2D] = []
            capped.reserveCapacity(maxPoints)
            for i in 0..<maxPoints {
                let index = min(simplified.count - 1, Int((Double(i) * step).rounded()))
                capped.append(simplified[index])
            }
            simplified = capped
        }
        return simplified
    }

    private nonisolated static func rdpSimplify(
        _ coords: [CLLocationCoordinate2D],
        tolerance: Double
    ) -> [CLLocationCoordinate2D] {
        guard coords.count > 2 else { return coords }

        // Iterative with an explicit range stack: long polylines would blow the
        // call stack (and debug-build allocations) with naive recursion.
        var keep = [Bool](repeating: false, count: coords.count)
        keep[0] = true
        keep[coords.count - 1] = true
        var ranges: [(start: Int, end: Int)] = [(0, coords.count - 1)]

        while let range = ranges.popLast() {
            guard range.end > range.start + 1 else { continue }

            var maxDist: Double = 0
            var maxIndex = range.start
            for i in (range.start + 1)..<range.end {
                let d = distanceToSegment(coords[i], coords[range.start], coords[range.end])
                if d > maxDist { maxDist = d; maxIndex = i }
            }

            if maxDist > tolerance {
                keep[maxIndex] = true
                ranges.append((range.start, maxIndex))
                ranges.append((maxIndex, range.end))
            }
        }

        return zip(coords, keep).compactMap { $1 ? $0 : nil }
    }

    /// Perpendicular distance in meters from a point to a segment, clamped to the segment.
    nonisolated static func distanceToSegment(
        _ point: CLLocationCoordinate2D,
        _ a: CLLocationCoordinate2D,
        _ b: CLLocationCoordinate2D
    ) -> Double {
        let cosLat = cos(point.latitude * .pi / 180)
        let px = (point.longitude - a.longitude) * cosLat
        let py = point.latitude - a.latitude
        let dx = (b.longitude - a.longitude) * cosLat
        let dy = b.latitude - a.latitude
        let segLenSq = dx * dx + dy * dy
        var t: Double = 0
        if segLenSq > 0 { t = max(0, min(1, (px * dx + py * dy) / segLenSq)) }
        let projected = CLLocationCoordinate2D(
            latitude: a.latitude + t * (b.latitude - a.latitude),
            longitude: a.longitude + t * (b.longitude - a.longitude)
        )
        return NavigationEngine.haversineDistance(from: point, to: projected)
    }

    /// SHA256 of the precision-6 encoded polyline.
    nonisolated static func cacheKey(for polyline: [CLLocationCoordinate2D]) -> String {
        let encoded = PolylineEncoder.encode(polyline, precision: 6)
        return SHA256.hash(data: Data(encoded.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Index types

private struct PieceRoads {
    let index: RoadIndex
    /// Meters from the start of the piece.
    let stretches: [RouteStretch]
    var isOld = false
}

private struct RouteStretch {
    var start: Double
    var end: Double
    var limit: RoadLimit
    let isTunnel: Bool
    let road: String?
    let isLink: Bool
    let isUnsigned: Bool

    func shifted(by offset: Double) -> RouteStretch {
        var moved = self
        moved.start += offset
        moved.end += offset
        return moved
    }

    func posted(_ limit: RoadLimit) -> RouteStretch {
        var changed = self
        changed.limit = limit
        return changed
    }

    func touches(_ next: RouteStretch) -> Bool { abs(next.start - end) < 1 }
}

private struct Candidate {
    let way: IndexedWay
    let distance: Double
    let limit: RoadLimit
}

private struct Choice {
    let road: Candidate
    let cost: Double
    let previous: Int
}

private struct MapNode: Hashable {
    let lat: Int
    let lon: Int

    init(_ point: SpeedLimitPoint) {
        lat = Int((point.lat * 1e7).rounded())
        lon = Int((point.lon * 1e7).rounded())
    }
}

private struct IndexedWay {
    let id: Int
    let limit: RoadLimit
    let opposite: RoadLimit?
    let isOneway: Bool
    let isTunnel: Bool
    let road: String?
    let isLink: Bool
    let isUnsigned: Bool
    let nodes: Set<MapNode>

    func posted(heading: Double?, along segment: Segment) -> RoadLimit {
        guard let heading, let opposite,
              OSMSpeedLimitService.signedBearingDelta(segment.bearing, heading) > 90 else { return limit }
        return opposite
    }
}

private struct RoadIndex {
    let ways: [IndexedWay]
    let segments: [Segment]
    let grid: [GridCell: [Int]]

    /// Segments in the cell around a point and its 8 neighbors.
    func segments(near coordinate: CLLocationCoordinate2D) -> [Int] {
        let row = GridCell.index(coordinate.latitude)
        let column = GridCell.index(coordinate.longitude)
        var found: [Int] = []
        for lat in (row - 1)...(row + 1) {
            for lon in (column - 1)...(column + 1) {
                found += grid[GridCell(lat: lat, lon: lon)] ?? []
            }
        }
        return found
    }
}

private struct Segment {
    let way: Int
    let start: CLLocationCoordinate2D
    let end: CLLocationCoordinate2D
    let bearing: Double
}

private struct GridCell: Hashable {
    let lat: Int
    let lon: Int

    static func index(_ degrees: Double) -> Int {
        Int(floor(degrees / Tuning.cellSizeDegrees))
    }

    static func range(_ a: Double, _ b: Double) -> ClosedRange<Int> {
        index(min(a, b))...index(max(a, b))
    }
}

private struct OverpassResponse: Decodable {
    let elements: [Element]
    let remark: String?

    struct Element: Decodable {
        let id: Int
        let tags: [String: String]?
        let geometry: [SpeedLimitPoint]?
    }
}

// MARK: - Tuning

private enum Tuning {
    static let aroundRadiusMeters = 35
    static let cellSizeDegrees = 0.001
    static let maxCellSpanPerSegment = 1000

    static let matchStepMeters: Double = 10
    static let matchToleranceDegrees: Double = 40
    /// Squared meters off the road that cost as much as one junction.
    static let matchSpread: Double = 128
    static let junctionCost: Double = 1
    static let jumpCost: Double = 8
    static let bridgeMeters: Double = 40
    /// How far a sign still counts where the map has no limit for the same road: half a mile.
    static let signReachMeters: Double = 805
    /// Turn lanes up to 200 feet keep the limit of the road they leave.
    static let turnLaneMeters: Double = 61

    /// Apart, so a fix that wobbles around one threshold does not switch lookups.
    static let leaveRouteMeters: Double = 35
    static let joinRouteMeters: Double = 20
    static let probeAheadMeters: Double = 15

    static let matchRadiusMeters: Double = 30
    static let headingToleranceDegrees: Double = 50
    static let directionAwareToleranceDegrees: Double = 90
    static let hysteresisMarginMeters: Double = 5
    static let hysteresisLookups = 3
    static let staleWayLookups = 8
}

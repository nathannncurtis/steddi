import Testing
import Foundation
import CoreLocation
@testable import Steddi

/// Answers every tile request with the invented interchange, or with nothing.
private final class RoadFixtureSource: RoadTileSource, @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [Set<RoadTile>] = []
    private let answers: Bool

    init(answers: Bool = true) {
        self.answers = answers
    }

    var requests: [Set<RoadTile>] { lock.withLock { asked } }

    func roads(for tiles: Set<RoadTile>) async -> RoadTileData? {
        lock.withLock { asked.append(tiles) }
        guard answers else { return nil }
        return RoadTileData(tiles: tiles, raw: Data(RoadFixture.json.utf8), roads: RoadFixture.roads)
    }
}

/// Runs something while a download is on its way.
private struct RoadInterruptedSource: RoadTileSource {
    let meanwhile: @MainActor @Sendable () async -> Void

    func roads(for tiles: Set<RoadTile>) async -> RoadTileData? {
        await meanwhile()
        return RoadTileData(tiles: tiles, raw: Data(RoadFixture.json.utf8), roads: RoadFixture.roads)
    }
}

@MainActor
private final class RoadCacheBox {
    var cache: RoadAheadCache?
}

@MainActor
private final class RoadFixtureLookup: RoadLookup {
    var loadedTiles: Set<RoadTile> = []
    private let graph: RoadGraph?
    private(set) var asked = 0

    init(_ graph: RoadGraph?) {
        self.graph = graph
    }

    func roads(near coordinate: CLLocationCoordinate2D, radiusMeters: Double) -> RoadGraph? { graph }

    func roads(along line: [CLLocationCoordinate2D], download: Bool) async -> RoadGraph? {
        asked += 1
        return graph
    }
}

private final class RoadHostLog: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String] = []

    var hosts: [String] { lock.withLock { seen } }

    func note(_ request: URLRequest) {
        lock.withLock { seen.append(request.url?.host ?? "") }
    }
}

private func roadCacheDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("RoadAhead-\(UUID().uuidString)", isDirectory: true)
}

private func roadReply(_ text: String, status: Int = 200, to request: URLRequest) -> (Data, URLResponse) {
    let response = HTTPURLResponse(
        url: request.url ?? URL(fileURLWithPath: "/"), statusCode: status, httpVersion: nil, headerFields: nil
    )
    return (Data(text.utf8), response ?? URLResponse())
}

@Suite("Roads ahead are kept on the phone", .serialized)
@MainActor
struct RoadAheadCacheTests {
    private let freeway = RoadFixture.line([(0, 0), (4000, 0)])

    private func makeCache(_ sources: [any RoadTileSource], in directory: URL, now: @escaping () -> Date = { Date() }) -> RoadAheadCache {
        RoadAheadCache(sources: sources, directory: directory, now: now, routeFinder: { _, _ in nil }, networkReturns: { 0 })
    }

    @Test("Following a route downloads its roads and holds the ones around the car")
    func followLoadsRoads() async throws {
        let directory = roadCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = RoadFixtureSource()
        let cache = makeCache([source], in: directory)

        cache.follow(freeway)
        await cache.settle()

        #expect(source.requests.count == 1)
        let car = RoadFixture.at(500, 0)
        #expect(cache.roads(near: car, radiusMeters: 100) != nil)
        #expect(cache.loadedTiles.isSuperset(of: RoadBand.tiles(near: car)))
        #expect(cache.roads(near: RoadFixture.at(0, 60_000), radiusMeters: 100) == nil)

        let location = CLLocation(
            coordinate: car, altitude: 0, horizontalAccuracy: 8, verticalAccuracy: 5,
            course: 90, speed: 28, timestamp: Date()
        )
        let found = cache.position(for: location)
        let position = try #require(found)
        #expect(position.wayID == RoadFixture.freeway)
        #expect(RouteGeometry.haversineDistance(from: position.coordinate, to: car) <= 2)
    }

    @Test("The next drive finds the same roads on disk and asks no server")
    func nextDriveUsesDisk() async {
        let directory = roadCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = makeCache([RoadFixtureSource()], in: directory)
        first.follow(freeway)
        await first.settle()

        let offline = RoadFixtureSource(answers: false)
        let second = makeCache([offline], in: directory)
        second.follow(freeway)
        await second.settle()

        #expect(offline.requests.isEmpty)
        #expect(second.roads(near: RoadFixture.at(3500, 0), radiusMeters: 100) != nil)
        #expect(await second.roads(along: freeway, download: true) != nil)
    }

    @Test("Forgetting the roads empties the phone, and a download still on its way is not kept")
    func forget() async throws {
        let directory = roadCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = makeCache([RoadFixtureSource()], in: directory)
        cache.follow(freeway)
        await cache.settle()
        let before = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(!before.isEmpty)
        await cache.forget()
        #expect(cache.loadedTiles.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)

        let box = RoadCacheBox()
        let late = makeCache([RoadInterruptedSource { await box.cache?.forget() }], in: directory)
        box.cache = late
        #expect(await late.roads(along: freeway, download: true) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test("With no signal and nothing saved there are no roads, and no straight-line guess")
    func nothingSaved() async {
        let directory = roadCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let offline = RoadFixtureSource(answers: false)
        let cache = makeCache([offline], in: directory)
        #expect(await cache.roads(along: freeway, download: true) == nil)
        #expect(await cache.roads(along: freeway, download: false) == nil)
        #expect(offline.requests.count == 1)
        #expect(cache.roads(near: RoadFixture.at(500, 0), radiusMeters: 100) == nil)
    }

    @Test("Saved roads past 30 days are refreshed with signal and still used without it")
    func oldRoads() async {
        let directory = roadCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let base = Date()
        let first = makeCache([RoadFixtureSource()], in: directory, now: { base })
        #expect(await first.roads(along: freeway, download: true) != nil)

        let later = base.addingTimeInterval(31 * 24 * 3600)
        let offline = RoadFixtureSource(answers: false)
        let without = makeCache([offline], in: directory, now: { later })
        #expect(await without.roads(along: freeway, download: true) != nil)
        #expect(offline.requests.count == 1)

        let online = RoadFixtureSource()
        let with = makeCache([online], in: directory, now: { later })
        #expect(await with.roads(along: freeway, download: true) != nil)
        #expect(online.requests.count == 1)
    }

    @Test("A source that has nothing hands the request to the next one")
    func sourcesInOrder() async {
        let directory = roadCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let empty = RoadFixtureSource(answers: false)
        let full = RoadFixtureSource()
        let cache = makeCache([empty, full], in: directory)
        #expect(await cache.roads(along: freeway, download: true) != nil)
        #expect(empty.requests.count == 1)
        #expect(full.requests == empty.requests)
    }

    @Test("With no route, roads load ahead of the car along its course")
    func noRoute() async {
        let directory = roadCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = RoadFixtureSource()
        let cache = makeCache([source], in: directory)
        cache.moved(to: RoadFixture.at(100, 0), course: 90)
        await cache.settle()
        #expect(source.requests.count == 1)
        #expect(cache.roads(near: RoadFixture.at(2500, 0), radiusMeters: 100) != nil)
    }

    @Test("Stopping lets go of the roads in memory")
    func stopFreesMemory() async {
        let directory = roadCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = makeCache([RoadFixtureSource()], in: directory)
        cache.follow(freeway)
        await cache.settle()
        cache.stop()
        #expect(cache.graph == nil)
        #expect(cache.loadedTiles.isEmpty)
    }

    @Test("The band along a line holds every road tier beside it, and driveways only at its ends")
    func band() {
        let tiles = RoadBand.tiles(along: freeway, withEnds: true)
        for tier in RoadBand.tiers {
            #expect(tiles.contains { $0.tier == tier.rawValue })
        }
        let middle = RoadBand.doorstepTiles(near: RoadFixture.at(2000, 0))
        let start = RoadBand.doorstepTiles(near: RoadFixture.at(0, 0))
        #expect(tiles.isSuperset(of: start))
        #expect(!tiles.isSuperset(of: middle) || middle.isSubset(of: start))
        #expect(RoadBand.tiles(along: freeway, withEnds: false).allSatisfy { $0.tier != RoadTier.doorstep.rawValue })
    }

    @Test("A recorded drive is matched on the phone and the route server is never asked")
    func recordedDriveMatchesOnDevice() async throws {
        let lookup = RoadFixtureLookup(RoadFixture.graph)
        let log = RoadHostLog()
        let matcher = MapMatchingService(
            transport: { log.note($0); throw URLError(.notConnectedToInternet) },
            turnFinder: { _ in throw DirectionsError.noRoute },
            pause: { _ in },
            roads: lookup
        )
        let points = RoadFixture.fixes([(0, 0), (4000, 0)], speed: 28, north: -12).map {
            GPSPoint(
                latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude, altitude: 0,
                horizontalAccuracy: $0.accuracy, timestamp: $0.timestamp ?? Date(), speed: $0.speed ?? -1
            )
        }
        let matched = try await matcher.matchTrace(points)
        #expect(lookup.asked == 1)
        #expect(log.hosts.isEmpty)
        #expect(RoadFixture.furthest(matched.coordinates, from: [(0, 0), (4000, 0)]) <= 2)
        #expect(abs(matched.distanceMeters - 4000) < 120)
        #expect(matched.gapMeters == 0)
        #expect(matched.coverageNote == nil)
    }

    @Test("With no roads to be had, a recorded drive falls back to the routed rebuild")
    func recordedDriveFallsBack() async {
        let lookup = RoadFixtureLookup(nil)
        let log = RoadHostLog()
        let matcher = MapMatchingService(
            transport: { log.note($0); throw URLError(.notConnectedToInternet) },
            turnFinder: { _ in throw DirectionsError.noRoute },
            pause: { _ in },
            roads: lookup
        )
        await #expect(throws: MapMatchingError.serverUnavailable) { try await matcher.matchTrace(TestRoad.bend.drive()) }
        #expect(lookup.asked == 1)
        #expect(!log.hosts.isEmpty)
    }

    @Test("A server that refused a road download rests for the next one, as it does for limits")
    func roadDownloadsShareRestRules() async {
        let log = RoadHostLog()
        let refusals = OverpassRefusals()
        let transport: RoadGraphSource.Transport = { request in
            log.note(request)
            return request.url?.host == "overpass.private.coffee"
                ? roadReply("", status: 429, to: request)
                : roadReply(RoadFixture.json, to: request)
        }
        let source = OverpassRoadSource(transport: transport, queue: OverpassQueue(), refusals: refusals)
        let tiles = RoadBand.tiles(near: RoadFixture.at(500, 0))
        #expect(await source.roads(for: tiles)?.tiles == tiles)
        #expect(await source.roads(for: tiles) != nil)
        #expect(log.hosts == ["overpass.private.coffee", "overpass-api.de", "overpass-api.de"])
    }

    @Test("Limits saved more than 30 days ago still show when the map servers cannot be reached")
    func oldLimitsSurviveLostSignal() async {
        let directory = roadCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let route = [CLLocationCoordinate2D(latitude: 0, longitude: 0), CLLocationCoordinate2D(latitude: 0.001, longitude: 0)]
        let body = #"{"elements":[{"type":"way","id":1,"tags":{"highway":"residential","maxspeed":"25 mph"},"#
            + #""geometry":[{"lat":0,"lon":0},{"lat":0.001,"lon":0}]}]}"#
        let base = Date()
        let warm = OSMSpeedLimitService(
            transport: { roadReply(body, to: $0) }, cacheDirectory: directory, now: { base }
        )
        await warm.prefetch(for: route, routeKey: "commute")

        let offline = OSMSpeedLimitService(
            transport: { _ in throw URLError(.notConnectedToInternet) },
            cacheDirectory: directory,
            now: { base.addingTimeInterval(45 * 24 * 3600) }
        )
        await offline.prefetch(for: route, routeKey: "commute")
        let limit = offline.speedLimit(at: CLLocationCoordinate2D(latitude: 0.0005, longitude: 0), heading: nil)
        #expect(limit?.mph == 25)
    }
}

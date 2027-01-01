import Testing
import Foundation
import CoreLocation
@testable import Steddi

// MARK: - Shared Helpers

/// Records requests and serves canned responses. Keeps tests fully network-free.
private final class TransportStub: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private let handler: @Sendable (URLRequest) throws -> (Data, URLResponse)

    init(handler: @escaping @Sendable (URLRequest) throws -> (Data, URLResponse)) {
        self.handler = handler
    }

    var requests: [URLRequest] {
        lock.withLock { recorded }
    }

    var transport: OSMSpeedLimitService.Transport {
        { request in
            self.lock.withLock { self.recorded.append(request) }
            return try self.handler(request)
        }
    }
}

/// Single-shot async gate: `wait()` suspends until `open()` is called.
private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        let resumed: [CheckedContinuation<Void, Never>] = lock.withLock {
            isOpen = true
            let waiting = waiters
            waiters = []
            return waiting
        }
        for waiter in resumed { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow: Bool = lock.withLock {
                if isOpen { return true }
                waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

private func httpResponse(status: Int, data: Data = Data(), url: URL?) -> (Data, URLResponse) {
    let response = HTTPURLResponse(
        url: url ?? URL(fileURLWithPath: "/"),
        statusCode: status,
        httpVersion: nil,
        headerFields: nil
    )
    return (data, response ?? URLResponse())
}

private func httpOK(_ data: Data, url: URL?) -> (Data, URLResponse) {
    httpResponse(status: 200, data: data, url: url)
}

private func wayJSON(id: Int, highway: String, maxspeed: String?, coords: [(Double, Double)]) -> String {
    var tags = #""highway":"\#(highway)""#
    if let maxspeed {
        tags += #","maxspeed":"\#(maxspeed)""#
    }
    let geometry = coords.map { #"{"lat":\#($0.0),"lon":\#($0.1)}"# }.joined(separator: ",")
    return #"{"type":"way","id":\#(id),"tags":{\#(tags)},"geometry":[\#(geometry)]}"#
}

private func overpassData(_ elements: String...) -> Data {
    Data(#"{"version":0.6,"elements":[\#(elements.joined(separator: ","))]}"#.utf8)
}

private func tempCacheDirectory() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("OSMSpeedLimitTests-\(UUID().uuidString)", isDirectory: true)
}

private func coord(_ lat: Double, _ lon: Double) -> CLLocationCoordinate2D {
    CLLocationCoordinate2D(latitude: lat, longitude: lon)
}

private func makeWay(id: Int, mph: Double, estimated: Bool = false, coords: [(Double, Double)]) -> SpeedLimitWay {
    SpeedLimitWay(
        wayID: id,
        limitMph: mph,
        isEstimated: estimated,
        geometry: coords.map { SpeedLimitPoint(lat: $0.0, lon: $0.1) }
    )
}

@MainActor
private func makeOfflineService(cacheDirectory: URL? = nil) -> OSMSpeedLimitService {
    OSMSpeedLimitService(
        transport: { _ in throw URLError(.notConnectedToInternet) },
        cacheDirectory: cacheDirectory ?? tempCacheDirectory()
    )
}

// MARK: - Maxspeed Parsing

@Suite("OSMSpeedLimitService.parseMaxspeed")
struct OSMSpeedLimitParseMaxspeedTests {

    @Test("mph value parses directly")
    func mphValue() {
        #expect(OSMSpeedLimitService.parseMaxspeed("35 mph") == 35)
    }

    @Test("mph without space parses")
    func mphNoSpace() {
        #expect(OSMSpeedLimitService.parseMaxspeed("65mph") == 65)
    }

    @Test("Uppercase MPH parses")
    func mphUppercase() {
        #expect(OSMSpeedLimitService.parseMaxspeed("25 MPH") == 25)
    }

    @Test("Bare number is km/h converted to mph")
    func bareNumberIsKmh() throws {
        let result = try #require(OSMSpeedLimitService.parseMaxspeed("50"))
        #expect(abs(result - 31.06855) < 0.001)
    }

    @Test("Explicit km/h suffix converts to mph")
    func explicitKmh() throws {
        let result = try #require(OSMSpeedLimitService.parseMaxspeed("30 km/h"))
        #expect(abs(result - 18.64113) < 0.001)
    }

    @Test("none returns nil")
    func noneValue() {
        #expect(OSMSpeedLimitService.parseMaxspeed("none") == nil)
    }

    @Test("signals returns nil")
    func signalsValue() {
        #expect(OSMSpeedLimitService.parseMaxspeed("signals") == nil)
    }

    @Test("walk returns nil")
    func walkValue() {
        #expect(OSMSpeedLimitService.parseMaxspeed("walk") == nil)
    }

    @Test("Garbage returns nil")
    func garbageValue() {
        #expect(OSMSpeedLimitService.parseMaxspeed("fast") == nil)
    }

    @Test("Empty string returns nil")
    func emptyValue() {
        #expect(OSMSpeedLimitService.parseMaxspeed("") == nil)
    }

    @Test("nil returns nil")
    func nilValue() {
        #expect(OSMSpeedLimitService.parseMaxspeed(nil) == nil)
    }

    @Test("Zero returns nil")
    func zeroValue() {
        #expect(OSMSpeedLimitService.parseMaxspeed("0") == nil)
    }

    @Test("Negative returns nil")
    func negativeValue() {
        #expect(OSMSpeedLimitService.parseMaxspeed("-10") == nil)
    }

    @Test("Surrounding whitespace is trimmed")
    func whitespacePadded() {
        #expect(OSMSpeedLimitService.parseMaxspeed("  35 mph  ") == 35)
    }

    @Test("Uppercase KM/H suffix converts")
    func uppercaseKmh() throws {
        let result = try #require(OSMSpeedLimitService.parseMaxspeed("30 KM/H"))
        #expect(abs(result - 18.64113) < 0.001)
    }

    @Test("Decimal bare value converts as km/h")
    func decimalKmh() throws {
        let result = try #require(OSMSpeedLimitService.parseMaxspeed("32.5"))
        #expect(abs(result - 32.5 * 0.621371) < 0.001)
    }

    @Test("Multi-value tag returns nil (falls back to class default)")
    func multiValueTag() {
        #expect(OSMSpeedLimitService.parseMaxspeed("30 mph;45 mph") == nil)
    }

    @Test("Knots unit returns nil")
    func knotsUnit() {
        #expect(OSMSpeedLimitService.parseMaxspeed("10 knots") == nil)
    }

    @Test("variable returns nil")
    func variableValue() {
        #expect(OSMSpeedLimitService.parseMaxspeed("variable") == nil)
    }
}

// MARK: - Highway Class Defaults

@Suite("OSMSpeedLimitService.defaultSpeedMph")
struct OSMSpeedLimitClassDefaultTests {

    @Test("Highway class defaults", arguments: [
        ("motorway", 65.0),
        ("trunk", 55.0),
        ("primary", 45.0),
        ("secondary", 40.0),
        ("tertiary", 35.0),
        ("unclassified", 35.0),
        ("residential", 25.0),
        ("motorway_link", 35.0),
        ("trunk_link", 35.0),
        ("primary_link", 35.0),
        ("secondary_link", 35.0),
        ("tertiary_link", 35.0),
    ])
    func classDefault(highway: String, expected: Double) {
        #expect(OSMSpeedLimitService.defaultSpeedMph(forHighwayClass: highway) == expected)
    }

    @Test("Unknown class returns nil")
    func unknownClass() {
        #expect(OSMSpeedLimitService.defaultSpeedMph(forHighwayClass: "footway") == nil)
        #expect(OSMSpeedLimitService.defaultSpeedMph(forHighwayClass: "cycleway") == nil)
    }
}

// MARK: - Overpass Response Parsing

@Suite("OSMSpeedLimitService.parseOverpassResponse")
struct OSMSpeedLimitResponseParsingTests {

    @Test("Tagged maxspeed way is not estimated")
    func taggedWay() throws {
        let data = overpassData(wayJSON(id: 7, highway: "residential", maxspeed: "25 mph", coords: [(0, 0), (0.001, 0)]))
        let ways = try OSMSpeedLimitService.parseOverpassResponse(data)
        #expect(ways.count == 1)
        #expect(ways.first?.wayID == 7)
        #expect(ways.first?.limitMph == 25)
        #expect(ways.first?.isEstimated == false)
    }

    @Test("Missing maxspeed falls back to class default, marked estimated")
    func missingMaxspeed() throws {
        let data = overpassData(wayJSON(id: 8, highway: "motorway", maxspeed: nil, coords: [(0, 0), (0.001, 0)]))
        let ways = try OSMSpeedLimitService.parseOverpassResponse(data)
        #expect(ways.first?.limitMph == 65)
        #expect(ways.first?.isEstimated == true)
    }

    @Test("Unparseable maxspeed falls back to class default, marked estimated")
    func unparseableMaxspeed() throws {
        let data = overpassData(wayJSON(id: 9, highway: "trunk", maxspeed: "none", coords: [(0, 0), (0.001, 0)]))
        let ways = try OSMSpeedLimitService.parseOverpassResponse(data)
        #expect(ways.first?.limitMph == 55)
        #expect(ways.first?.isEstimated == true)
    }

    @Test("Way with single geometry point is skipped")
    func singlePointGeometry() throws {
        let data = overpassData(wayJSON(id: 10, highway: "primary", maxspeed: "45 mph", coords: [(0, 0)]))
        let ways = try OSMSpeedLimitService.parseOverpassResponse(data)
        #expect(ways.isEmpty)
    }

    @Test("Unknown class without maxspeed is skipped")
    func unknownClassSkipped() throws {
        let data = overpassData(wayJSON(id: 11, highway: "service", maxspeed: nil, coords: [(0, 0), (0.001, 0)]))
        let ways = try OSMSpeedLimitService.parseOverpassResponse(data)
        #expect(ways.isEmpty)
    }

    @Test("Malformed JSON throws")
    func malformedJSON() {
        #expect(throws: (any Error).self) {
            try OSMSpeedLimitService.parseOverpassResponse(Data("not json".utf8))
        }
    }
}

// MARK: - Downsampling & Query Building

@Suite("OSMSpeedLimitService downsampling and query")
struct OSMSpeedLimitDownsampleTests {

    @Test("Collinear points collapse to endpoints")
    func collinearCollapses() {
        let line = (0..<100).map { coord(Double($0) * 0.0001, 0) }
        let result = OSMSpeedLimitService.downsample(line, tolerance: 25, maxPoints: 250)
        #expect(result.count == 2)
        #expect(result.first?.latitude == 0)
        #expect(result.last?.latitude == line.last?.latitude)
    }

    @Test("Zigzag polyline is capped at maxPoints with endpoints preserved")
    func capAtMaxPoints() {
        // 66m lateral swings survive a 25m RDP tolerance, forcing the cap.
        let zigzag = (0..<1000).map { coord(Double($0) * 0.0001, $0 % 2 == 0 ? 0 : 0.0006) }
        let result = OSMSpeedLimitService.downsample(zigzag, tolerance: 25, maxPoints: 250)
        #expect(result.count <= 250)
        #expect(result.count > 2)
        #expect(result.first?.latitude == zigzag.first?.latitude)
        #expect(result.last?.latitude == zigzag.last?.latitude)
    }

    @Test("Two points pass through unchanged")
    func twoPointsUnchanged() {
        let pair = [coord(0, 0), coord(0.001, 0.001)]
        let result = OSMSpeedLimitService.downsample(pair, tolerance: 25, maxPoints: 250)
        #expect(result.count == 2)
    }

    @Test("Query has one around clause for small polylines")
    func singleAroundClause() {
        let query = OSMSpeedLimitService.overpassQuery(for: [coord(33.1, -117.2), coord(33.2, -117.3)])
        #expect(query.hasPrefix("[out:json][timeout:25];"))
        #expect(query.hasSuffix("out tags geom;"))
        #expect(query.components(separatedBy: "way(around:35,").count - 1 == 1)
        #expect(query.contains("33.100000,-117.200000,33.200000,-117.300000"))
        #expect(query.contains(#"["highway"~"^(motorway|trunk|primary|secondary|tertiary|unclassified|residential|motorway_link|trunk_link|primary_link|secondary_link|tertiary_link)$"]"#))
    }

    @Test("Query splits into multiple around clauses beyond 250 points")
    func multipleAroundClauses() {
        let points = (0..<260).map { coord(Double($0) * 0.0001, 0) }
        let query = OSMSpeedLimitService.overpassQuery(for: points)
        #expect(query.components(separatedBy: "way(around:35,").count - 1 == 2)
    }

    @Test("Cache key is deterministic and polyline-sensitive")
    func cacheKeyBehavior() {
        let a = [coord(0, 0), coord(0.001, 0)]
        let b = [coord(0, 0), coord(0.002, 0)]
        #expect(OSMSpeedLimitService.cacheKey(for: a) == OSMSpeedLimitService.cacheKey(for: a))
        #expect(OSMSpeedLimitService.cacheKey(for: a) != OSMSpeedLimitService.cacheKey(for: b))
        #expect(OSMSpeedLimitService.cacheKey(for: a).count == 64)
    }
}

// MARK: - Cache Round-Trip & TTL

@Suite("OSMSpeedLimitService cache", .serialized)
@MainActor
struct OSMSpeedLimitCacheTests {

    private let polyline = [coord(0, 0), coord(0.001, 0)]
    private let onRoad = coord(0.0005, 0)

    private func stub(mph: String) -> TransportStub {
        TransportStub { request in
            httpOK(overpassData(wayJSON(id: 1, highway: "residential", maxspeed: mph, coords: [(0, 0), (0.001, 0)])), url: request.url)
        }
    }

    @Test("Prefetch fetches once and serves lookups")
    func prefetchFetches() async {
        let directory = tempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transport = stub(mph: "25 mph")
        let service = OSMSpeedLimitService(transport: transport.transport, cacheDirectory: directory)
        await service.prefetch(for: polyline, routeKey: "route-1")

        #expect(transport.requests.count == 1)
        #expect(service.loadedRouteKey == "route-1")
        #expect(transport.requests.first?.httpMethod == "POST")
        #expect(transport.requests.first?.httpBody?.starts(with: Data("data=".utf8)) == true)

        let result = service.speedLimit(at: onRoad, heading: nil)
        #expect(result?.mph == 25)
        #expect(result?.isEstimated == false)
    }

    /// Models the off-route splice recovery re-prefetch (HomeView.splice ->
    /// wireSpeedLimits). After an off-route splice rebuilds the route onto a
    /// recovery detour, wireSpeedLimits is re-called with the new combined
    /// geometry. This must re-key the index onto the detour corridor: the
    /// detour's road resolves to its posted limit, and the ORIGINAL corridor's
    /// limit is no longer served (otherwise the driver gets a stale limit on
    /// the detour wherever it brushes an old way).
    @Test("Re-prefetch onto a recovery corridor swaps the index off the original route")
    func reprefetchSwapsCorridor() async {
        let directory = tempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        // Original corridor: a residential road at 25 mph.
        let originalLine = [coord(0, 0), coord(0.001, 0)]
        let originalRoad = coord(0.0005, 0)
        // Recovery detour corridor: a disjoint road at 45 mph.
        let detourLine = [coord(0.01, 0.01), coord(0.011, 0.01)]
        let detourRoad = coord(0.0105, 0.01)

        let transport = TransportStub { request in
            // Serve whichever way matches the prefetch's bounding region. The
            // detour query is centered far from the original, so a single stub
            // keyed on the request body distinguishes them.
            let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            if body.contains("0.01") {
                return httpOK(overpassData(wayJSON(id: 2, highway: "secondary", maxspeed: "45 mph", coords: [(0.01, 0.01), (0.011, 0.01)])), url: request.url)
            }
            return httpOK(overpassData(wayJSON(id: 1, highway: "residential", maxspeed: "25 mph", coords: [(0, 0), (0.001, 0)])), url: request.url)
        }
        let service = OSMSpeedLimitService(transport: transport.transport, cacheDirectory: directory)

        // Original route prefetch (mirrors beginNavigation's wireSpeedLimits).
        await service.prefetch(for: originalLine, routeKey: "original")
        #expect(service.loadedRouteKey == "original")
        #expect(service.speedLimit(at: originalRoad, heading: nil)?.mph == 25)

        // Splice re-prefetch onto the recovery detour (the new combined geometry).
        await service.prefetch(for: detourLine, routeKey: "detour")
        #expect(service.loadedRouteKey == "detour")
        // The detour's posted limit is now available on the geometry we steer onto.
        #expect(service.speedLimit(at: detourRoad, heading: nil)?.mph == 45)
        // The original corridor's stale limit is gone — the index swapped fully.
        #expect(service.speedLimit(at: originalRoad, heading: nil) == nil)
    }

    /// Models the AD-HOC (search-nav) mid-drive Apple-Maps reroute path
    /// (HomeView.handleOffRoute's ad-hoc branch -> engine.stopNavigation() +
    /// engine.startNavigation(route:) -> wireSpeedLimits/wireSpeedCameras). When
    /// an ad-hoc drive deviates and reroutes onto a fresh MKRoute, the engine is
    /// re-pointed at entirely new geometry; the OSM index must re-key to that new
    /// corridor. Previously this branch (unlike the saved-route splice) never
    /// re-warmed the corridor, so the driver kept the ORIGINAL route's index for
    /// the rest of the drive — losing posted limits on the new geometry and being
    /// served the abandoned route's limit wherever the new path brushed an old
    /// way. With the fix, the re-warm swaps the index onto the reroute corridor.
    @Test("Ad-hoc Apple-Maps reroute re-warm swaps the index onto the new corridor")
    func adHocRerouteReWarmsCorridor() async {
        let directory = tempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        // Original ad-hoc route corridor: a residential road at 25 mph.
        let originalLine = [coord(0, 0), coord(0.001, 0)]
        let originalRoad = coord(0.0005, 0)
        // Apple-Maps reroute corridor (disjoint geometry): a road at 55 mph.
        let rerouteLine = [coord(0.02, 0.02), coord(0.021, 0.02)]
        let rerouteRoad = coord(0.0205, 0.02)

        let transport = TransportStub { request in
            let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            if body.contains("0.02") {
                return httpOK(overpassData(wayJSON(id: 2, highway: "primary", maxspeed: "55 mph", coords: [(0.02, 0.02), (0.021, 0.02)])), url: request.url)
            }
            return httpOK(overpassData(wayJSON(id: 1, highway: "residential", maxspeed: "25 mph", coords: [(0, 0), (0.001, 0)])), url: request.url)
        }
        let service = OSMSpeedLimitService(transport: transport.transport, cacheDirectory: directory)

        // Nav start warms the original ad-hoc corridor (beginNavigation's wire).
        await service.prefetch(for: originalLine, routeKey: "adhoc-original")
        #expect(service.loadedRouteKey == "adhoc-original")
        #expect(service.speedLimit(at: originalRoad, heading: nil)?.mph == 25)

        // Off-route -> Apple-Maps reroute restarts the engine onto new geometry;
        // the fix re-warms the corridor for that geometry (the re-wire call).
        await service.prefetch(for: rerouteLine, routeKey: "adhoc-reroute")
        #expect(service.loadedRouteKey == "adhoc-reroute")
        // Posted limits are available on the geometry we're now steering onto.
        #expect(service.speedLimit(at: rerouteRoad, heading: nil)?.mph == 55)
        // The abandoned route's limit is gone — no stale limit on the reroute.
        #expect(service.speedLimit(at: originalRoad, heading: nil) == nil)
    }

    /// The stale-limit window: on a route switch / recovery splice that misses the
    /// disk cache, the new corridor's prefetch awaits a multi-second Overpass
    /// fetch. While that fetch is in flight, `speedLimit(at:)` must NOT keep
    /// answering from the PREVIOUS route's index (the bug) — it must return nil so
    /// callers fall back to the per-step instruction estimate. We hold the new
    /// corridor's fetch in flight and assert the old corridor's limit is already
    /// gone mid-fetch, then released and the new corridor's limit installs.
    @Test("A corridor-change prefetch clears the stale index up front, not just on completion")
    func corridorChangeClearsStaleIndexBeforeFetchCompletes() async {
        let directory = tempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let originalLine = [coord(0, 0), coord(0.001, 0)]
        let originalRoad = coord(0.0005, 0)
        let newLine = [coord(2, 2), coord(2.001, 2)]
        let newRoad = coord(2.0005, 2)

        let counter = CallCounter()
        let arrived = AsyncGate()
        let release = AsyncGate()

        // First request = original corridor (returns immediately, installs 25).
        // Second request = new corridor: announce arrival, then block until released
        // so the test can observe the in-flight window.
        let transport: OSMSpeedLimitService.Transport = { request in
            if counter.next() == 1 {
                return httpOK(overpassData(wayJSON(id: 1, highway: "residential", maxspeed: "25 mph", coords: [(0, 0), (0.001, 0)])), url: request.url)
            }
            arrived.open()
            await release.wait()
            return httpOK(overpassData(wayJSON(id: 2, highway: "secondary", maxspeed: "45 mph", coords: [(2, 2), (2.001, 2)])), url: request.url)
        }
        let service = OSMSpeedLimitService(transport: transport, cacheDirectory: directory)

        // Original route loaded and serving its limit.
        await service.prefetch(for: originalLine, routeKey: "original")
        #expect(service.speedLimit(at: originalRoad, heading: nil)?.mph == 25)

        // Switch onto the new corridor (cache miss) — hold its fetch in flight.
        let switchTask = Task { await service.prefetch(for: newLine, routeKey: "new") }
        await arrived.wait()

        // MID-FETCH: the old corridor's stale limit must already be gone, and
        // loadedRouteKey nil, rather than serving "original" until the new install.
        #expect(service.speedLimit(at: originalRoad, heading: nil) == nil,
                "The previous route's limit must not be served while the new corridor's prefetch is in flight")
        #expect(service.loadedRouteKey == nil)

        // Let the new corridor's fetch finish; its index installs.
        release.open()
        await switchTask.value
        #expect(service.loadedRouteKey == "new")
        #expect(service.speedLimit(at: newRoad, heading: nil)?.mph == 45)
        #expect(service.speedLimit(at: originalRoad, heading: nil) == nil)
    }

    @Test("Cache hit short-circuits the network")
    func cacheHitSkipsNetwork() async {
        let directory = tempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let base = Date()
        let first = stub(mph: "25 mph")
        let warm = OSMSpeedLimitService(transport: first.transport, cacheDirectory: directory, now: { base })
        await warm.prefetch(for: polyline, routeKey: "route-1")
        #expect(first.requests.count == 1)

        // Second service, 29 days later: still inside TTL, network never touched.
        let second = stub(mph: "99 mph")
        let cached = OSMSpeedLimitService(
            transport: second.transport,
            cacheDirectory: directory,
            now: { base.addingTimeInterval(29 * 24 * 3600) }
        )
        await cached.prefetch(for: polyline, routeKey: "route-1")

        #expect(second.requests.isEmpty)
        #expect(cached.speedLimit(at: onRoad, heading: nil)?.mph == 25)
    }

    @Test("Expired cache refetches after 30 days")
    func ttlExpiryRefetches() async {
        let directory = tempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let base = Date()
        let first = stub(mph: "25 mph")
        let warm = OSMSpeedLimitService(transport: first.transport, cacheDirectory: directory, now: { base })
        await warm.prefetch(for: polyline, routeKey: "route-1")
        #expect(first.requests.count == 1)

        let second = stub(mph: "35 mph")
        let expired = OSMSpeedLimitService(
            transport: second.transport,
            cacheDirectory: directory,
            now: { base.addingTimeInterval(31 * 24 * 3600) }
        )
        await expired.prefetch(for: polyline, routeKey: "route-1")

        #expect(second.requests.count == 1)
        #expect(expired.speedLimit(at: onRoad, heading: nil)?.mph == 35)
    }

    @Test("Failed mirror rotates to the next endpoint")
    func mirrorRotation() async {
        let directory = tempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transport = TransportStub { request in
            if request.url?.host?.contains("overpass.private.coffee") == true {
                throw URLError(.timedOut)
            }
            return httpOK(overpassData(wayJSON(id: 1, highway: "residential", maxspeed: "25 mph", coords: [(0, 0), (0.001, 0)])), url: request.url)
        }
        let service = OSMSpeedLimitService(transport: transport.transport, cacheDirectory: directory)
        await service.prefetch(for: polyline, routeKey: "route-1")

        #expect(transport.requests.count == 2)
        #expect(transport.requests.first?.url?.host?.contains("overpass.private.coffee") == true)
        #expect(transport.requests.last?.url?.host?.contains("overpass-api.de") == true)
        #expect(service.speedLimit(at: onRoad, heading: nil)?.mph == 25)
    }

    @Test("Every Overpass request carries the exact identifying User-Agent")
    func userAgentOnEveryRequest() async {
        let directory = tempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        // All mirrors fail so every endpoint is exercised in one prefetch.
        let transport = TransportStub { _ in throw URLError(.timedOut) }
        let service = OSMSpeedLimitService(transport: transport.transport, cacheDirectory: directory)
        await service.prefetch(for: polyline, routeKey: "route-1")

        #expect(transport.requests.count == 2)
        for request in transport.requests {
            #expect(request.value(forHTTPHeaderField: "User-Agent") == "Steddi/1.0 (steddi.io)")
        }
    }

    @Test("All mirrors failing leaves no data and no cache")
    func allMirrorsFail() async {
        let directory = tempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transport = TransportStub { _ in throw URLError(.timedOut) }
        let service = OSMSpeedLimitService(transport: transport.transport, cacheDirectory: directory)
        await service.prefetch(for: polyline, routeKey: "route-1")

        #expect(transport.requests.count == 2)
        #expect(service.loadedRouteKey == nil)
        #expect(service.speedLimit(at: onRoad, heading: nil) == nil)
    }

    @Test("429 rate limit rotates to the next mirror")
    func rateLimitRotates() async {
        let directory = tempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transport = TransportStub { request in
            if request.url?.host?.contains("overpass.private.coffee") == true {
                return httpResponse(status: 429, url: request.url)
            }
            return httpOK(overpassData(wayJSON(id: 1, highway: "residential", maxspeed: "25 mph", coords: [(0, 0), (0.001, 0)])), url: request.url)
        }
        let service = OSMSpeedLimitService(transport: transport.transport, cacheDirectory: directory)
        await service.prefetch(for: polyline, routeKey: "route-1")

        #expect(transport.requests.count == 2)
        #expect(service.speedLimit(at: onRoad, heading: nil)?.mph == 25)
    }

    @Test("Server error rotates to the next mirror")
    func serverErrorRotates() async {
        let directory = tempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transport = TransportStub { request in
            if request.url?.host?.contains("overpass.private.coffee") == true {
                return httpResponse(status: 504, url: request.url)
            }
            return httpOK(overpassData(wayJSON(id: 1, highway: "residential", maxspeed: "25 mph", coords: [(0, 0), (0.001, 0)])), url: request.url)
        }
        let service = OSMSpeedLimitService(transport: transport.transport, cacheDirectory: directory)
        await service.prefetch(for: polyline, routeKey: "route-1")

        #expect(transport.requests.count == 2)
        #expect(service.speedLimit(at: onRoad, heading: nil)?.mph == 25)
    }

    @Test("Deterministic 4xx aborts without trying the remaining mirrors")
    func badRequestDoesNotRotate() async {
        let directory = tempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transport = TransportStub { request in
            httpResponse(status: 400, url: request.url)
        }
        let service = OSMSpeedLimitService(transport: transport.transport, cacheDirectory: directory)
        await service.prefetch(for: polyline, routeKey: "route-1")

        #expect(transport.requests.count == 1)
        #expect(service.loadedRouteKey == nil)
        #expect(service.speedLimit(at: onRoad, heading: nil) == nil)
    }

    @Test("Cancellation stops mirror rotation immediately", arguments: [true, false])
    func cancellationStopsRotation(swiftCancellation: Bool) async {
        let directory = tempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transport = TransportStub { _ in
            if swiftCancellation { throw CancellationError() }
            throw URLError(.cancelled)
        }
        let service = OSMSpeedLimitService(transport: transport.transport, cacheDirectory: directory)
        await service.prefetch(for: polyline, routeKey: "route-1")

        #expect(transport.requests.count == 1)
        #expect(service.loadedRouteKey == nil)
    }

    @Test("Corrupt cache file is ignored and prefetch falls back to the network")
    func corruptCacheFallsBack() async throws {
        let directory = tempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        // Truncated JSON at the exact path the prefetch will read.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let key = OSMSpeedLimitService.cacheKey(for: polyline)
        try Data(#"{"ways":[{"wayID":1,"limit"#.utf8).write(to: directory.appendingPathComponent("\(key).json"))

        let transport = stub(mph: "25 mph")
        let service = OSMSpeedLimitService(transport: transport.transport, cacheDirectory: directory)
        await service.prefetch(for: polyline, routeKey: "route-1")

        #expect(transport.requests.count == 1)
        #expect(service.loadedRouteKey == "route-1")
        #expect(service.speedLimit(at: onRoad, heading: nil)?.mph == 25)
    }

    @Test("In-flight stale prefetch cannot clobber a newer route's data")
    func stalePrefetchCannotClobber() async {
        let directory = tempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let stalePolyline = [coord(1, 1), coord(1.001, 1)]
        let arrived = AsyncGate()
        let release = AsyncGate()
        let counter = CallCounter()

        // The first request belongs to the stale route: hold it in flight
        // until the fresh route has fully loaded, then let it finish last.
        let transport: OSMSpeedLimitService.Transport = { request in
            if counter.next() == 1 {
                arrived.open()
                await release.wait()
                return httpOK(overpassData(wayJSON(id: 1, highway: "residential", maxspeed: "99 mph", coords: [(1, 1), (1.001, 1)])), url: request.url)
            }
            return httpOK(overpassData(wayJSON(id: 2, highway: "residential", maxspeed: "25 mph", coords: [(0, 0), (0.001, 0)])), url: request.url)
        }

        let service = OSMSpeedLimitService(transport: transport, cacheDirectory: directory)
        let staleTask = Task { await service.prefetch(for: stalePolyline, routeKey: "stale") }
        await arrived.wait()

        await service.prefetch(for: polyline, routeKey: "fresh")
        #expect(service.loadedRouteKey == "fresh")
        #expect(service.isPrefetching == false)

        release.open()
        await staleTask.value

        // The slow stale fetch landed last but must not have been installed.
        #expect(service.loadedRouteKey == "fresh")
        #expect(service.isPrefetching == false)
        #expect(service.speedLimit(at: onRoad, heading: nil)?.mph == 25)
        #expect(service.speedLimit(at: coord(1.0005, 1), heading: nil) == nil)
    }

    @Test("Failed prefetch for a new route clears the previous route's index")
    func failedPrefetchClearsStaleIndex() async {
        let directory = tempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        // Two geographically distinct routes. The first loads successfully; the
        // second's prefetch fails on every mirror. Route A's first mirror
        // succeeds in one request; route B then fails on every mirror —
        // so the first request is route A and every later one is route B.
        let firstPolyline = [coord(0, 0), coord(0.001, 0)]
        let secondPolyline = [coord(5, 5), coord(5.001, 5)]
        let firstOnRoad = coord(0.0005, 0)
        let counter = CallCounter()

        let transport: OSMSpeedLimitService.Transport = { request in
            if counter.next() == 1 {
                return httpOK(overpassData(wayJSON(id: 1, highway: "residential", maxspeed: "25 mph", coords: [(0, 0), (0.001, 0)])), url: request.url)
            }
            throw URLError(.timedOut)
        }
        let service = OSMSpeedLimitService(transport: transport, cacheDirectory: directory)

        await service.prefetch(for: firstPolyline, routeKey: "route-A")
        #expect(service.loadedRouteKey == "route-A")
        #expect(service.speedLimit(at: firstOnRoad, heading: nil)?.mph == 25)

        // Switch-nav to route B; its prefetch fails on all mirrors.
        await service.prefetch(for: secondPolyline, routeKey: "route-B")

        // The stale route-A index must be gone: lookups on route-A geometry
        // return nil rather than the abandoned route's limit, and loadedRouteKey
        // goes nil — it never keeps reporting the old route as still loaded.
        #expect(service.loadedRouteKey == nil)
        #expect(service.speedLimit(at: firstOnRoad, heading: nil) == nil)
    }
}

// MARK: - Spatial Lookup

@Suite("OSMSpeedLimitService.speedLimit lookup")
@MainActor
struct OSMSpeedLimitLookupTests {

    // Equator geometry: 0.0001 deg of longitude is roughly 11.1m.

    @Test("No ways loaded returns nil")
    func emptyIndex() {
        let service = makeOfflineService()
        #expect(service.speedLimit(at: coord(0, 0), heading: nil) == nil)
    }

    @Test("Nearest way wins")
    func nearestWayWins() {
        let service = makeOfflineService()
        service.loadWays([
            makeWay(id: 1, mph: 25, coords: [(0, 0), (0.001, 0)]),
            makeWay(id: 2, mph: 45, coords: [(0, 0.0002), (0.001, 0.0002)]),
        ], routeKey: "r")

        // 5.5m from way 1, 16.7m from way 2.
        let result = service.speedLimit(at: coord(0.0005, 0.00005), heading: nil)
        #expect(result?.mph == 25)
    }

    @Test("Returns estimated flag from the matched way")
    func estimatedFlagPropagates() {
        let service = makeOfflineService()
        service.loadWays([makeWay(id: 1, mph: 35, estimated: true, coords: [(0, 0), (0.001, 0)])], routeKey: "r")

        let result = service.speedLimit(at: coord(0.0005, 0), heading: nil)
        #expect(result?.mph == 35)
        #expect(result?.isEstimated == true)
    }

    @Test("No match beyond 30 meters")
    func thirtyMeterGate() {
        let service = makeOfflineService()
        service.loadWays([makeWay(id: 1, mph: 25, coords: [(0, 0), (0.001, 0)])], routeKey: "r")

        // ~22m: inside the gate.
        #expect(service.speedLimit(at: coord(0.0005, 0.0002), heading: nil) != nil)
        // ~55m: outside the gate.
        #expect(service.speedLimit(at: coord(0.0005, 0.0005), heading: nil) == nil)
    }

    @Test("Heading disambiguates crossing ways")
    func headingDisambiguation() {
        let service = makeOfflineService()
        service.loadWays([
            makeWay(id: 1, mph: 25, coords: [(0, 0.0005), (0.001, 0.0005)]),   // north-south
            makeWay(id: 2, mph: 50, coords: [(0.0005, 0), (0.0005, 0.001)]),   // east-west
        ], routeKey: "r")
        let intersection = coord(0.0005, 0.0005)

        #expect(service.speedLimit(at: intersection, heading: 0)?.mph == 25)
        #expect(service.speedLimit(at: intersection, heading: 90)?.mph == 50)
        // Reverse direction of travel still matches the east-west way (mod 180).
        #expect(service.speedLimit(at: intersection, heading: 270)?.mph == 50)
    }

    @Test("Heading more than 50 degrees off discards the only candidate")
    func headingFiltersOut() {
        let service = makeOfflineService()
        service.loadWays([makeWay(id: 1, mph: 25, coords: [(0, 0), (0.001, 0)])], routeKey: "r")

        // Way runs north-south; traveling due east should not match it.
        #expect(service.speedLimit(at: coord(0.0005, 0), heading: 90) == nil)
        // Within tolerance keeps the match.
        #expect(service.speedLimit(at: coord(0.0005, 0), heading: 40) != nil)
    }

    @Test("Hysteresis sticks with last way until challenger wins 3 lookups")
    func hysteresisSwitchesAfterThree() {
        let service = makeOfflineService()
        service.loadWays([
            makeWay(id: 1, mph: 25, coords: [(0, 0), (0.001, 0)]),
            makeWay(id: 2, mph: 45, coords: [(0, 0.0002), (0.001, 0.0002)]),
        ], routeKey: "r")

        let nearWayOne = coord(0.0005, 0.00005)  // 5.5m vs 16.7m
        let nearWayTwo = coord(0.0005, 0.00015)  // 16.7m vs 5.5m

        #expect(service.speedLimit(at: nearWayOne, heading: nil)?.mph == 25)
        #expect(service.speedLimit(at: nearWayTwo, heading: nil)?.mph == 25) // challenger lookup 1
        #expect(service.speedLimit(at: nearWayTwo, heading: nil)?.mph == 25) // challenger lookup 2
        #expect(service.speedLimit(at: nearWayTwo, heading: nil)?.mph == 45) // switches on 3
        #expect(service.speedLimit(at: nearWayTwo, heading: nil)?.mph == 45) // stays switched
    }

    @Test("Challenger within 5m margin never triggers a switch")
    func hysteresisIgnoresSmallMargin() {
        let service = makeOfflineService()
        service.loadWays([
            makeWay(id: 1, mph: 25, coords: [(0, 0), (0.001, 0)]),
            makeWay(id: 2, mph: 45, coords: [(0, 0.0002), (0.001, 0.0002)]),
        ], routeKey: "r")

        // Lock onto way 1 first.
        #expect(service.speedLimit(at: coord(0.0005, 0.00005), heading: nil)?.mph == 25)

        // Way 2 is closer here, but only by ~3m — under the 5m hysteresis margin.
        let slightlyCloserToTwo = coord(0.0005, 0.0001135)
        for _ in 0..<5 {
            #expect(service.speedLimit(at: slightlyCloserToTwo, heading: nil)?.mph == 25)
        }
    }

    @Test("Two different challengers cannot pool one hysteresis streak")
    func alternatingChallengersDoNotPool() {
        let service = makeOfflineService()
        service.loadWays([
            makeWay(id: 1, mph: 25, coords: [(0, 0), (0.001, 0)]),
            makeWay(id: 2, mph: 45, coords: [(0, 0.0003), (0.001, 0.0003)]),
            makeWay(id: 3, mph: 55, coords: [(0, -0.0003), (0.001, -0.0003)]),
        ], routeKey: "r")

        // Lock onto way 1.
        #expect(service.speedLimit(at: coord(0.0005, 0), heading: nil)?.mph == 25)

        // Alternate between points where way 2, then way 3, is the meaningfully
        // closer challenger (5.5m vs 27.8m to way 1, inside the 30m gate). Each
        // alternation restarts the streak, so way 1 must hold through all six.
        let nearWayTwo = coord(0.0005, 0.00025)
        let nearWayThree = coord(0.0005, -0.00025)
        for _ in 0..<3 {
            #expect(service.speedLimit(at: nearWayTwo, heading: nil)?.mph == 25)
            #expect(service.speedLimit(at: nearWayThree, heading: nil)?.mph == 25)
        }

        // A consistent challenger still wins after three straight lookups.
        #expect(service.speedLimit(at: nearWayTwo, heading: nil)?.mph == 25)
        #expect(service.speedLimit(at: nearWayTwo, heading: nil)?.mph == 25)
        #expect(service.speedLimit(at: nearWayTwo, heading: nil)?.mph == 45)
    }

    @Test("Hysteresis resets when last way drops out of range")
    func hysteresisResetsWhenLastWayGone() {
        let service = makeOfflineService()
        service.loadWays([
            makeWay(id: 1, mph: 25, coords: [(0, 0), (0.001, 0)]),
            makeWay(id: 2, mph: 45, coords: [(0, 0.0005), (0.001, 0.0005)]),
        ], routeKey: "r")

        // Lock onto way 1, then jump next to way 2 (way 1 now ~44m away, out of range).
        #expect(service.speedLimit(at: coord(0.0005, 0.00005), heading: nil)?.mph == 25)
        #expect(service.speedLimit(at: coord(0.0005, 0.00045), heading: nil)?.mph == 45)
    }

    @Test("Driver leaving onto a tightly-parallel road eventually updates the limit")
    func staleWayAgesOutWhenDriverLeaves() {
        let service = makeOfflineService()
        // Way A (25 mph) and way B (45 mph) run parallel ~7.8m apart — close
        // enough that B never gets more than the 5m hysteresis margin nearer
        // than A. The fast streak can never accrue here, so before the age-out
        // rule the readout would pin to A's 25 forever.
        service.loadWays([
            makeWay(id: 1, mph: 25, coords: [(0, 0), (0.0020, 0)]),
            makeWay(id: 2, mph: 45, coords: [(0, 0.00007), (0.0020, 0.00007)]),
        ], routeKey: "r")

        // Lock onto way A: sitting right on it (0m to A, 7.8m to B).
        #expect(service.speedLimit(at: coord(0.0002, 0), heading: nil)?.mph == 25)

        // Driver crosses onto way B and drives along it: B is now ~2.2m vs A's
        // ~5.6m (B strictly nearer, but only ~3.3m — inside the 5m margin).
        // Sustained, the driver has clearly left A; the readout must update to
        // B's 45 rather than staying pinned to the stale way.
        let onWayB = coord(0.0004, 0.00005)
        var switched = false
        // Generously more lookups than the (private) age-out threshold of 8.
        for _ in 0..<15 {
            if service.speedLimit(at: onWayB, heading: nil)?.mph == 45 {
                switched = true
                break
            }
        }
        #expect(switched)
        // And it stays on B afterward.
        #expect(service.speedLimit(at: onWayB, heading: nil)?.mph == 45)
    }

    @Test("Bearing delta folds across 180 degrees")
    func bearingDeltaFolds() {
        #expect(OSMSpeedLimitService.bearingDelta(0, 180) == 0)
        #expect(OSMSpeedLimitService.bearingDelta(0, 170) == 10)
        #expect(OSMSpeedLimitService.bearingDelta(350, 10) == 20)
        #expect(OSMSpeedLimitService.bearingDelta(90, 0) == 90)
    }

    @Test("Signed bearing delta preserves direction (antiparallel is ~180)")
    func signedBearingDeltaPreservesDirection() {
        // Opposite carriageways differ by ~180 here, unlike the mod-180 fold.
        #expect(OSMSpeedLimitService.signedBearingDelta(0, 180) == 180)
        #expect(OSMSpeedLimitService.signedBearingDelta(90, 270) == 180)
        // Same direction stays small, and the 360 wrap takes the short arc.
        #expect(OSMSpeedLimitService.signedBearingDelta(0, 10) == 10)
        #expect(OSMSpeedLimitService.signedBearingDelta(350, 10) == 20)
        #expect(OSMSpeedLimitService.signedBearingDelta(10, 350) == 20)
    }

    // MARK: Direction-aware carriageway gate (hairpin / reversed step)

    /// A divided road with two close, antiparallel carriageways that legitimately
    /// carry DIFFERENT posted limits (e.g. a work-zone restriction on one side).
    /// The driver has just advanced onto a hairpin step that reverses direction:
    /// they now travel WEST. The probe coordinate sits nearer the EASTBOUND
    /// carriageway, so the default mod-180 gate (which folds opposing bearings
    /// together) lets the nearer-but-wrong eastbound way win — publishing the
    /// opposite carriageway's limit. The direction-aware gate rejects the
    /// antiparallel eastbound way outright and serves the correct westbound limit.
    @Test("Hairpin/reversed step resolves the correct carriageway with the direction-aware gate")
    func directionAwarePicksCorrectCarriageway() {
        let service = makeOfflineService()
        // Eastbound carriageway (bearing ~90) at the equator, limit 65.
        // Westbound carriageway (bearing ~270) ~11m north, limit 45.
        service.loadWays([
            makeWay(id: 1, mph: 65, coords: [(0, 0), (0, 0.001)]),            // W->E
            makeWay(id: 2, mph: 45, coords: [(0.0001, 0.001), (0.0001, 0)]),  // E->W
        ], routeKey: "r")

        // Sit nearer the eastbound carriageway (~2.2m from it, ~8.9m from the
        // westbound one) while heading WEST onto the reversed step.
        let probe = coord(0.00002, 0.0005)
        let westbound = 270.0

        // Default mod-180 gate: both carriageways pass the heading fold, so the
        // nearer (wrong, eastbound) one wins — the bug.
        #expect(service.speedLimit(at: probe, heading: westbound)?.mph == 65)

        // Direction-aware gate: the antiparallel eastbound way is rejected, so
        // the correct westbound limit surfaces despite being farther.
        let fresh = makeOfflineService()
        fresh.loadWays([
            makeWay(id: 1, mph: 65, coords: [(0, 0), (0, 0.001)]),
            makeWay(id: 2, mph: 45, coords: [(0.0001, 0.001), (0.0001, 0)]),
        ], routeKey: "r")
        #expect(fresh.speedLimit(at: probe, heading: westbound, directionAware: true)?.mph == 45)
    }

    @Test("Direction-aware gate still matches the same-direction carriageway")
    func directionAwareKeepsSameDirection() {
        let service = makeOfflineService()
        // Single eastbound way (bearing ~90), limit 55.
        service.loadWays([makeWay(id: 1, mph: 55, coords: [(0, 0), (0, 0.001)])], routeKey: "r")
        let probe = coord(0, 0.0005)

        // Traveling east (same direction) still matches under the signed gate.
        #expect(service.speedLimit(at: probe, heading: 90, directionAware: true)?.mph == 55)
        // A small curve within tolerance still matches.
        #expect(service.speedLimit(at: probe, heading: 130, directionAware: true)?.mph == 55)
        // Traveling the opposite direction (west) is rejected.
        #expect(service.speedLimit(at: probe, heading: 270, directionAware: true) == nil)
    }

    // MARK: Equidistant ties

    @Test("Equidistant point keeps the previously locked way")
    func equidistantKeepsLockedWay() {
        let service = makeOfflineService()
        service.loadWays([
            makeWay(id: 1, mph: 25, coords: [(0, 0), (0.001, 0)]),
            makeWay(id: 2, mph: 45, coords: [(0, 0.0002), (0.001, 0.0002)]),
        ], routeKey: "r")

        // Lock onto way 1, then sit exactly midway between the two parallel ways.
        // The challenger is never 5m closer, so hysteresis must hold way 1 forever.
        #expect(service.speedLimit(at: coord(0.0005, 0.00005), heading: nil)?.mph == 25)
        let midpoint = coord(0.0005, 0.0001)
        for _ in 0..<10 {
            #expect(service.speedLimit(at: midpoint, heading: nil)?.mph == 25)
        }
    }

    @Test("Cold equidistant lookup returns a way and stays consistent")
    func equidistantColdLookupIsStable() throws {
        let service = makeOfflineService()
        service.loadWays([
            makeWay(id: 1, mph: 25, coords: [(0, 0), (0.001, 0)]),
            makeWay(id: 2, mph: 45, coords: [(0, 0.0002), (0.001, 0.0002)]),
        ], routeKey: "r")

        // First-ever lookup exactly midway: either way is acceptable, but the
        // choice must be locked in and never flap on repeated identical lookups.
        let midpoint = coord(0.0005, 0.0001)
        let first = try #require(service.speedLimit(at: midpoint, heading: nil))
        #expect(first.mph == 25 || first.mph == 45)
        for _ in 0..<10 {
            #expect(service.speedLimit(at: midpoint, heading: nil)?.mph == first.mph)
        }
    }

    // MARK: Heading boundary at 50 degrees

    @Test("Heading delta exactly 50 degrees still matches; just over is filtered")
    func headingBoundaryExact() {
        let service = makeOfflineService()
        // Due-north way along lon 0 at the equator: segment bearing is exactly 0.
        service.loadWays([makeWay(id: 1, mph: 25, coords: [(0, 0), (0.001, 0)])], routeKey: "r")
        let onRoad = coord(0.0005, 0)

        #expect(service.speedLimit(at: onRoad, heading: 50)?.mph == 25)
        #expect(service.speedLimit(at: onRoad, heading: 51) == nil)
    }

    @Test("Heading boundary holds across the 180-degree fold")
    func headingBoundaryFolded() {
        let service = makeOfflineService()
        service.loadWays([makeWay(id: 1, mph: 25, coords: [(0, 0), (0.001, 0)])], routeKey: "r")
        let onRoad = coord(0.0005, 0)

        // Folded delta: |0 - 130| -> 130 -> 180 - 130 = 50 (match); 129 -> 51 (filtered).
        #expect(service.speedLimit(at: onRoad, heading: 130)?.mph == 25)
        #expect(service.speedLimit(at: onRoad, heading: 129) == nil)
        // Southbound equivalents of the direct case.
        #expect(service.speedLimit(at: onRoad, heading: 230)?.mph == 25)
        #expect(service.speedLimit(at: onRoad, heading: 231) == nil)
    }

    // MARK: Grid cell boundaries

    @Test("Query point in the neighboring cell still finds the way")
    func cellBoundaryNeighborLookup() {
        let service = makeOfflineService()
        // East-west way near the top of lat cell 0 (cell size 0.001 deg).
        service.loadWays([makeWay(id: 1, mph: 25, coords: [(0.00095, 0), (0.00095, 0.001)])], routeKey: "r")

        // Query from lat cell 1, ~11m above the way.
        #expect(service.speedLimit(at: coord(0.00105, 0.0005), heading: nil)?.mph == 25)
        // And from inside the same cell, just below the boundary.
        #expect(service.speedLimit(at: coord(0.00099, 0.0005), heading: nil)?.mph == 25)
    }

    @Test("Segment spanning two cells is reachable from both")
    func segmentSpansCells() {
        let service = makeOfflineService()
        // Single segment crossing the lat 0.001 cell boundary.
        service.loadWays([makeWay(id: 1, mph: 40, coords: [(0.0005, 0), (0.0015, 0)])], routeKey: "r")

        #expect(service.speedLimit(at: coord(0.0007, 0.0001), heading: nil)?.mph == 40)  // cell 0 side
        #expect(service.speedLimit(at: coord(0.0013, 0.0001), heading: nil)?.mph == 40)  // cell 1 side
        #expect(service.speedLimit(at: coord(0.0010, 0.0001), heading: nil)?.mph == 40)  // on the boundary
    }

    @Test("Negative coordinates straddling the zero cell boundary match")
    func negativeCoordinateCellBoundary() {
        let service = makeOfflineService()
        // Way just south of the equator; query just north. floor()-based cell
        // indexing must put these in adjacent cells (-1 and 0), not the same cell.
        service.loadWays([makeWay(id: 1, mph: 30, coords: [(-0.00005, 0), (-0.00005, 0.001)])], routeKey: "r")

        #expect(service.speedLimit(at: coord(0.00005, 0.0005), heading: nil)?.mph == 30)
        #expect(service.speedLimit(at: coord(-0.00015, 0.0005), heading: nil)?.mph == 30)
    }

    @Test("Antimeridian-spanning segment is excluded from the grid")
    func antimeridianSegmentExcluded() {
        let service = makeOfflineService()
        // The wrap segment's longitude bounding box covers ~360k cells; it must
        // be skipped entirely, without breaking indexing of the normal way.
        service.loadWays([
            makeWay(id: 1, mph: 25, coords: [(0, -179.9995), (0, 179.9995)]),
            makeWay(id: 2, mph: 45, coords: [(0, 0), (0.001, 0)]),
        ], routeKey: "r")

        #expect(service.speedLimit(at: coord(0, -179.9995), heading: nil) == nil)
        #expect(service.speedLimit(at: coord(0, 179.9995), heading: nil) == nil)
        #expect(service.speedLimit(at: coord(0.0005, 0), heading: nil)?.mph == 45)
    }

    @Test("Way two cells away but outside 30m is not matched")
    func farCellNoMatch() {
        let service = makeOfflineService()
        service.loadWays([makeWay(id: 1, mph: 25, coords: [(0.0001, 0), (0.0001, 0.001)])], routeKey: "r")

        // ~211m north: out of grid neighborhood and out of the 30m gate.
        #expect(service.speedLimit(at: coord(0.002, 0.0005), heading: nil) == nil)
    }
}

// MARK: - Limits along the route

/// Straight lines near the equator: 0.0001 degrees is 11.1 m on both axes.
private func meters(_ value: Double) -> Double { value / 111_194.93 }

private func northLine(from start: Double, to end: Double, step: Double = 100, east: Double = 0) -> [CLLocationCoordinate2D] {
    var points = stride(from: start, to: end, by: step).map { coord(meters($0), meters(east)) }
    points.append(coord(meters(end), meters(east)))
    return points
}

private func wayJSON(id: Int, tags: [String: String], line: [CLLocationCoordinate2D]) -> String {
    let tagList = tags.map { #""\#($0.key)":"\#($0.value)""# }.joined(separator: ",")
    let geometry = line.map { #"{"lat":\#($0.latitude),"lon":\#($0.longitude)}"# }.joined(separator: ",")
    return #"{"type":"way","id":\#(id),"tags":{\#(tagList)},"geometry":[\#(geometry)]}"#
}

private final class LimitTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 1_750_000_000)
    var now: Date { lock.withLock { time } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
}

@MainActor
private final class Box<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}

@Suite("Speed limits along the route")
@MainActor
struct OSMSpeedLimitRouteTests {

    private func makeService(
        _ transport: @escaping OSMSpeedLimitService.Transport,
        clock: LimitTestClock = LimitTestClock(),
        returns: @escaping @MainActor () -> Int = { 0 },
        onRoads: @escaping @MainActor (RouteRoads) -> Void = { _ in }
    ) -> OSMSpeedLimitService {
        OSMSpeedLimitService(
            transport: transport, cacheDirectory: tempCacheDirectory(),
            now: { clock.now }, networkReturns: returns, onRoads: onRoads
        )
    }

    @Test("Driving the right lane past an exit keeps the freeway limit")
    func rampNeverWins() async {
        let mainline = northLine(from: 0, to: 2_000)
        // Leaves the freeway at 500 m and moves 1 m right for every 20 m forward.
        let ramp = (0...10).map { coord(meters(500 + Double($0) * 100), meters(Double($0) * 5)) }
        let data = overpassData(
            wayJSON(id: 1, tags: ["highway": "motorway", "maxspeed": "65 mph"], line: mainline),
            wayJSON(id: 2, tags: ["highway": "motorway_link", "maxspeed": "35 mph"], line: ramp)
        )
        let service = makeService { httpOK(data, url: $0.url) }
        await service.prefetch(for: mainline, routeKey: "freeway")

        for along in stride(from: 0.0, through: 1_990, by: 30) {
            let limit = service.speedLimit(at: coord(meters(along), meters(7.4)), heading: 0)
            #expect(limit?.mph == 65, "at \(along) m")
        }
    }

    @Test("A 45 to 25 turn changes the limit once")
    func limitChangesOnceAtATurn() async {
        let north = northLine(from: 0, to: 600)
        let east = (0...6).map { coord(meters(600), meters(Double($0) * 100)) }
        let data = overpassData(
            wayJSON(id: 1, tags: ["highway": "primary", "maxspeed": "45 mph"], line: north),
            wayJSON(id: 2, tags: ["highway": "residential", "maxspeed": "25 mph"], line: east)
        )
        let service = makeService { httpOK(data, url: $0.url) }
        await service.prefetch(for: north + east.dropFirst(), routeKey: "turn")

        var seen: [Double] = []
        var path: [(position: CLLocationCoordinate2D, heading: Double)] = []
        for along in stride(from: 10.0, through: 590, by: 10) { path.append((coord(meters(along), 0), 0)) }
        for along in stride(from: 10.0, through: 590, by: 10) { path.append((coord(meters(600), meters(along)), 90)) }
        for (position, heading) in path {
            guard let limit = service.speedLimit(at: position, heading: heading) else {
                Issue.record("no limit at \(position)")
                continue
            }
            if seen.last != limit.mph { seen.append(limit.mph) }
        }
        #expect(seen == [45, 25])
    }

    /// A road whose limit is posted to 500 m, missing from there to `gapEnd`, and posted again after it.
    private func roadWithGap(
        to gapEnd: Int, after: String = "25 mph", gapTags: [String: String] = ["name": "Test Road"]
    ) async -> OSMSpeedLimitService {
        let line = northLine(from: 0, to: 3_000)
        let posted = ["highway": "primary", "name": "Test Road"]
        let data = overpassData(
            wayJSON(id: 1, tags: posted.merging(["maxspeed": "25 mph"]) { $1 }, line: Array(line[0...5])),
            wayJSON(id: 2, tags: gapTags.merging(["highway": "primary"]) { $1 }, line: Array(line[5...(gapEnd / 100)])),
            wayJSON(id: 3, tags: posted.merging(["maxspeed": after]) { $1 }, line: Array(line[(gapEnd / 100)...]))
        )
        let service = makeService { httpOK(data, url: $0.url) }
        await service.prefetch(for: line, routeKey: "gap")
        return service
    }

    @Test("A short stretch without a limit keeps the number posted before and after it")
    func gapBetweenEqualSigns() async {
        let service = await roadWithGap(to: 1_200)
        let limit = service.speedLimit(at: coord(meters(900), 0), heading: 0)
        #expect(limit?.mph == 25)
        #expect(limit?.isEstimated == false)
    }

    @Test("With no matching sign ahead the last one is a guess for half a mile")
    func lastSignIsAGuess() async {
        let service = await roadWithGap(to: 2_000)
        let near = service.speedLimit(at: coord(meters(1_200), 0), heading: 0)
        #expect(near?.mph == 25)
        #expect(near?.isEstimated == true)
        let far = service.speedLimit(at: coord(meters(1_500), 0), heading: 0)
        #expect(far?.mph == 45)
        #expect(far?.isEstimated == true)

        let rising = await roadWithGap(to: 1_000, after: "40 mph")
        let before = rising.speedLimit(at: coord(meters(800), 0), heading: 0)
        #expect(before?.mph == 25)
        #expect(before?.isEstimated == true)
    }

    @Test("Another road name ends the last sign")
    func anotherNameEndsTheSign() async {
        let service = await roadWithGap(to: 1_000, gapTags: ["name": "Sample Avenue"])
        #expect(service.speedLimit(at: coord(meters(800), 0), heading: 0)?.mph == 45)
    }

    @Test("A short turn lane keeps the old number until the new road", arguments: [(50, 25.0), (200, 35.0)])
    func shortTurnLane(length: Int, expected: Double) async {
        let old = northLine(from: 0, to: 500)
        let lane = [coord(meters(500), 0), coord(meters(500 + Double(length)), 0)]
        let new = northLine(from: 500 + Double(length), to: 1_500)
        let data = overpassData(
            wayJSON(id: 1, tags: ["highway": "primary", "name": "Test Road", "maxspeed": "25 mph"], line: old),
            wayJSON(id: 2, tags: ["highway": "primary_link"], line: lane),
            wayJSON(id: 3, tags: ["highway": "primary", "name": "Sample Avenue", "maxspeed": "50 mph"], line: new)
        )
        let service = makeService { httpOK(data, url: $0.url) }
        await service.prefetch(for: old + lane.dropFirst() + new.dropFirst(), routeKey: "lane")
        #expect(service.speedLimit(at: coord(meters(500 + Double(length) / 2), 0), heading: 0)?.mph == expected)
        #expect(service.speedLimit(at: coord(meters(1_200), 0), heading: 0)?.mph == 50)
    }

    @Test("Looking up the road after the turn does not disturb the limit under the car")
    func probeLeavesLiveLookupAlone() async {
        let line = northLine(from: 0, to: 2_000)
        let data = overpassData(
            wayJSON(id: 1, tags: ["highway": "primary", "maxspeed": "45 mph"], line: Array(line[0...10])),
            wayJSON(id: 2, tags: ["highway": "primary", "maxspeed": "25 mph"], line: Array(line[10...]))
        )
        let service = makeService { httpOK(data, url: $0.url) }
        await service.prefetch(for: line, routeKey: "split")

        #expect(service.speedLimit(at: coord(meters(960), 0), heading: 0)?.mph == 45)
        #expect(service.speedLimit(at: coord(meters(1_000), 0), heading: 0, directionAware: true)?.mph == 25)
        #expect(service.speedLimit(at: coord(meters(970), 0), heading: 0)?.mph == 45)
    }

    @Test("Leaving every mapped road clears the limit")
    func noRoadNoLimit() async {
        let line = northLine(from: 0, to: 1_000)
        let data = overpassData(wayJSON(id: 1, tags: ["highway": "primary", "maxspeed": "45 mph"], line: line))
        let service = makeService { httpOK(data, url: $0.url) }
        await service.prefetch(for: line, routeKey: "a")
        #expect(service.speedLimit(at: coord(meters(500), 0), heading: 0)?.mph == 45)
        #expect(service.speedLimit(at: coord(meters(500), meters(120)), heading: 90) == nil)
    }

    @Test("No signal at the start: limits appear during the drive")
    func failedFetchRetries() async {
        let line = northLine(from: 0, to: 1_000)
        let data = overpassData(wayJSON(id: 1, tags: ["highway": "primary", "maxspeed": "45 mph"], line: line))
        let counter = CallCounter()
        let clock = LimitTestClock()
        let service = makeService({ request in
            if counter.next() <= 2 { throw URLError(.notConnectedToInternet) }
            return httpOK(data, url: request.url)
        }, clock: clock)
        await service.prefetch(for: line, routeKey: "garage")
        let position = coord(meters(100), 0)
        #expect(service.speedLimit(at: position, heading: 0) == nil)
        #expect(service.retryTask == nil)

        clock.advance(20)
        #expect(service.speedLimit(at: position, heading: 0) == nil)
        await service.retryTask?.value
        #expect(service.speedLimit(at: position, heading: 0)?.mph == 45)
        #expect(service.loadedRouteKey == "garage")
    }

    @Test("A connection that comes back is used at once")
    func networkReturnRetriesAtOnce() async {
        let line = northLine(from: 0, to: 1_000)
        let data = overpassData(wayJSON(id: 1, tags: ["highway": "primary", "maxspeed": "45 mph"], line: line))
        let counter = CallCounter()
        let returns = Box(0)
        let service = makeService({ request in
            if counter.next() <= 2 { throw URLError(.notConnectedToInternet) }
            return httpOK(data, url: request.url)
        }, returns: { returns.value })
        await service.prefetch(for: line, routeKey: "garage")
        let position = coord(meters(100), 0)
        _ = service.speedLimit(at: position, heading: 0)
        #expect(service.retryTask == nil)

        returns.value = 1
        _ = service.speedLimit(at: position, heading: 0)
        await service.retryTask?.value
        #expect(service.speedLimit(at: position, heading: 0)?.mph == 45)
    }

    @Test("A detour with no signal keeps the limits on the road it rejoins")
    func rerouteKeepsSharedRoad() async {
        let saved = northLine(from: 0, to: 30_000)
        let data = overpassData(wayJSON(id: 1, tags: ["highway": "primary", "maxspeed": "55 mph"], line: saved))
        let pieces = RouteCorridor.split(saved).count
        #expect(pieces > 1)
        let counter = CallCounter()
        let service = makeService { request in
            guard counter.next() <= pieces else { throw URLError(.notConnectedToInternet) }
            return httpOK(data, url: request.url)
        }
        await service.prefetch(for: saved, routeKey: "saved")
        #expect(service.speedLimit(at: coord(meters(25_000), 0), heading: 0)?.mph == 55)

        let detour = [coord(meters(1_000), meters(400)), coord(meters(1_500), meters(400))]
            + saved.filter { $0.latitude >= meters(1_950) }
        await service.prefetch(for: detour, routeKey: "detour")
        for along in [2_500.0, 9_000, 15_000, 25_000, 29_900] {
            #expect(service.speedLimit(at: coord(meters(along), 0), heading: 0)?.mph == 55, "at \(along) m")
        }
    }

    @Test("A server that gave up mid-query is not saved as a road without limits")
    func runtimeErrorTriesNextServer() async throws {
        let line = northLine(from: 0, to: 1_000)
        let good = overpassData(wayJSON(id: 1, tags: ["highway": "primary", "maxspeed": "45 mph"], line: line))
        let gaveUp = Data(#"{"elements":[],"remark":"runtime error: Query timed out in \"query\" at line 1 after 25 seconds."}"#.utf8)
        let stub = TransportStub { request in
            httpOK(request.url?.host == "overpass.private.coffee" ? gaveUp : good, url: request.url)
        }
        let service = makeService(stub.transport)
        await service.prefetch(for: line, routeKey: "a")
        #expect(stub.requests.count == 2)
        #expect(service.speedLimit(at: coord(meters(500), 0), heading: 0)?.mph == 45)

        let directory = tempCacheDirectory()
        let failing = OSMSpeedLimitService(
            transport: { httpOK(gaveUp, url: $0.url) }, cacheDirectory: directory
        )
        await failing.prefetch(for: line, routeKey: "a")
        let saved = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        #expect(saved.isEmpty)
    }

    @Test("A server that answers 406 is passed over for the rest of the route")
    func refusalMovesOn() async {
        let line = northLine(from: 0, to: 30_000)
        let data = overpassData(wayJSON(id: 1, tags: ["highway": "primary", "maxspeed": "55 mph"], line: line))
        let stub = TransportStub { request in
            request.url?.host == "overpass.private.coffee"
                ? httpResponse(status: 406, url: request.url) : httpOK(data, url: request.url)
        }
        let service = makeService(stub.transport)
        await service.prefetch(for: line, routeKey: "a")

        let hosts = stub.requests.compactMap { $0.url?.host }
        #expect(hosts.filter { $0 == "overpass.private.coffee" }.count == 1)
        #expect(hosts.count == RouteCorridor.split(line).count + 1)
        #expect(service.speedLimit(at: coord(meters(25_000), 0), heading: 0)?.mph == 55)
    }

    @Test("A refusal is never saved, and the server rests before it is asked again",
          arguments: [(429, 60.0), (406, 3_600), (403, 3_600)])
    func refusalRests(status: Int, rest: TimeInterval) async {
        let directory = tempCacheDirectory()
        let clock = LimitTestClock()
        let line = northLine(from: 0, to: 1_000)
        let stub = TransportStub { httpResponse(status: status, url: $0.url) }
        let service = OSMSpeedLimitService(
            transport: stub.transport, cacheDirectory: directory, now: { clock.now }
        )
        await service.prefetch(for: line, routeKey: "a")
        #expect(stub.requests.count == 2)
        #expect(service.loadedRouteKey == nil)
        let saved = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        #expect(saved.isEmpty)

        let position = coord(meters(100), 0)
        clock.advance(rest - 5)
        _ = service.speedLimit(at: position, heading: 0)
        await service.retryTask?.value
        #expect(stub.requests.count == 2)

        clock.advance(125)
        _ = service.speedLimit(at: position, heading: 0)
        await service.retryTask?.value
        #expect(stub.requests.count == 4)
    }

    @Test("An empty answer for a real road is not saved")
    func emptyAnswerNotSaved() async {
        let directory = tempCacheDirectory()
        let service = OSMSpeedLimitService(
            transport: { httpOK(overpassData(), url: $0.url) }, cacheDirectory: directory
        )
        await service.prefetch(for: northLine(from: 0, to: 500), routeKey: "a")
        let saved = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        #expect(saved.isEmpty)
    }

    @Test("Each direction of a road reads its own limit")
    func directionalLimits() async throws {
        let line = northLine(from: 0, to: 500)
        let data = overpassData(wayJSON(
            id: 1,
            tags: ["highway": "secondary", "maxspeed:forward": "40 mph", "maxspeed:backward": "30 mph"],
            line: line
        ))
        let way = try #require(try OSMSpeedLimitService.parseOverpassResponse(data).first)
        #expect(way.limitMph == 40)
        #expect(way.isEstimated == false)

        let service = makeService { httpOK(data, url: $0.url) }
        await service.prefetch(for: line, routeKey: "out")
        #expect(service.speedLimit(at: coord(meters(250), 0), heading: 0)?.mph == 40)
        await service.prefetch(for: line.reversed(), routeKey: "back")
        #expect(service.speedLimit(at: coord(meters(250), 0), heading: 180)?.mph == 30)
    }

    @Test("A bare 45 among mph signs is a guess of 45, not a posted 28")
    func missingUnitIsAGuess() throws {
        let line = northLine(from: 0, to: 100)
        let ways = try OSMSpeedLimitService.parseOverpassResponse(overpassData(
            wayJSON(id: 1, tags: ["highway": "primary", "maxspeed": "45"], line: line),
            wayJSON(id: 2, tags: ["highway": "primary", "maxspeed": "50 mph"], line: line),
            wayJSON(id: 3, tags: ["highway": "primary", "maxspeed": "55 mph"], line: line)
        ))
        let bare = try #require(ways.first { $0.wayID == 1 })
        #expect(bare.limitMph == 45)
        #expect(bare.isEstimated)
    }

    @Test("A bare 50 where signs are metric stays 31 mph")
    func metricRoadStaysMetric() throws {
        let line = northLine(from: 0, to: 100)
        let ways = try OSMSpeedLimitService.parseOverpassResponse(overpassData(
            wayJSON(id: 1, tags: ["highway": "primary", "maxspeed": "50"], line: line)
        ))
        let way = try #require(ways.first)
        #expect(abs(way.limitMph - 31.07) < 0.01)
        #expect(!way.isEstimated)
    }

    @Test("A winding 70-mile route stays within 10 m of the line that is searched")
    func windingRouteKeepsItsShape() {
        let route = (0...9_000).map { i -> CLLocationCoordinate2D in
            let along = Double(i) * 12.5
            return coord(meters(along), meters(120 * sin(along / 150)))
        }
        for piece in RouteCorridor.split(route) {
            let searched = RouteCorridor.simplify(piece.points)
            for point in piece.points {
                #expect(RouteGeometry.distance(from: point, toPolyline: searched) <= 10)
            }
        }
    }

    @Test("Pieces cover the whole route with no gap")
    func piecesAreContinuous() throws {
        let route = northLine(from: 0, to: 60_000)
        let pieces = RouteCorridor.split(route)
        #expect(pieces.first?.start == 0)
        for (piece, next) in zip(pieces, pieces.dropFirst()) {
            #expect(piece.end == next.start)
        }
        #expect(abs(try #require(pieces.last).end - 60_000) < 1)
    }

    @Test("Routes are only sent to the approved map servers")
    func approvedServers() async {
        #expect(OverpassEndpoints.all == [
            "https://overpass.private.coffee/api/interpreter",
            "https://overpass-api.de/api/interpreter",
        ])
        let stub = TransportStub { _ in throw URLError(.timedOut) }
        let service = makeService(stub.transport)
        await service.prefetch(for: northLine(from: 0, to: 500), routeKey: "a")
        #expect(stub.requests.compactMap { $0.url?.absoluteString } == OverpassEndpoints.all)
    }

    @Test("The route's own tunnel is reported, a road crossing below is not")
    func tunnelsComeFromTheRoute() async throws {
        let line = northLine(from: 0, to: 2_000)
        let below = [coord(meters(1_500), meters(-200)), coord(meters(1_500), meters(200))]
        let data = overpassData(
            wayJSON(id: 1, tags: ["highway": "primary", "maxspeed": "45 mph"], line: Array(line[0...5])),
            wayJSON(id: 2, tags: ["highway": "primary", "maxspeed": "45 mph", "tunnel": "yes"], line: Array(line[5...10])),
            wayJSON(id: 3, tags: ["highway": "primary", "maxspeed": "45 mph"], line: Array(line[10...])),
            wayJSON(id: 4, tags: ["highway": "tertiary", "tunnel": "yes"], line: below)
        )
        let roads = Box<RouteRoads?>(nil)
        let service = makeService({ httpOK(data, url: $0.url) }, onRoads: { roads.value = $0 })
        await service.prefetch(for: line, routeKey: "a")
        let tunnels = try #require(roads.value).tunnels
        #expect(tunnels.count == 1)
        let tunnel = try #require(tunnels.first)
        #expect(abs(tunnel.lowerBound - 500) <= 15)
        #expect(abs(tunnel.upperBound - 1_000) <= 15)
    }
}

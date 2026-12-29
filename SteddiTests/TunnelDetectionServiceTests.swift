import Testing
import CoreLocation
@testable import Steddi

private let tunnelRoute = (0...20).map {
    CLLocationCoordinate2D(latitude: 40.0 + Double($0) * 0.001, longitude: -74.0)
}
private let tunnelRouteLength = RouteGeometry.cumulativeDistances(tunnelRoute).last ?? 0

private func roads(
    loaded: [ClosedRange<Double>] = [0...tunnelRouteLength], tunnels: [ClosedRange<Double>]
) -> RouteRoads {
    RouteRoads(polyline: tunnelRoute, loaded: loaded, tunnels: tunnels)
}

private func fix(
    _ along: Double, east: Double = 0, accuracy: Double = 5, speed: Double = 20, t: TimeInterval
) -> CLLocation {
    CLLocation(
        coordinate: CLLocationCoordinate2D(
            latitude: 40.0 + along / 111_194.93,
            longitude: -74.0 + east / (111_194.93 * cos(40.0 * .pi / 180))
        ),
        altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 5,
        course: 0, speed: speed, timestamp: Date(timeIntervalSince1970: 1_750_000_000 + t)
    )
}

@Suite("Tunnels on the route")
@MainActor
struct TunnelDetectionServiceTests {

    private func makeService(following roads: RouteRoads?) async -> TunnelDetectionService {
        let service = TunnelDetectionService(apply: { _ in })
        await service.prefetch(for: tunnelRoute, routeKey: "a")
        if let roads { service.install(roads) }
        return service
    }

    @Test("Inside between the portals, outside before and after")
    func insideBetweenPortals() async {
        let service = await makeService(following: roads(tunnels: [500...1_000]))
        service.updateLocation(fix(400, t: 0))
        #expect(service.status == .outdoor)
        service.updateLocation(fix(750, t: 1))
        #expect(service.status == .inTunnel)
        service.updateLocation(fix(1_100, t: 2))
        #expect(service.status == .outdoor)
    }

    @Test("A position well off the road is not in its tunnel")
    func offRoadIsOutside() async {
        let service = await makeService(following: roads(tunnels: [500...1_000]))
        service.updateLocation(fix(750, east: 60, t: 0))
        #expect(service.status == .outdoor)
    }

    @Test("Roads that arrive before the route are still used")
    func eitherOrder() async {
        let service = TunnelDetectionService(apply: { _ in })
        service.install(roads(tunnels: [500...1_000]))
        await service.prefetch(for: tunnelRoute, routeKey: "a")
        service.updateLocation(fix(750, t: 0))
        #expect(service.status == .inTunnel)
    }

    @Test("Signal lost at the portal counts as entering")
    func signalLostAtPortal() async {
        let service = await makeService(following: roads(tunnels: [500...1_000]))
        service.updateLocation(fix(450, t: 0))
        for i in 1...3 { service.updateLocation(fix(450, accuracy: 200, speed: -1, t: Double(i))) }
        #expect(service.status == .inTunnel)
    }

    @Test("Weak GPS among tall buildings on a route with no tunnels stays light")
    func weakSignalWithoutTunnels() async {
        let service = await makeService(following: roads(tunnels: []))
        service.updateLocation(fix(500, t: 0))
        for i in 1...10 { service.updateLocation(fix(500, accuracy: 100, speed: -1, t: Double(i))) }
        #expect(service.status == .outdoor)
    }

    @Test("Driving under a bridge does not dim the screen")
    func bridgeOverheadIsIgnored() async {
        let service = await makeService(following: roads(tunnels: [500...530]))
        service.updateLocation(fix(515, t: 0))
        #expect(service.status == .outdoor)
    }

    @Test("Weak GPS with no route stays light")
    func noRouteNoDetection() {
        let service = TunnelDetectionService(apply: { _ in })
        service.updateLocation(fix(500, t: 0))
        for i in 1...10 { service.updateLocation(fix(500, accuracy: 100, speed: -1, t: Double(i))) }
        #expect(service.status == .outdoor)
    }

    @Test("A slow map server still delivers the tunnels")
    func slowServerStillLoads() async {
        let service = TunnelDetectionService(apply: { _ in })
        await service.prefetch(for: tunnelRoute, routeKey: "a")
        let line = tunnelRoute.map { #"{"lat":\#($0.latitude),"lon":\#($0.longitude)}"# }
        func way(_ id: Int, _ tags: String, _ points: ArraySlice<String>) -> String {
            #"{"type":"way","id":\#(id),"tags":{\#(tags)},"geometry":[\#(points.joined(separator: ","))]}"#
        }
        let body = [
            way(1, #""highway":"primary","maxspeed":"45 mph""#, line[0...5]),
            way(2, #""highway":"primary","maxspeed":"45 mph","tunnel":"yes""#, line[5...10]),
            way(3, #""highway":"primary","maxspeed":"45 mph""#, line[10...]),
        ].joined(separator: ",")
        let data = Data(#"{"elements":[\#(body)]}"#.utf8)
        let limits = OSMSpeedLimitService(
            transport: { request in
                guard request.timeoutInterval > 5 else { throw URLError(.timedOut) }
                return (data, URLResponse())
            },
            cacheDirectory: FileManager.default.temporaryDirectory
                .appendingPathComponent("TunnelTests-\(UUID().uuidString)", isDirectory: true),
            onRoads: { service.install($0) }
        )
        await limits.prefetch(for: tunnelRoute, routeKey: "a")
        service.updateLocation(fix(800, t: 0))
        #expect(service.status == .inTunnel)
        service.updateLocation(fix(1_500, t: 1))
        #expect(service.status == .outdoor)
    }
}

@Suite("TunnelDetectionService blind-latch decay")
@MainActor
struct TunnelDetectionBlindLatchTests {

    /// A degraded fix far from any tunnel: negative accuracy (or > weakAccuracy)
    /// marks it weak; speed is irrelevant once weak (not recorded as good).
    private func weakFix(at t: TimeInterval, base: Date) -> CLLocation {
        CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 40.0, longitude: -74.0),
            altitude: 0,
            horizontalAccuracy: 200,   // > weakAccuracyMeters (80) → degraded
            verticalAccuracy: 10,
            course: 0,
            speed: -1,                 // unknown while degraded
            timestamp: base.addingTimeInterval(t)
        )
    }

    /// A trustworthy fix at road speed, so the blind heuristic's "was moving"
    /// gate arms (lastGoodSpeedMPS ≥ blindMinSpeedMPS).
    private func goodFastFix(at t: TimeInterval, base: Date) -> CLLocation {
        CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 40.0, longitude: -74.0),
            altitude: 0,
            horizontalAccuracy: 5,     // < weakAccuracyMeters → trustworthy
            verticalAccuracy: 5,
            course: 0,
            speed: 25,                 // ~56 mph, well above blindMinSpeedMPS (8)
            timestamp: base.addingTimeInterval(t)
        )
    }

    @Test("Sustained degraded GPS (no OSM data) releases the blind latch after the timeout")
    func sustainedDegradationReleasesLatch() async {
        // The route's map data never arrived, so signal loss is the only evidence.
        let base = Date(timeIntervalSince1970: 1_000_000)
        var lastDetected: Bool?
        let service = TunnelDetectionService(apply: { lastDetected = $0 })
        await service.prefetch(for: tunnelRoute, routeKey: "a")

        // 1) One good fast fix arms the "was moving at road speed" gate.
        service.updateLocation(goodFastFix(at: 0, base: base))

        // 2) Enough consecutive weak fixes to cross weakStreakBlind (6) → the
        //    blind latch fires and pins the in-tunnel (dark) theme.
        for i in 1...7 {
            service.updateLocation(weakFix(at: Double(i), base: base))
        }
        #expect(service.status == .inTunnel, "blind latch should fire on a sustained streak after road-speed motion")
        #expect(lastDetected == true)

        // 3) Keep the dropout going past the decay window (180s) WITHOUT a good
        //    fix — exactly the underground-garage / urban-canyon case. The latch
        //    must release: detected flips false and the theme reverts.
        var t = 8.0
        while t <= TunnelDetectionService.blindLatchMaxSecondsForTesting + 5 {
            service.updateLocation(weakFix(at: t, base: base))
            t += 1
        }
        #expect(service.status == .outdoor, "a sustained dropout that isn't a tunnel must not pin dark forever")
        #expect(lastDetected == false, "blind latch should have decayed and released")
    }

    @Test("A good fix during the dropout resets the decay clock (genuine short-tunnel exit preserved)")
    func goodFixResetsDecayClock() async {
        let base = Date(timeIntervalSince1970: 2_000_000)
        var lastDetected: Bool?
        let service = TunnelDetectionService(apply: { lastDetected = $0 })
        await service.prefetch(for: tunnelRoute, routeKey: "a")

        service.updateLocation(goodFastFix(at: 0, base: base))
        for i in 1...7 {
            service.updateLocation(weakFix(at: Double(i), base: base))
        }
        #expect(service.status == .inTunnel)

        // A good fix arrives well before the decay window — the streak (and its
        // clock) reset, so detection ends via the normal quality escape, not the
        // timeout. This is the genuine short-tunnel path: signal returns, fade out.
        service.updateLocation(goodFastFix(at: 20, base: base))
        #expect(service.status == .outdoor)
        #expect(lastDetected == false)

        // Re-arming starts a fresh streak whose clock begins now — so a brand-new
        // short dropout is NOT immediately decayed by the earlier elapsed time.
        for i in 1...7 {
            let t = 21.0 + Double(i)
            service.updateLocation(weakFix(at: t, base: base))
        }
        #expect(service.status == .inTunnel, "a fresh blind streak after a good fix re-arms and is not pre-decayed")
    }
}

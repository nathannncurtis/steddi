import CoreLocation
import Foundation
import Testing
@testable import Steddi

@Suite("Route screen: names, and routes that have been open a while")
@MainActor
struct RouteChoiceTests {

    private let depot = DriveStartRequest.place(
        name: "Depot", coordinate: DriveTestRoad.point(east: 8_000), address: "40 Juniper Road"
    )

    private func named(_ name: String, north: Double = 0) -> FetchedRoute {
        var route = DriveTestRoad.fetched(from: DriveTestRoad.point(east: 0), to: DriveTestRoad.point(east: 8_000))
        if north != 0 { route.polyline.insert(DriveTestRoad.point(east: 4_000, north: north), at: 1) }
        route.name = name
        return route
    }

    private func preview(_ routes: [FetchedRoute]) -> DrivePreview {
        DrivePreview(
            routes: routes, context: .place(name: "Depot", coordinate: DriveTestRoad.point(east: 8_000)),
            preferences: RoutePreferences(avoidsTolls: false, avoidsHighways: false)
        )
    }

    @Test("Each choice is named after its road; a missing or repeated name becomes a number")
    func names() {
        let plain = preview([named("I-80"), named("Cedar Way")])
        #expect(plain.choiceName(0) == "Via I-80")
        #expect(plain.choiceName(1) == "Via Cedar Way")
        let unclear = preview([named("I-80"), named("I-80"), named("")])
        #expect((0..<3).map(unclear.choiceName) == ["Route 1", "Route 2", "Route 3"])
    }

    @Test("Newer routes keep the one that was picked, by where it runs and then by its name")
    func pickedRouteKept() {
        let newer = preview([named("I-80"), named("Cedar Way", north: 2_000), named("Juniper Road", north: -3_000)])
        #expect(newer.index(of: named("", north: 2_000)) == 1)
        #expect(newer.index(of: named("Juniper Road", north: 6_000)) == 2)
        #expect(newer.index(of: named("Gone", north: 6_000)) == 0)
    }

    private func opened(_ h: DriveHarness) async throws -> DrivePreview {
        h.placeFreshFix()
        guard case .needsPreview(let preview) = await h.session.start(depot, preview: .always) else {
            throw TestFetchError()
        }
        return preview
    }

    @Test("A choice left open for three minutes gets newer routes, and keeps its address")
    func looksAgain() async throws {
        let h = DriveHarness()
        let old = try await opened(h)
        #expect(old.address == "40 Juniper Road")
        h.clock.advance(DrivePreview.oldSeconds - 1)
        #expect(!old.isOld(at: h.clock.now))
        h.clock.advance(1)
        #expect(old.isOld(at: h.clock.now))
        h.placeFreshFix()
        let newer = try #require(await h.session.newerPreview(than: old))
        #expect(!newer.isOld(at: h.clock.now))
        #expect(newer.address == old.address)
        #expect(h.session.phase == .idle)
        h.fetcher.fails = true
        #expect(await h.session.newerPreview(than: old) == nil)
    }

    @Test("Starting an old route checks the traffic at once; a new one waits its five minutes")
    func oldStartChecksTraffic() async throws {
        for age in [TimeInterval(10), DrivePreview.oldSeconds] {
            let h = DriveHarness()
            let preview = try await opened(h)
            h.clock.advance(age)
            h.placeFreshFix()
            h.session.begin(plan: preview.routes[0].adhocPlan, context: preview.context, foundAt: preview.foundAt)
            h.drive(from: 0, to: 40)
            let before = h.fetcher.calls.count
            h.session.housekeep()
            await h.session.timeRefreshTask?.value
            #expect(h.fetcher.calls.count == before + (age >= DrivePreview.oldSeconds ? 1 : 0))
        }
    }

    @Test("Already driving somewhere off the line at Start, the car is off the route without the ten second wait")
    func underWayElsewhere() async throws {
        for speed in [0.0, 13.0] {
            let h = DriveHarness()
            let preview = try await opened(h)
            h.clock.advance(1)
            h.location.currentLocation = DriveTestRoad.fix(east: 500, north: 300, speed: speed, at: h.clock.now)
            h.session.begin(plan: preview.routes[0].adhocPlan, context: preview.context, foundAt: preview.foundAt)
            h.drive(from: 513, to: 513 + 13 * 7, north: 300)
            #expect(h.engine.isOffRoute == (speed > 0))
        }
    }
}

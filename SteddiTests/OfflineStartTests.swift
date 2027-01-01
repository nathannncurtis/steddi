import Testing
import Foundation
import CoreLocation
import MapKit
@testable import Steddi

/// An invented town on `DriveTestRoad`'s line. Main Street runs east; the way north to the depot is
/// Depot Avenue at 4 km, or Oak Street at 2 km and then North Road, which takes longer.
private struct PhoneTown {
    struct Street {
        let name: String
        let nodes: [Int]
        var highway = "residential"
        var limit = "25 mph"
        var extra = ""
    }

    static let depot = DriveTestRoad.point(east: 4_000, north: 1_500)

    var places: [Int: (east: Double, north: Double)] = [
        1: (0, 0), 2: (2_000, 0), 3: (4_000, 0), 4: (6_000, 0), 5: (4_000, 1_500), 6: (2_000, 1_500),
    ]
    var streets = [
        Street(name: "Main Street", nodes: [1, 2], highway: "primary", limit: "45 mph"),
        Street(name: "Main Street", nodes: [2, 3], highway: "primary", limit: "45 mph"),
        Street(name: "Main Street", nodes: [3, 4], highway: "primary", limit: "45 mph"),
        Street(name: "Depot Avenue", nodes: [3, 5]),
        Street(name: "Oak Street", nodes: [2, 6]),
        Street(name: "North Road", nodes: [6, 5]),
    ]

    func point(_ node: Int) -> CLLocationCoordinate2D {
        let place = places[node] ?? (0, 0)
        return DriveTestRoad.point(east: place.east, north: place.north)
    }

    var json: Data {
        var elements = places.keys.sorted().map { node -> String in
            let at = point(node)
            return #"{"type":"node","id":\#(node),"lat":\#(at.latitude),"lon":\#(at.longitude)}"#
        }
        for (index, street) in streets.enumerated() {
            let nodes = street.nodes.map(String.init).joined(separator: ",")
            elements.append(
                #"{"type":"way","id":\#(100 + index),"nodes":[\#(nodes)],"tags":{"highway":"\#(street.highway)","#
                    + #""name":"\#(street.name)","maxspeed":"\#(street.limit)"\#(street.extra)}}"#
            )
        }
        return Data(#"{"elements":[\#(elements.joined(separator: ","))]}"#.utf8)
    }

    /// Every tile the streets run through.
    var tiles: Set<RoadTile> {
        streets.reduce(into: Set<RoadTile>()) { tiles, street in
            tiles.formUnion(RoadBand.tiles(along: street.nodes.map { point($0) }, withEnds: true))
        }
    }

    func save(in directory: URL, tiles covered: Set<RoadTile>? = nil) {
        RoadDataCache(directory: directory, maxFiles: nil)
            .save(raw: json, tiles: covered ?? tiles, fetchedAt: Date())
    }
}

@Suite("Starting a new trip with no signal")
@MainActor
struct OfflineStartTests {

    private func offline(_ town: PhoneTown? = PhoneTown()) -> DriveHarness {
        let h = DriveHarness()
        h.placeFreshFix()
        h.fetcher.fails = true
        h.fetcher.error = URLError(.notConnectedToInternet)
        town?.save(in: h.savedRoads)
        return h
    }

    private func toDepot(_ coordinate: CLLocationCoordinate2D = PhoneTown.depot) -> DriveStartRequest {
        .place(name: "Depot", coordinate: coordinate, address: nil)
    }

    private func gap(_ h: DriveHarness) -> PhoneRouteGap? {
        guard case .noRoute(let gap, _, _)? = h.session.failedStart?.failure else { return nil }
        return gap
    }

    private func passes(_ h: DriveHarness, east: Double, north: Double) -> Bool {
        guard let line = h.session.drive?.plan.polyline else { return false }
        return CommuteRouteCheck.distance(from: DriveTestRoad.point(east: east, north: north), to: line) < 20
    }

    // MARK: - Every way to start

    @Test("A place: the drive starts on saved roads, with street names, a time from the speed limits, and says there is no live traffic")
    func place() async throws {
        let h = offline()
        let outcome = await h.session.start(toDepot())
        #expect(outcome.didStart)
        let plan = try #require(h.session.drive?.plan)
        #expect(plan.steps.contains { $0.instruction.contains("Depot Avenue") })
        #expect(passes(h, east: 3_000, north: 0))
        let time = try #require(plan.expectedTravelTime)
        #expect(time > 300 && time < 480)
        #expect(h.session.lacksLiveTraffic)
        #expect(h.spoken == ["No live traffic. This route comes from the roads saved on your phone."])
        #expect(h.session.failedStart == nil)
    }

    @Test("A commute with no saved route, asked for by Siri or a notification, starts with no view")
    func queuedCommute() async {
        let h = offline()
        h.store.commute = CommuteStart(
            context: h.commuteContext(lengthMeters: 6_000), address: nil, savedPlan: nil, skipsPreview: false,
            preferences: RoutePreferences(avoidsTolls: false, avoidsHighways: false)
        )
        h.commuteStarts.request(.firstActive, at: h.clock.now)
        h.session.drainPendingStarts()
        await h.session.pendingStartTask?.value
        #expect(h.session.phase == .active)
        #expect(h.session.lacksLiveTraffic)
        #expect(h.clearedAlerts.count == 1)
    }

    @Test("Tapping a place with no signal still shows the route first; Start then drives it and says there is no live traffic")
    func previewOfPhoneRoute() async {
        let h = offline()
        let outcome = await h.session.start(toDepot(), preview: .always)
        guard case .needsPreview(let preview) = outcome else {
            Issue.record("expected the route screen")
            return
        }
        #expect(h.session.phase == .idle)
        #expect(h.spoken.isEmpty)
        #expect(preview.labels(for: 0) == ["No live traffic"])
        #expect(CarPlayScreen.details(of: preview.routes[0], labels: preview.labels(for: 0), distance: "5 mi")
            == ["5 mi, No live traffic", "5 mi"])

        h.session.begin(plan: preview.routes[0].adhocPlan, context: preview.context)
        #expect(h.session.phase == .active)
        #expect(h.session.lacksLiveTraffic)
        #expect(h.spoken == ["No live traffic. This route comes from the roads saved on your phone."])
    }

    private func leg(to destination: CLLocationCoordinate2D) -> TripLeg {
        TripLeg(
            context: DriveContext(
                commuteID: nil, direction: nil, tripID: UUID(),
                leg: TripLegInfo(tripName: "Errands", legIndex: 0, totalLegs: 1),
                destinationName: "Depot", destination: destination, origin: nil, preferences: nil
            ),
            address: nil, savedPlan: nil,
            preferences: RoutePreferences(avoidsTolls: false, avoidsHighways: false), isContinuous: false
        )
    }

    @Test("A trip starts, and only then counts as started")
    func trip() async {
        let h = offline()
        h.store.legs = [leg(to: PhoneTown.depot)]
        let outcome = await h.session.start(.trip(id: UUID()))
        #expect(outcome.didStart)
        #expect(h.store.startedLegs == 1)
    }

    @Test("A trip that cannot start, for want of roads or of a position, is not marked as started")
    func failedTrip() async {
        let noRoads = offline(nil)
        noRoads.store.legs = [leg(to: PhoneTown.depot)]
        let first = await noRoads.session.start(.trip(id: UUID()))
        #expect(!first.didStart)
        #expect(gap(noRoads) == .noRoadsHere)
        #expect(noRoads.store.startedLegs == 0)

        let noFix = offline()
        noFix.store.legs = [leg(to: PhoneTown.depot)]
        noFix.location.currentLocation = nil
        let second = await noFix.session.start(.trip(id: UUID()))
        #expect(!second.didStart)
        #expect(noFix.session.failedStart?.failure == .noLocation)
        #expect(noFix.store.startedLegs == 0)
    }

    // MARK: - The driver's rules

    @Test("A no-go zone on the shortest way is driven around")
    func zone() async {
        let h = offline()
        h.store.zoneList = [ZoneSnapshot(
            id: UUID(), name: "School",
            geometry: .circle(center: DriveTestRoad.point(east: 3_000), radiusMeters: 200), timeWindow: nil
        )]
        let outcome = await h.session.start(toDepot())
        #expect(outcome.didStart)
        #expect(passes(h, east: 2_000, north: 750))
        #expect(!passes(h, east: 3_000, north: 0))
        #expect(h.session.zoneWarning == nil)
    }

    @Test("Tolls, highways and one-way streets are kept to", arguments: ["toll", "highway", "oneway"])
    func avoided(_ rule: String) async {
        var town = PhoneTown()
        switch rule {
        case "toll":
            town.streets[1].extra = #","toll":"yes""#
        case "highway":
            town.streets[1].highway = "motorway"
            town.streets[1].limit = "65 mph"
        default:
            town.streets[1] = .init(
                name: "Main Street", nodes: [3, 2], highway: "primary", limit: "45 mph", extra: #","oneway":"yes""#
            )
        }
        let h = offline(town)
        h.store.avoids = RoutePreferences(avoidsTolls: rule == "toll", avoidsHighways: rule == "highway")
        let outcome = await h.session.start(toDepot())
        #expect(outcome.didStart)
        #expect(passes(h, east: 2_000, north: 750))
        #expect(!passes(h, east: 3_000, north: 0))
    }

    @Test("The only way out is a toll road: it is said once with Avoid tolls on, and shown until it is passed", arguments: [true, false])
    func tollRoad(avoids: Bool) async throws {
        var town = PhoneTown()
        town.streets[0].extra = #","toll":"yes""#
        let h = offline(town)
        h.store.avoids = RoutePreferences(avoidsTolls: avoids, avoidsHighways: false)
        _ = await h.session.start(toDepot())
        func labels() -> [String] { h.store.avoids.labels(for: h.session.drive?.plan, lacksLiveTraffic: false) }
        #expect(labels() == ["Tolls"])
        #expect(h.spoken.filter { $0.contains(DriveSession.tollLine) }.count == (avoids ? 1 : 0))
        let end = try #require(h.session.drive?.plan.lastTollMeters)
        #expect(abs(end - 2_000) < 20)
        h.drive(from: 0, to: 1_900)
        #expect(labels() == ["Tolls"])
        h.drive(from: 1_913, to: 2_100)
        #expect(labels().isEmpty)
    }

    @Test("Speed limits come from the saved roads, and only where they are saved")
    func speedLimits() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        PhoneTown().save(in: directory)
        let limits = PhoneRoadLimits(directory: directory)
        let found = limits.document(
            along: DriveTestRoad.line(lengthMeters: 4_000), now: Date(), allowExpired: false
        )
        let document = try #require(found)
        #expect(String(decoding: document, as: UTF8.self).contains("45 mph"))
        let elsewhere = limits.document(
            along: DriveTestRoad.line(lengthMeters: 4_000, north: 30_000), now: Date(), allowExpired: false
        )
        #expect(elsewhere == nil)
    }

    // MARK: - Missing roads

    @Test("Nothing saved: it says the roads here are missing, and is ready for another try")
    func nothingSaved() async {
        let h = offline(nil)
        let outcome = await h.session.start(toDepot())
        #expect(!outcome.didStart)
        #expect(gap(h) == .noRoadsHere)
        #expect(h.session.failedStart?.failure.message.contains("the roads around you are not saved") == true)
        #expect(h.session.phase == .idle)
        #expect(!h.session.isCalculatingRoute)
        #expect(h.activity.isEmpty)
    }

    @Test("With a connection the signal is not blamed, and each reason has its own words")
    func reasonWithSignal() async {
        func message(_ error: Error) async -> String {
            let h = offline(nil)
            h.fetcher.error = error
            _ = await h.session.start(toDepot())
            return h.session.failedStart?.failure.message ?? ""
        }
        #expect(await message(MKError(.directionsNotFound)) == "Apple Maps found no road to Depot.")
        #expect(await message(URLError(.networkConnectionLost)).contains("when you have a signal"))
    }

    @Test("What Apple Maps says decides between no road, busy and no signal")
    func appleTrouble() {
        #expect(AppleMapsTrouble(MKError(.directionsNotFound), isOnline: true) == .nothingFound)
        #expect(AppleMapsTrouble(MKError(.loadingThrottled), isOnline: true) == .busy)
        #expect(AppleMapsTrouble(MKError(.serverFailure), isOnline: true) == .busy)
        #expect(AppleMapsTrouble(nil, isOnline: true) == .busy)
        #expect(AppleMapsTrouble(nil, isOnline: false) == .offline)
        #expect(AppleMapsTrouble(MKError(.serverFailure), isOnline: false) == .offline)
        #expect(AppleMapsTrouble(URLError(.timedOut), isOnline: true) == .busy)
        #expect(AppleMapsTrouble(URLError(.notConnectedToInternet), isOnline: true) == .offline)
        for gap in [PhoneRouteGap.noRoadsHere, .notJoined, .tooSlow] {
            #expect(gap.message(to: "Depot", after: .busy) == "No route to Depot right now. Try again in a moment.")
            #expect(gap.message(to: "Depot", after: .offline).hasSuffix("Try again when you have a signal."))
        }
    }

    @Test("Roads saved only at this end: it names the destination as the missing part")
    func noRoadsThere() async {
        let h = offline()
        _ = await h.session.start(toDepot(DriveTestRoad.point(east: 40_000)))
        #expect(gap(h) == .noRoadsThere)
        #expect(h.session.failedStart?.failure.message.contains("the roads around Depot are not saved") == true)
    }

    @Test("A gap in the middle: it says how far the saved roads go")
    func holeInTheMiddle() async throws {
        var town = PhoneTown()
        town.places = [:]
        for index in 0...10 { town.places[index + 1] = (Double(index) * 1_000, 0) }
        for index in 0...10 { town.places[index + 21] = (20_000 + Double(index) * 1_000, 0) }
        town.streets = [
            .init(name: "Main Street", nodes: Array(1...11), highway: "primary"),
            .init(name: "Main Street", nodes: Array(21...31), highway: "primary"),
        ]
        let saved = RoadBand.tiles(along: DriveTestRoad.line(lengthMeters: 5_000), withEnds: true)
            .union(RoadBand.tiles(
                along: [DriveTestRoad.point(east: 26_000), DriveTestRoad.point(east: 30_000)], withEnds: true
            ))
        let h = offline(nil)
        town.save(in: h.savedRoads, tiles: saved)
        _ = await h.session.start(toDepot(DriveTestRoad.point(east: 30_000)))
        guard case .hole(let after, let short)? = gap(h) else {
            Issue.record("expected a hole, got \(String(describing: gap(h)))")
            return
        }
        #expect(abs(after - 10_000) < 200)
        #expect(abs(short - 20_000) < 200)
    }

    @Test("A destination on roads that join nothing else")
    func island() async {
        var town = PhoneTown()
        town.places[7] = (4_000, 5_000)
        town.places[8] = (4_400, 5_000)
        town.streets.append(.init(name: "Island Lane", nodes: [7, 8]))
        let h = offline(town)
        _ = await h.session.start(toDepot(DriveTestRoad.point(east: 4_200, north: 5_000)))
        #expect(gap(h) == .notJoined)
    }

    @Test("A destination a short walk from any road is driven to its nearest one; one far out in a field is refused")
    func offTheRoad() async {
        let near = offline()
        let outcome = await near.session.start(toDepot(DriveTestRoad.point(east: 4_000, north: 1_900)))
        #expect(outcome.didStart)
        #expect(near.spoken.first?.contains("short of your destination") == true)

        let field = DriveTestRoad.point(east: 4_000, north: 4_000)
        let far = offline(nil)
        let town = PhoneTown()
        town.save(in: far.savedRoads, tiles: town.tiles.union(RoadBand.tiles(near: field)))
        _ = await far.session.start(toDepot(field))
        #expect(gap(far) == .farFromRoadThere)
    }

    @Test("A trip too long for the phone is refused without reading any roads")
    func tooFar() async {
        let h = offline()
        _ = await h.session.start(toDepot(DriveTestRoad.point(east: 250_000)))
        #expect(gap(h) == .tooFar)
    }

    @Test("A Siri start that fails is kept for the screen, spoken, and can be tried again")
    func unattendedFailure() async throws {
        let h = offline(nil)
        h.uiRoutes.request(.navigate(name: "Depot", coordinate: PhoneTown.depot), at: h.clock.now)
        h.session.drainPendingStarts()
        await h.session.pendingStartTask?.value
        let failed = try #require(h.session.failedStart)
        #expect(failed.isUnattended)
        #expect(h.spoken == [failed.failure.message])

        PhoneTown().save(in: h.savedRoads)
        let request = try #require(failed.request)
        let again = await h.session.start(request)
        #expect(again.didStart)
        #expect(h.session.failedStart == nil)
    }

    // MARK: - Signal that comes and goes

    @Test("Apple says nothing: the phone's route starts after three seconds")
    func silentConnection() async {
        let h = offline()
        h.fetcher.fails = false
        h.fetcher.delay = .seconds(30)
        let outcome = await h.session.start(toDepot())
        #expect(outcome.didStart)
        #expect(h.session.lacksLiveTraffic)
        #expect(passes(h, east: 3_000, north: 0))
    }

    @Test("Apple says nothing and no roads are saved: the start still ends, and says why")
    func silentConnectionNoRoads() async {
        let h = offline(nil)
        h.fetcher.delay = .seconds(60)
        _ = await h.session.start(toDepot())
        #expect(gap(h) == .noRoadsHere)
    }

    @Test("Signal comes back while the phone has no answer: Apple's route is used")
    func lateAnswer() async {
        let h = offline(nil)
        h.fetcher.fails = false
        h.fetcher.delay = .seconds(4)
        let outcome = await h.session.start(toDepot())
        #expect(outcome.didStart)
        #expect(!h.session.lacksLiveTraffic)
        #expect(h.spoken.isEmpty)
    }

    @Test("Two taps on Start make one drive")
    func twoTaps() async {
        let h = offline()
        async let first = h.session.start(toDepot())
        async let second = h.session.start(toDepot())
        let outcomes = await [first, second]
        #expect(outcomes.filter(\.didStart).count == 1)
        #expect(h.activity == ["start:Depot"])
    }

    @Test("Cancelled while the route is being found: nothing starts and nothing is reported")
    func cancelled() async throws {
        let h = offline()
        h.fetcher.fails = false
        h.fetcher.delay = .seconds(1)
        let start = Task { await h.session.start(toDepot()) }
        while !h.session.isCalculatingRoute { await Task.yield() }
        _ = h.session.end(.userEnded)
        #expect(!h.session.isCalculatingRoute)
        let outcome = await start.value
        #expect(!outcome.didStart)
        #expect(h.session.drive == nil)
        #expect(h.session.failedStart == nil)
        #expect(h.session.phase == .idle)
    }

    private func driveOn(_ h: DriveHarness, from start: Double, to end: Double) async {
        for east in stride(from: start, to: end, by: 13) {
            h.drive(from: east, to: east)
            await h.session.liveCheckTask?.value
            await h.session.timeRefreshTask?.value
        }
    }

    @Test("Signal returns: the live time replaces the phone's, and the notice goes")
    func signalReturns() async throws {
        let h = offline()
        _ = await h.session.start(toDepot())
        let line = try #require(h.session.drive?.plan.polyline)
        await driveOn(h, from: 0, to: 300)
        #expect(h.session.lacksLiveTraffic)

        h.fetcher.fails = false
        h.liveSeconds = 500
        h.fetcher.respond = { origin, _ in
            let ahead = [origin] + line.filter { $0.longitude > origin.longitude }
            return [FetchedRoute(
                polyline: ahead, steps: [], expectedTravelTime: 500, distance: 5_000, name: "Main Street", mkRoute: nil
            )]
        }
        await driveOn(h, from: 300, to: 1_800)
        #expect(!h.session.lacksLiveTraffic)
        #expect(h.session.phase == .active)
    }

    @Test("Killed and reopened with no signal: the drive resumes and still knows its time has no traffic")
    func resumes() async {
        let h = offline()
        _ = await h.session.start(toDepot())
        await driveOn(h, from: 0, to: 200)
        let relaunched = DriveHarness(relaunching: h)
        relaunched.fetcher.fails = true
        relaunched.clock.now = h.clock.now.addingTimeInterval(20)
        relaunched.session.resumeInterruptedDrive()
        #expect(relaunched.session.phase == .active)
        #expect(relaunched.session.lacksLiveTraffic)
    }
}

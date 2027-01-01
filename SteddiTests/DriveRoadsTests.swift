import Testing
import Foundation
import CoreLocation
@testable import Steddi

private typealias Path = [(Double, Double)]

private let freewayPath: Path = [(0, 0), (4000, 0)]
private let wrongExitPath: Path = [(0, 0), (1000, 0), (1300, -15), (1600, -30), (3900, -30)]

@MainActor
private extension DriveHarness {
    /// A saved route along `path`, with the roads under it on the phone when `graph` is given.
    @discardableResult
    func startSaved(_ path: Path, on graph: RoadGraph?, needsTurns: Bool = false) async throws -> UUID {
        let id = UUID()
        let line = RoadFixture.line(path)
        let length = RouteGeometry.cumulativeDistances(line).last ?? 0
        let plan = RoutePlan(
            kind: .saved(routeID: id), polyline: line, steps: CustomRouteBuilder.buildSteps(from: line),
            expectedTravelTime: length / 25, mkRoute: nil
        )
        store.savedPlans[id] = plan
        if needsTurns { store.routesNeedingTurns = [id] }
        if let graph { roads.load(graph, along: line) }
        store.commute = CommuteStart(
            context: DriveContext(
                commuteID: UUID(), direction: .originToDestination, tripID: nil, leg: nil,
                destinationName: "Work", destination: line.last, origin: line.first, preferences: nil
            ),
            address: nil, savedPlan: plan, skipsPreview: true,
            preferences: RoutePreferences(avoidsTolls: false, avoidsHighways: false)
        )
        #expect(await session.start(.commute(id: UUID(), direction: .originToDestination)).didStart)
        return id
    }

    /// One fix a second along `path`; the work each fix starts is finished before the next.
    /// - Parameter each: given the true place of the car; return false to stop.
    func replay(
        _ path: Path, speed: Double, accuracy: Double = 5, north: Double = 0,
        each: (CLLocationCoordinate2D) -> Bool = { _ in true }
    ) async {
        for (a, b) in zip(path, path.dropFirst()) {
            let from = RoadFixture.at(a.0, a.1), to = RoadFixture.at(b.0, b.1)
            let course = RouteGeometry.bearing(from: from, to: to)
            for spot in RoadFixture.walk([a, b], speed: speed) {
                clock.advance(1)
                session.ingest(CLLocation(
                    coordinate: RoadFixture.at(spot.east, spot.north + north), altitude: 0,
                    horizontalAccuracy: accuracy, verticalAccuracy: 5, course: course, courseAccuracy: 5,
                    speed: speed, speedAccuracy: 1, timestamp: clock.now
                ))
                await session.roads.trackTask?.value
                await session.turnTask?.value
                await session.recoveryTask?.value
                await session.liveCheckTask?.value
                if !each(RoadFixture.at(spot.east, spot.north)) { return }
            }
        }
    }
}

private func passes(_ line: [CLLocationCoordinate2D], _ east: Double, _ north: Double) -> Bool {
    CommuteRouteCheck.distance(from: RoadFixture.at(east, north), to: line) < 5
}

/// A street along north 0 with a lot whose lanes reach 90 m from it.
private let lotGraph: RoadGraph = {
    let nodes: [(Int, Double, Double)] = [
        (1, 0, 0), (2, 1000, 0), (3, 1100, 0), (4, 3000, 0), (5, 1000, 90), (6, 1100, 90),
    ]
    var elements = nodes.map { id, east, north -> String in
        let place = RoadFixture.at(east, north)
        return #"{"type":"node","id":\#(id),"lat":\#(place.latitude),"lon":\#(place.longitude)}"#
    }
    elements.append(#"{"type":"way","id":1,"nodes":[1,2,3,4],"tags":{"highway":"secondary"}}"#)
    elements.append(#"{"type":"way","id":2,"nodes":[2,5,6,3],"tags":{"highway":"service"}}"#)
    let json = #"{"elements":[\#(elements.joined(separator: ","))]}"#
    let roads = (try? JSONDecoder().decode(OverpassGraphResponse.self, from: Data(json.utf8)))
        ?? OverpassGraphResponse(elements: [])
    return RoadGraphBuilder.buildGraph(from: roads)
}()

@Suite("The phone's roads during a drive", .serialized)
@MainActor
struct DriveRoadsTests {

    @Test("The roads follow the route, take each fix once and are let go at the end")
    func roadsFollowTheDrive() async throws {
        let h = DriveHarness()
        try await h.startSaved(freewayPath, on: RoadFixture.graph)
        #expect(h.roads.followed.last?.count == 2)
        await h.replay([(0, 0), (500, 0)], speed: 25)
        #expect(h.roads.fixes == 21)
        h.session.end(.userEnded)
        #expect(h.roads.stops == 1)
    }

    @Test("The road the car is surely on can be told to a dispatcher; a parking lot's lane cannot", arguments: [
        ("secondary", "Prairie Road"), ("service", nil)
    ] as [(String, String?)])
    func roadForHelp(kind: String, expected: String?) async throws {
        let places = [0.0, 1000, 2000, 3000].map { RoadFixture.at($0, 0) }
        let nodes = places.enumerated().map { index, place in
            #"{"type":"node","id":\#(index + 1),"lat":\#(place.latitude),"lon":\#(place.longitude)}"#
        }
        let way = #"{"type":"way","id":1,"nodes":[1,2,3,4],"tags":{"highway":"\#(kind)","name":"Prairie Road"}}"#
        let json = #"{"elements":[\#((nodes + [way]).joined(separator: ","))]}"#
        let roads = try JSONDecoder().decode(OverpassGraphResponse.self, from: Data(json.utf8))
        let h = DriveHarness()
        try await h.startSaved([(0, 0), (3000, 0)], on: RoadGraphBuilder.buildGraph(from: roads))
        await h.replay([(0, 0), (600, 0)], speed: 15)
        #expect(h.session.roads.sighting?.name == expected)
        if expected != nil {
            let heading = try #require(h.session.roads.sighting?.heading)
            #expect(abs(heading - 90) < 2)
        }
        h.session.end(.userEnded)
        #expect(h.session.roads.sighting == nil)
    }

    @Test("A wrong exit onto the road beside the freeway is caught within 30 seconds, with signal")
    func wrongExitWithSignal() async throws {
        let h = DriveHarness()
        try await h.startSaved(freewayPath, on: RoadFixture.graph)
        var seconds = 0
        await h.replay(wrongExitPath, speed: 25) { _ in
            seconds += 1
            return h.fetcher.calls.isEmpty
        }
        #expect(!h.fetcher.calls.isEmpty)
        #expect(seconds > 40 && seconds <= 70)
        #expect(h.haptics.contains(.rerouteSuggestion))
        #expect(h.wiring.rewarmed == 1)
        #expect(!h.mirror.holdsSuggestions)
    }

    @Test("Without signal the way back comes from the phone, then live traffic answers once")
    func wrongExitWithoutSignal() async throws {
        let h = DriveHarness()
        h.fetcher.fails = true
        try await h.startSaved(freewayPath, on: RoadFixture.graph)
        await h.replay(wrongExitPath, speed: 25) { _ in h.wiring.rewarmed == 0 }

        let plan = try #require(h.session.drive?.plan)
        #expect(plan.isSaved)
        #expect(passes(plan.polyline, 2700, -15), "it takes the entrance ramp")
        #expect(passes(plan.polyline, 3900, 0))
        #expect(plan.steps.last?.maneuverSymbol == "flag.fill")
        #expect(!h.spoken.contains(OffRouteRecoveryController.failureLine))
        #expect(h.mirror.holdsSuggestions)

        h.fetcher.fails = false
        h.fetcher.respond = { _, _ in
            [FetchedRoute(
                polyline: plan.polyline, steps: plan.steps, expectedTravelTime: 90,
                distance: 2400, name: "", mkRoute: nil
            )]
        }
        await h.replay([(1900, -30), (2350, -30)], speed: 25)
        #expect(!h.mirror.holdsSuggestions)
        #expect(h.session.drive?.plan.isSaved == true)
    }

    @Test("The signal returns and Apple goes another way: a saved road stays")
    func savedRoadIsNotTraded() async throws {
        let h = DriveHarness()
        h.fetcher.fails = true
        try await h.startSaved(freewayPath, on: RoadFixture.graph)
        await h.replay(wrongExitPath, speed: 25) { _ in h.wiring.rewarmed == 0 }
        let line = h.session.drive?.plan.polyline.count
        h.fetcher.fails = false
        h.fetcher.respond = { origin, _ in
            [FetchedRoute(
                polyline: [origin] + RoadFixture.line([(3_000, -30), (3_000, -600), (4_000, -600), (4_000, 0)]),
                steps: [], expectedTravelTime: 400, distance: 3_500, name: "", mkRoute: nil
            )]
        }
        await h.replay([(1900, -30), (2600, -30)], speed: 25)
        #expect(!h.mirror.holdsSuggestions)
        #expect(h.session.drive?.plan.isSaved == true)
        #expect(h.session.drive?.plan.polyline.count == line)
    }

    @Test("No signal and no roads says so once, and the drive goes on")
    func deadZone() async throws {
        let h = DriveHarness()
        h.fetcher.fails = true
        h.roads.findsWayBack = false
        try await h.startSaved(freewayPath, on: RoadFixture.graph)
        await h.replay(wrongExitPath, speed: 25)
        #expect(h.spoken.filter { $0 == OffRouteRecoveryController.failureLine }.count == 1)
        #expect(h.session.phase == .active)
    }

    @Test("Off the route the car is drawn on the road it is on, not where GPS drifts")
    func drawnOnMatchedRoad() async throws {
        let h = DriveHarness()
        h.fetcher.fails = true
        h.roads.findsWayBack = false
        try await h.startSaved(freewayPath, on: RoadFixture.graph)
        await h.replay(Array(wrongExitPath.prefix(4)) + [(2300, -30)], speed: 25)
        await h.replay([(2325, -30), (3100, -30)], speed: 25, accuracy: 10, north: -7)
        let shown = try #require(h.engine.currentCoordinate)
        #expect(h.engine.isOffRoute)
        #expect(CommuteRouteCheck.distance(from: shown, to: RoadFixture.line([(0, -30), (4000, -30)])) < 2)
    }

    @Test("Poor GPS never throws the car off its route or makes it jump")
    func poorGPS() async throws {
        let h = DriveHarness()
        try await h.startSaved(freewayPath, on: RoadFixture.graph)
        await h.replay([(0, 0), (1000, 0)], speed: 25)
        var last = h.engine.currentCoordinate
        await h.replay([(1025, 0), (1600, 0)], speed: 25, accuracy: 90, north: 45) { car in
            if let shown = h.engine.currentCoordinate, let before = last {
                #expect(RouteGeometry.haversineDistance(from: shown, to: before) < 60)
                #expect(RouteGeometry.haversineDistance(from: shown, to: car) < 60)
            }
            last = h.engine.currentCoordinate
            return true
        }
        #expect(h.fetcher.calls.isEmpty)
    }

    @Test("GPS pulled toward the road beside the route raises no alarm")
    func parallelRoad() async throws {
        let h = DriveHarness()
        try await h.startSaved(freewayPath, on: RoadFixture.graph)
        await h.replay([(0, 0), (3500, 0)], speed: 28, accuracy: 10, north: -12)
        #expect(h.fetcher.calls.isEmpty)
        #expect(h.engine.guidanceState == .onRoute)
    }

    @Test("A stop in a parking lot beside the route raises no alarm")
    func parkingLot() async throws {
        let h = DriveHarness()
        try await h.startSaved([(0, 0), (3000, 0)], on: lotGraph)
        await h.replay([(0, 0), (1000, 0)], speed: 12)
        await h.replay([(1000, 0), (1000, 90), (1100, 90), (1100, 0)], speed: 4)
        await h.replay([(1100, 0), (1600, 0)], speed: 12)
        #expect(h.fetcher.calls.isEmpty)
        #expect(h.engine.guidanceState == .onRoute)
    }

    @Test("A recorded route gets real turns on its first drive after its roads are on the phone")
    func recordedRouteGetsTurns() async throws {
        let path: Path = [(0, -30), (2000, -30), (2000, -530)]
        let h = DriveHarness()
        let id = try await h.startSaved(path, on: nil, needsTurns: true)
        await h.replay([(0, -30), (300, -30)], speed: 15)
        #expect(h.store.roadTurns[id] == nil)

        h.roads.load(RoadFixture.graph, along: RoadFixture.line(path))
        let position = h.engine.navPose?.distanceAlongRoute ?? 0
        await h.replay([(315, -30), (600, -30)], speed: 15)
        let turns = try #require(h.store.roadTurns[id])
        #expect(turns.contains { $0.kind == .turn && $0.side == .right })
        #expect(h.session.drive?.plan.steps.contains { $0.kind == .turn && $0.side == .right } == true)
        #expect(h.session.drive?.plan.isSaved == true)
        #expect((h.engine.navPose?.distanceAlongRoute ?? 0) > position)
        #expect(h.fetcher.calls.isEmpty)
    }

    @Test("The kind, side and road of a turn survive a kill")
    func turnsSurviveResume() async throws {
        let line = RoadFixture.line(freewayPath)
        let step = NavStep(
            instruction: "Turn right onto Rampart St", distance: 100, coordinate: line[1],
            maneuverSymbol: "arrow.turn.up.right", kind: .turn, side: .right, roadAfter: "Rampart St"
        )
        let data = try JSONEncoder().encode([SavedStep(step)])
        let back = try #require(try JSONDecoder().decode([SavedStep].self, from: data).first?.toNavStep)
        #expect(back.kind == .turn && back.side == .right && back.roadAfter == "Rampart St")
        #expect(!RouteRecoveryEngine.isMacroStep(back))
    }

    @Test("Steps saved before turns had a kind still load")
    func oldStepsLoad() throws {
        let old = #"[{"instruction":"Turn left onto Elm St","distance":50,"latitude":38.5,"longitude":-98.5,"maneuverSymbol":"arrow.turn.up.left","v":2}]"#
        let step = try #require(try JSONDecoder().decode([SavedStep].self, from: Data(old.utf8)).first?.toNavStep)
        #expect(step.instruction == "Turn left onto Elm St")
        #expect(step.kind == nil && step.side == nil && step.roadAfter == nil)
    }
}

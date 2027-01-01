import Testing
import Foundation
import CoreLocation
@testable import Steddi

@MainActor
@Suite("No position, and off the route")
struct NoPositionTests {

    private let straight = TestGeometry.path(legs: [(0, 3000)])

    private func steps() -> [NavStep] {
        let replay = DriveReplay(polyline: straight)
        return [
            NavStep(instruction: "", distance: 0, coordinate: straight[0], maneuverSymbol: "arrow.up"),
            NavStep(
                instruction: "Take exit 5", distance: 1900, coordinate: replay.coordinate(at: 1900),
                maneuverSymbol: "arrow.up.right"
            ),
            NavStep(
                instruction: "Arrive", distance: 1100, coordinate: straight[straight.count - 1],
                maneuverSymbol: "flag.fill"
            )
        ]
    }

    /// The route's own road, in a tunnel from 600 to 1600 meters.
    private func tunnelTrack() throws -> RouteRoadTrack {
        let replay = DriveReplay(polyline: straight)
        let places = [0.0, 600, 1100, 1600, 3000].map { replay.coordinate(at: $0) }
        var elements = places.enumerated().map { index, place in
            #"{"type":"node","id":\#(index + 1),"lat":\#(place.latitude),"lon":\#(place.longitude)}"#
        }
        for way in 1...4 {
            let tunnel = way == 2 || way == 3 ? #","tunnel":"yes""# : ""
            elements.append(
                #"{"type":"way","id":\#(way),"nodes":[\#(way),\#(way + 1)],"tags":{"highway":"motorway","oneway":"yes"\#(tunnel)}}"#
            )
        }
        let json = #"{"elements":[\#(elements.joined(separator: ","))]}"#
        let graph = RoadGraphBuilder.buildGraph(
            from: try JSONDecoder().decode(OverpassGraphResponse.self, from: Data(json.utf8))
        )
        let stretches: [RoadMatch.Stretch] = try (1...4).map { way in
            let index = try #require(graph.edges.firstIndex { $0.osmWayID == Int64(way) })
            return RoadMatch.Stretch(
                edge: EdgeIndex(index), wayID: Int64(way), fromNode: Int64(way), toNode: Int64(way + 1),
                start: 0, end: 1, isFilled: false
            )
        }
        return RouteRoadTrack(
            polyline: straight,
            match: RoadMatch(
                line: places, stretches: stretches, positions: [], distanceMeters: 3000,
                filledMeters: 0, uncertainMeters: 0, offRoadMeters: 0, confidence: 1
            ),
            graph: graph
        )
    }

    private func driving(to along: Double) -> (engine: NavigationEngine, speech: RecordingSpeech, clock: ReplayClock) {
        let made = DriveReplay.makeEngine()
        made.engine.startNavigation(polyline: straight, steps: steps())
        DriveReplay.feed(
            DriveReplay(polyline: straight).fixes(speed: 27, to: along), to: made.engine, clock: made.clock
        )
        return made
    }

    private func wait(_ engine: NavigationEngine, _ clock: ReplayClock, seconds: Int) {
        for _ in 0..<seconds {
            clock.now += 1
            engine.tick()
        }
    }

    private func along(_ engine: NavigationEngine) -> Double { engine.navPose?.distanceAlongRoute ?? -1 }

    @Test("In a tunnel the map knows, the car goes on to the far end and the exit is called early, never as now")
    func knownTunnel() throws {
        let (engine, speech, clock) = driving(to: 580)
        defer { engine.stopNavigation() }
        engine.useRoads(try tunnelTrack())
        var cameraChecks = 0
        engine.speedCameraProvider = { _, _ in
            cameraChecks += 1
            return []
        }
        speech.clear()
        wait(engine, clock, seconds: 10)
        #expect(abs(along(engine) - 850) < 15)
        #expect(abs(engine.stepDistanceRaw - 1050) < 15)
        #expect(abs(engine.distanceRemainingMeters - 2150) < 15)
        #expect(cameraChecks > 5)
        wait(engine, clock, seconds: 40)
        #expect(abs(along(engine) - 1600) < 15)
        #expect(speech.texts.contains { $0.contains("exit 5") })
        #expect(!speech.prompts.contains { $0.priority == .maneuverNow })
        #expect(!engine.hasArrived && !engine.isOffRoute)
    }

    @Test("Where no tunnel is known the car goes on for at most 30 seconds, and never past the turn")
    func unknownPlace() {
        let (engine, _, clock) = driving(to: 580)
        defer { engine.stopNavigation() }
        wait(engine, clock, seconds: 60)
        #expect(along(engine) > 580 + 20 * 27 && along(engine) <= 580 + 30 * 27)

        let near = driving(to: 1800)
        defer { near.engine.stopNavigation() }
        wait(near.engine, near.clock, seconds: 20)
        #expect(abs(along(near.engine) - 1900) < 5)
        #expect(near.engine.stepDistanceRaw < 5 && near.engine.currentManeuver?.display.contains("5") == true)
    }

    @Test("A car standing in a tunnel is not moved on, and the first position ends the guess")
    func standingInTunnel() throws {
        let (engine, _, clock) = driving(to: 580)
        defer { engine.stopNavigation() }
        let motion = RoadFixtureMotionSource()
        engine.motionSource = motion
        engine.useRoads(try tunnelTrack())
        wait(engine, clock, seconds: 10)
        #expect(motion.isRunning)
        motion.onSample?(RoadMotion(timestamp: clock.now, yawDegrees: 0, isStopped: true, isSteady: true))
        let stopped = along(engine)
        wait(engine, clock, seconds: 15)
        #expect(abs(along(engine) - stopped) < 1 && engine.navPose?.speedMPS == 0)
        motion.onSample?(RoadMotion(timestamp: clock.now, yawDegrees: 0, isStopped: false, isSteady: true))
        wait(engine, clock, seconds: 5)
        #expect(along(engine) > stopped + 100)

        clock.now += 1
        engine.updateLocation(DriveReplay(polyline: straight).fix(at: 900, speed: 20, time: clock.now))
        #expect(abs(along(engine) - 900) < 5)
        #expect(engine.navPose?.isEstimated == false && !motion.isRunning)
    }

    // MARK: - Off the route

    private func beside(_ along: Double, at time: Date, speed: Double = 15) -> CLLocation {
        DriveReplay(polyline: straight).fix(at: along, speed: speed, time: time, offset: 120)
    }

    private func reading(_ fix: CLLocation, confidence: Double = 0.9) -> RoadReading {
        .road(RoadPosition(
            edge: 0, wayID: 7, fromNode: 1, toNode: 2, fraction: 0, coordinate: fix.coordinate, bearing: 0,
            distanceMeters: 0, confidence: confidence
        ), isService: false)
    }

    /// Fifteen seconds on the route, then `seconds` on the road beside it.
    private func leftRoute(seconds: Int) -> (engine: NavigationEngine, clock: ReplayClock) {
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: straight, steps: steps())
        engine.roadNameProvider = { $0.wayID == 7 ? "Side Road" : nil }
        engine.roadLimitProvider = { $0.wayID == 7 ? (mph: 40.0, isEstimated: false) : nil }
        engine.speedLimitProvider = { _, _, _ in (65, false) }
        DriveReplay.feed(DriveReplay(polyline: straight).fixes(speed: 15, to: 225), to: engine, clock: clock)
        for second in 1...seconds {
            clock.now += 1
            let fix = beside(225 + 15 * Double(second), at: clock.now)
            engine.updateLocation(fix, road: reading(fix))
        }
        return (engine, clock)
    }

    @Test("Off the route the street and limit are those of the road driven, and none when that is not sure")
    func roadDriven() {
        let (engine, clock) = leftRoute(seconds: 12)
        defer { engine.stopNavigation() }
        #expect(engine.isOffRoute)
        #expect(engine.roadName == "Side Road" && engine.speedLimitMph == 40)
        #expect(engine.isTripTimeOld)
        clock.now += 1
        let unsure = beside(420, at: clock.now)
        engine.updateLocation(unsure, road: reading(unsure, confidence: 0.6))
        #expect(engine.roadName.isEmpty && engine.speedLimitMph == nil)
        clock.now += 1
        let first = beside(435, at: clock.now)
        engine.updateLocation(first, road: reading(first))
        #expect(engine.roadName.isEmpty)
        clock.now += 1
        let second = beside(450, at: clock.now)
        engine.updateLocation(second, road: reading(second))
        #expect(engine.roadName == "Side Road")
    }

    @Test("Standing away from the route, the minutes stay and the arrival moves later")
    func standingAway() throws {
        let (engine, clock) = leftRoute(seconds: 12)
        defer { engine.stopNavigation() }
        func stand(_ seconds: Int) {
            for _ in 0..<seconds {
                clock.now += 1
                let fix = beside(405, at: clock.now, speed: 0)
                engine.updateLocation(fix, road: reading(fix))
            }
        }
        stand(6)
        let left = engine.etaSeconds
        let arrival = try #require(engine.arrivalDate)
        #expect(!engine.isTripTimeOld)
        stand(60)
        #expect(engine.etaSeconds == left)
        #expect(abs((engine.arrivalDate ?? arrival).timeIntervalSince(arrival) - 60) < 1)
    }
}

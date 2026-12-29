import Testing
import Foundation
import CoreLocation
@testable import Steddi

/// MapKit steps laid along invented straight legs, with the instruction texts MapKit really returns.
private struct MapKitFixture {
    let polyline: [CLLocationCoordinate2D]
    let inputs: [MapKitStepInput]

    init(_ steps: [(text: String, meters: Double, bearing: Double)]) {
        var polyline = [TestGeometry.origin]
        var inputs = [MapKitStepInput(instructions: "", distance: 0, points: [TestGeometry.origin])]
        for step in steps {
            let start = polyline[polyline.count - 1]
            guard step.meters > 0 else {
                inputs.append(MapKitStepInput(instructions: step.text, distance: 0, points: [start]))
                continue
            }
            let leg = TestGeometry.path(from: start, legs: [(step.bearing, step.meters)], spacing: min(20, step.meters))
            polyline.append(contentsOf: leg.dropFirst())
            inputs.append(MapKitStepInput(instructions: step.text, distance: step.meters, points: leg))
        }
        self.polyline = polyline
        self.inputs = inputs
    }

    var navSteps: [NavStep] { MapKitStepAdapter.navSteps(from: inputs) }

    /// Five streets across a downtown grid, as MapKit words them.
    static let downtown = MapKitFixture([
        ("Turn right onto Post St", 41, 351),
        ("Turn right onto Montgomery St", 482, 80),
        ("Turn left onto Mission St", 236, 175),
        ("Turn left onto The Embarcadero", 1002, 44),
        ("The destination is on your right", 201, 320),
    ])

    /// The end of a drive into a car park: a filler step, a zero-length step, and a 1 m arrival.
    static let carPark = MapKitFixture([
        ("Take a slight left turn onto W Observatory Rd", 600, 0),
        ("Prepare to park your car", 695, 330),
        ("Take a slight right turn", 0, 0),
        ("Take a right", 81, 5),
        ("The destination is on your left", 1, 95),
    ])
}

@Suite("MapKit step adapter")
@MainActor
struct MapKitStepAdapterTests {

    @Test("Each maneuver sits on the last point of its own step, with the step length as its lead-up")
    func maneuverAtEndOfStep() throws {
        let fixture = MapKitFixture.downtown
        let steps = fixture.navSteps
        #expect(steps.count == 5)
        let first = try #require(steps.first)
        #expect(first.instruction == "Turn right onto Post St")
        #expect(first.distance == 41)
        let end = try #require(fixture.inputs[1].points.last)
        #expect(RouteGeometry.haversineDistance(from: first.coordinate, to: end) < 0.5)
    }

    @Test("Empty steps and 'Prepare to park your car' are not maneuvers; their length joins the next lead-up")
    func junkStepsDropped() {
        let steps = MapKitFixture.carPark.navSteps
        #expect(!steps.contains { $0.instruction.isEmpty })
        #expect(!steps.contains { $0.instruction.contains("Prepare to park") })
        #expect(steps.map(\.instruction) == [
            "Take a slight left turn onto W Observatory Rd",
            "Take a slight right turn",
            "Take a right",
            "The destination is on your left",
        ])
        #expect(steps[1].distance == 695)
    }

    @Test("The road shown is the one being driven, not the one after the next turn")
    func currentRoadIsTheRoadDriven() {
        let fixture = MapKitFixture.downtown
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: fixture.polyline, steps: fixture.navSteps)
        var roadMidPost = ""
        DriveReplay(polyline: fixture.polyline).drive(engine, clock: clock, speed: 10, to: 300) { _ in
            if let along = engine.navPose?.distanceAlongRoute, abs(along - 280) < 6 { roadMidPost = engine.roadName }
        }
        #expect(roadMidPost == "Post St")
        #expect(engine.instruction == "Turn right onto Montgomery St")
        engine.stopNavigation()
    }

    @Test("The turn hidden behind junk steps is shown, the arrival says which side, and the drive ends")
    func carParkEnding() {
        let fixture = MapKitFixture.carPark
        let (engine, speech, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: fixture.polyline, steps: fixture.navSteps)
        var shown: [String] = []
        DriveReplay(polyline: fixture.polyline).drive(engine, clock: clock, speed: 8) { _ in
            if shown.last != engine.instruction { shown.append(engine.instruction) }
        }
        #expect(!shown.contains { $0.contains("Prepare to park") })
        let slightRight = shown.firstIndex(of: "Take a slight right turn")
        let right = shown.firstIndex(of: "Take a right")
        let arrived = shown.firstIndex(of: "You have arrived")
        #expect(slightRight != nil && right != nil && arrived != nil)
        if let slightRight, let right, let arrived {
            #expect(slightRight < right && right < arrived)
        }
        #expect(engine.hasArrived)
        #expect(speech.texts.contains { $0.contains("destination is on the left") || $0.contains("destination is on your left") })
        engine.stopNavigation()
    }
}

@Suite("GuidanceRoute")
@MainActor
struct GuidanceRouteTests {

    private func zRoute() -> (polyline: [CLLocationCoordinate2D], steps: [NavStep]) {
        let polyline = TestGeometry.path(legs: [(0, 400), (270, 1300), (0, 600)])
        return (polyline, [
            NavStep(instruction: "Head north on 1st St", distance: 0, coordinate: polyline[0], maneuverSymbol: "location.fill"),
            NavStep(instruction: "Turn left onto Main St", distance: 400, coordinate: polyline[20], maneuverSymbol: "arrow.turn.up.left"),
            NavStep(instruction: "Turn right onto Oak Ave", distance: 1300, coordinate: polyline[85], maneuverSymbol: "arrow.turn.up.right"),
            NavStep(instruction: "Arrive at your destination", distance: 600, coordinate: polyline[polyline.count - 1], maneuverSymbol: "flag.fill"),
        ])
    }

    @Test("Maneuvers start with a depart at 0, end with the arrival at the route end, and only move forward")
    func invariants() {
        let (polyline, steps) = zRoute()
        let route = GuidanceRoute(polyline: polyline, steps: steps, expectedTravelTime: 300)
        #expect(route.invariantViolations().isEmpty)
        #expect(route.maneuvers.map(\.kind) == [.depart, .turn, .turn, .arrive])
        #expect(route.maneuvers.map(\.side) == [.none, .left, .right, .none])
        #expect(abs(route.maneuvers[1].along - 400) < 2)
        #expect(abs(route.maneuvers[2].along - 1700) < 2)
        #expect(route.maneuvers[1].roadAfter == "Main St")
    }

    @Test("A bare polyline still gets a depart and an arrival")
    func bareGeometry() {
        let polyline = TestGeometry.path(legs: [(90, 500)])
        let route = GuidanceRoute(polyline: polyline, steps: [], expectedTravelTime: nil)
        #expect(route.invariantViolations().isEmpty)
        #expect(route.maneuvers.count == 2)
        #expect(route.maneuvers[0].display == "Head east")
    }

    @Test("The exported steps feed back in unchanged, so a splice can reuse them")
    func roundTrip() {
        let (polyline, steps) = zRoute()
        let first = GuidanceRoute(polyline: polyline, steps: steps, expectedTravelTime: 300)
        let second = GuidanceRoute(polyline: polyline, steps: first.navSteps, expectedTravelTime: 300)
        #expect(second.maneuvers.map(\.display) == first.maneuvers.map(\.display))
        for (a, b) in zip(first.maneuvers, second.maneuvers) {
            #expect(abs(a.along - b.along) < 0.5)
        }
    }

    @Test("A maneuver on a retraced road resolves to the pass it belongs to")
    func retracedRoadSearchesForward() {
        // North 300 m, back down the same road, then east from the start.
        let out = TestGeometry.path(legs: [(0, 300)])
        let back = Array(out.reversed().dropFirst())
        let east = TestGeometry.path(from: out[0], legs: [(90, 200)]).dropFirst()
        let polyline = out + back + east
        let steps = [
            NavStep(instruction: "Head north", distance: 0, coordinate: out[0], maneuverSymbol: "location.fill"),
            NavStep(instruction: "Make a U-turn", distance: 300, coordinate: out[out.count - 1], maneuverSymbol: "arrow.uturn.down"),
            NavStep(instruction: "Turn left", distance: 300, coordinate: out[0], maneuverSymbol: "arrow.turn.up.left"),
            NavStep(instruction: "Arrive at your destination", distance: 200, coordinate: polyline[polyline.count - 1], maneuverSymbol: "flag.fill"),
        ]
        let route = GuidanceRoute(polyline: polyline, steps: steps, expectedTravelTime: nil)
        #expect(route.invariantViolations().isEmpty)
        #expect(abs(route.maneuvers[2].along - 600) < 3)

        let alongs = NavigationEngine.computeStepAlongDistances(steps: steps, polyline: polyline)
        #expect((alongs[2] ?? 0) > 550)

        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: polyline, steps: steps)
        DriveReplay(polyline: polyline).drive(engine, clock: clock, speed: 10, to: 250) { _ in
            #expect(engine.currentStepIndex == 1)
        }
        engine.stopNavigation()
    }

    @Test("Route spans default to one live span and are carried when given")
    func spans() {
        let (polyline, steps) = zRoute()
        let plain = GuidanceRoute(polyline: polyline, steps: steps, expectedTravelTime: nil)
        #expect(plain.spans == [RouteSpan(fromAlong: 0, toAlong: plain.totalDistance, origin: .live)])
        let id = UUID()
        let tagged = GuidanceRoute(polyline: polyline, steps: steps, expectedTravelTime: nil, spans: [
            RouteSpan(fromAlong: 0, toAlong: 400, origin: .connector),
            RouteSpan(fromAlong: 400, toAlong: plain.totalDistance, origin: .saved(routeID: id)),
        ])
        #expect(tagged.spanOrigin(at: 100) == .connector)
        #expect(tagged.spanOrigin(at: 900) == .saved(routeID: id))
    }

    @Test("After a recovery splice the banner is not blank and the exit on the leg in progress survives")
    func spliceKeepsManeuverOnLegInProgress() throws {
        let saved = TestGeometry.path(legs: [(0, 1000), (20, 10_000), (60, 800)], spacing: 50)
        let savedSteps = [
            NavStep(instruction: "Head north on Elm St", distance: 0, coordinate: saved[0], maneuverSymbol: "location.fill"),
            NavStep(instruction: "Merge onto Highway 9", distance: 1000, coordinate: saved[20], maneuverSymbol: "arrow.merge"),
            NavStep(instruction: "Take exit 34 toward Lakeside", distance: 10_000, coordinate: saved[220], maneuverSymbol: "arrow.up.right"),
            NavStep(instruction: "Arrive at your destination", distance: 800, coordinate: saved[saved.count - 1], maneuverSymbol: "flag.fill"),
        ]
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: saved, steps: savedSteps, expectedTravelTime: 600)

        // What the recovery handler does: keep the saved maneuvers at or after the rejoin point, 4 km into the highway leg.
        let cumulative = RouteGeometry.cumulativeDistances(saved)
        let rejoinAlong = 5000.0
        let exported = engine.steps
        let alongs = exported.map { RouteGeometry.alongDistance(of: $0.coordinate, polyline: saved, cumulative: cumulative) }
        let tail = zip(exported, alongs).filter { $0.1 >= rejoinAlong }.map(\.0)
        #expect(tail.contains { $0.instruction.contains("exit 34") })

        let rejoinIndex = try #require(cumulative.firstIndex { $0 >= rejoinAlong })
        let rejoin = saved[rejoinIndex]
        let detourStart = RouteGeometry.offsetCoordinate(rejoin, distanceMeters: 600, bearingDegrees: 200)
        let detour = TestGeometry.path(from: detourStart, legs: [(20, 600)], spacing: 50)
        let recovery = [
            DirectionsStep(instructions: "Turn left onto Frontage Rd", distance: 300, maneuverType: "arrow.turn.up.left", coordinate: detour[6]),
            DirectionsStep(instructions: "Arrive at the destination", distance: 300, maneuverType: "flag.fill", coordinate: detour[detour.count - 1]),
        ]
        let recoverySteps = recovery.filter { !DirectionsService.isArrivalStep($0) }.map { SavedStep(from: $0).toNavStep }
        let combined = detour + Array(saved[rejoinIndex...])
        engine.startNavigation(polyline: combined, steps: recoverySteps + tail, preservingAlerts: true)

        #expect(!engine.instruction.isEmpty)
        #expect(engine.currentManeuver?.display == "Turn left onto Frontage Rd")
        #expect(engine.upcomingManeuvers.contains { $0.display.contains("exit 34") })
        _ = clock
        engine.stopNavigation()
    }
}

@Suite("OSRM step adapter")
@MainActor
struct OSRMStepAdapterTests {

    private let polyline = TestGeometry.path(legs: [(0, 400), (270, 1300), (0, 600)])

    private func route() throws -> ViaRouteResponse.Route {
        func location(_ index: Int) -> String { "[\(polyline[index].longitude), \(polyline[index].latitude)]" }
        let json = """
        {"geometry": "", "distance": 2300, "duration": 230, "legs": [{"distance": 2300, "duration": 230, "steps": [
          {"distance": 400, "duration": 40, "name": "1st St", "maneuver": {"location": \(location(0)), "type": "depart", "bearing_after": 0}},
          {"distance": 1300, "duration": 100, "name": "Main St", "maneuver": {"location": \(location(20)), "type": "turn", "modifier": "left"}},
          {"distance": 600, "duration": 90, "name": "Oak Ave", "maneuver": {"location": \(location(85)), "type": "turn", "modifier": "right"}},
          {"distance": 0, "duration": 0, "name": "Oak Ave", "maneuver": {"location": \(location(polyline.count - 1)), "type": "arrive", "modifier": "right"}}
        ]}]}
        """
        return try JSONDecoder().decode(ViaRouteResponse.Route.self, from: Data(json.utf8))
    }

    @Test("Each OSRM maneuver takes the previous step's length and time as its lead-up")
    func leadUpShift() throws {
        let steps = DirectionsService.viaSteps(from: try route(), fullGeometry: polyline)
        #expect(steps.map(\.instructions) == [
            "Head north on 1st St", "Turn left onto Main St", "Turn right onto Oak Ave", "Your destination is on the right",
        ])
        #expect(steps.map(\.distance) == [0, 400, 1300, 600])
        #expect(steps.map { $0.duration ?? -1 } == [0, 40, 100, 90])
    }

    @Test("Driving a plot-point route shows the turn ahead, never the one already made")
    func bannerShowsTurnAhead() throws {
        let steps = DirectionsService.viaSteps(from: try route(), fullGeometry: polyline)
            .map { SavedStep(from: $0).toNavStep }
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: polyline, steps: steps, expectedTravelTime: 230)

        var closestToCornerA = Double.greatestFiniteMagnitude
        DriveReplay(polyline: polyline).drive(engine, clock: clock, speed: 13) { _ in
            guard let along = engine.navPose?.distanceAlongRoute, !engine.hasArrived else { return }
            if along >= 200, along <= 400 {
                #expect(engine.instruction.contains("left onto Main"))
                closestToCornerA = min(closestToCornerA, engine.stepDistanceRaw)
            }
            if along >= 440, along <= 1700 {
                #expect(!engine.instruction.contains("left onto Main"))
                let ahead = engine.instruction + " " + engine.followOnInstruction
                #expect(ahead.contains("right onto Oak"))
            }
            if along >= 1500, along <= 1700 {
                #expect(engine.instruction.contains("right onto Oak"))
            }
        }
        #expect(closestToCornerA < 45)
        engine.stopNavigation()
    }

    @Test("Planned step times shape the plan: the slow last leg takes its share")
    func plannedDurationsUsed() throws {
        let steps = DirectionsService.viaSteps(from: try route(), fullGeometry: polyline)
            .map { SavedStep(from: $0).toNavStep }
        let route = GuidanceRoute(polyline: polyline, steps: steps, expectedTravelTime: 230)
        #expect(abs(route.plan.seconds(at: 400) - 40) < 2)
        #expect(abs(route.plan.seconds(at: 1700) - 140) < 2)
        #expect(abs(route.plan.total - 230) < 0.001)
    }
}

@Suite("Saved step migration")
@MainActor
struct SavedStepMigrationTests {

    private let polyline = TestGeometry.path(legs: [(0, 500), (90, 300), (0, 400)])

    private func blob(_ steps: [(String, Double, CLLocationCoordinate2D, String)]) -> String {
        let items = steps.map { step in
            "{\"instruction\":\"\(step.0)\",\"distance\":\(step.1),\"latitude\":\(step.2.latitude),\"longitude\":\(step.2.longitude),\"maneuverSymbol\":\"\(step.3)\"}"
        }
        return "[" + items.joined(separator: ",") + "]"
    }

    private func centre(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: (a.latitude + b.latitude) / 2, longitude: (a.longitude + b.longitude) / 2)
    }

    @Test("A route planned before this version, with bounding-box centres as step positions, guides at the real corners")
    func mapKitBlobRepositioned() throws {
        let cornerA = polyline[25], cornerB = polyline[40], end = polyline[polyline.count - 1]
        let route = Route(rank: 0, encodedPolyline: PolylineEncoder.encode(polyline, precision: 6))
        route.encodedSteps = blob([
            ("", 0, polyline[0], "arrow.up"),
            ("Turn right onto B St", 500, centre(polyline[0], cornerA), "arrow.turn.up.right"),
            ("Turn left onto C St", 300, centre(cornerA, cornerB), "arrow.turn.up.left"),
            ("Arrive at the destination", 400, centre(cornerB, end), "flag.fill"),
        ])
        let steps = try #require(route.savedNavSteps)
        #expect(steps.count == 3)
        #expect(RouteGeometry.haversineDistance(from: steps[0].coordinate, to: cornerA) < 5)
        #expect(RouteGeometry.haversineDistance(from: steps[1].coordinate, to: cornerB) < 5)

        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: polyline, steps: steps)
        var distanceBeforeCorner: Double?
        var instructionAfterCorner: String?
        DriveReplay(polyline: polyline).drive(engine, clock: clock, speed: 13, to: 560) { _ in
            guard let along = engine.navPose?.distanceAlongRoute else { return }
            if abs(along - 440) < 7 { distanceBeforeCorner = engine.stepDistanceRaw }
            if abs(along - 535) < 7 { instructionAfterCorner = engine.instruction }
        }
        let before = try #require(distanceBeforeCorner)
        #expect(abs(before - 60) < 15)
        #expect(instructionAfterCorner == "Turn left onto C St")
        engine.stopNavigation()
    }

    @Test("A blob whose distances follow each maneuver is shifted so they lead up to it")
    func maneuverAtStartBlobShifted() throws {
        let route = Route(rank: 0, encodedPolyline: PolylineEncoder.encode(polyline, precision: 6))
        route.encodedSteps = blob([
            ("Head north on A St", 500, polyline[0], "location.fill"),
            ("Turn right onto B St", 300, polyline[25], "arrow.turn.up.right"),
            ("Turn left onto C St", 400, polyline[40], "arrow.turn.up.left"),
            ("Arrive at your destination", 0, polyline[polyline.count - 1], "flag.fill"),
        ])
        let steps = try #require(route.savedNavSteps)
        #expect(steps.map(\.distance) == [0, 500, 300, 400])
        #expect(steps[1].instruction == "Turn right onto B St")
    }

    @Test("A geometry-built blob with zero-length turns is rebuilt from the polyline")
    func geometryBlobRebuilt() {
        let route = Route(rank: 0, encodedPolyline: PolylineEncoder.encode(polyline, precision: 6))
        route.encodedSteps = blob([
            ("Head north", 500, polyline[0], "location.fill"),
            ("Turn right", 0, polyline[25], "arrow.turn.up.right"),
            ("Continue straight", 300, polyline[25], "arrow.up"),
            ("Turn left", 0, polyline[40], "arrow.turn.up.left"),
            ("Continue straight", 400, polyline[40], "arrow.up"),
            ("Arrive at your destination", 0, polyline[polyline.count - 1], "flag.fill"),
        ])
        #expect(route.savedNavSteps == nil)
        #expect(SavedStepMigration.legacyShape(of: [
            SavedStep(instruction: "", distance: 0, coordinate: polyline[0], maneuverSymbol: "arrow.up"),
        ]) == .mapKit)
    }

    @Test("Steps saved now load as they were saved")
    func currentVersionRoundTrip() throws {
        let saved = [
            DirectionsStep(instructions: "Head north on A St", distance: 0, maneuverType: "location.fill", coordinate: polyline[0], duration: 0),
            DirectionsStep(instructions: "Turn right onto B St", distance: 500, maneuverType: "arrow.turn.up.right", coordinate: polyline[25], duration: 45),
            DirectionsStep(instructions: "Arrive at your destination", distance: 700, maneuverType: "flag.fill", coordinate: polyline[polyline.count - 1], duration: 60),
        ]
        let route = Route(rank: 0, encodedPolyline: PolylineEncoder.encode(polyline, precision: 6))
        route.encodedSteps = Route.encodeSteps(saved)
        let steps = try #require(route.savedNavSteps)
        #expect(steps.map(\.instruction) == saved.map(\.instructions))
        #expect(steps.map(\.distance) == [0, 500, 700])
        #expect(steps.map { $0.duration ?? -1 } == [0, 45, 60])
    }
}

@Suite("CustomRouteBuilder corners")
@MainActor
struct CustomRouteBuilderCornerTests {

    @Test("A recorded route shows and names each turn before its corner")
    func recordedRouteShowsTurns() {
        let polyline = TestGeometry.path(legs: [(0, 400), (270, 400), (0, 400)])
        let steps = CustomRouteBuilder.buildSteps(from: polyline)
        #expect(steps.map(\.instruction) == ["Head north", "Turn left", "Turn right", "Arrive at your destination"])
        #expect(abs(steps[1].distance - 400) < 5)

        let (engine, speech, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: polyline, steps: steps)
        var shownBeforeCorner: [Int: String] = [:]
        DriveReplay(polyline: polyline).drive(engine, clock: clock, speed: 12) { _ in
            guard let along = engine.navPose?.distanceAlongRoute else { return }
            if abs(along - 350) < 7 { shownBeforeCorner[1] = engine.instruction }
            if abs(along - 750) < 7 { shownBeforeCorner[2] = engine.instruction }
        }
        #expect(shownBeforeCorner[1] == "Turn left")
        #expect(shownBeforeCorner[2] == "Turn right")
        #expect(speech.texts.contains { $0.lowercased().contains("turn left") })
        #expect(speech.texts.contains { $0.lowercased().contains("turn right") })
        engine.stopNavigation()
    }

    @Test("A corner drawn as a short arc is one turn, not a run of bears")
    func arcCornerIsOneTurn() {
        let approach = TestGeometry.path(legs: [(0, 200)])
        let arc = TestGeometry.arc(from: approach[approach.count - 1], bearing: 0, radius: 15, degrees: 90, points: 5)
        let exit = TestGeometry.path(from: arc[arc.count - 1], legs: [(90, 200)]).dropFirst()
        let steps = CustomRouteBuilder.buildSteps(from: approach + arc + exit)
        #expect(steps.map(\.instruction) == ["Head north", "Turn right", "Arrive at your destination"])
    }

    @Test("A road that curves is not a maneuver")
    func sCurveHasNoManeuvers() {
        let lead = TestGeometry.path(legs: [(0, 200)])
        let right = TestGeometry.arc(from: lead[lead.count - 1], bearing: 0, radius: 150, degrees: 60, points: 16)
        let left = TestGeometry.arc(from: right[right.count - 1], bearing: 60, radius: 150, degrees: -60, points: 16)
        let tail = TestGeometry.path(from: left[left.count - 1], legs: [(0, 200)]).dropFirst()
        let steps = CustomRouteBuilder.buildSteps(from: lead + right + left + tail)
        #expect(steps.map(\.instruction) == ["Head north", "Arrive at your destination"])
    }
}

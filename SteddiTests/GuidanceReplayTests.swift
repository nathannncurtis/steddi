import Testing
import Foundation
import CoreLocation
@testable import Steddi

private enum Routes {
    /// North 500 m, left onto Main St for 400 m, right onto Oak Ave for 300 m.
    static let twoTurns: (polyline: [CLLocationCoordinate2D], steps: [NavStep]) = {
        let polyline = TestGeometry.path(legs: [(0, 500), (270, 400), (0, 300)])
        return (polyline, [
            NavStep(instruction: "Head north on 1st St", distance: 0, coordinate: polyline[0], maneuverSymbol: "location.fill"),
            NavStep(instruction: "Turn left onto Main St", distance: 500, coordinate: polyline[25], maneuverSymbol: "arrow.turn.up.left"),
            NavStep(instruction: "Turn right onto Oak Ave", distance: 400, coordinate: polyline[45], maneuverSymbol: "arrow.turn.up.right"),
            NavStep(instruction: "Arrive at your destination", distance: 300, coordinate: polyline[polyline.count - 1], maneuverSymbol: "flag.fill"),
        ])
    }()

    /// 5.2 km of highway, an exit, then 600 m to the end.
    static let highwayExit: (polyline: [CLLocationCoordinate2D], steps: [NavStep]) = {
        let polyline = TestGeometry.path(legs: [(0, 5200), (40, 600)], spacing: 50)
        return (polyline, [
            NavStep(instruction: "Head north on Highway 9", distance: 0, coordinate: polyline[0], maneuverSymbol: "location.fill"),
            NavStep(instruction: "Take exit 12 toward Harbor Blvd", distance: 5200, coordinate: polyline[104], maneuverSymbol: "arrow.up.right"),
            NavStep(instruction: "Arrive at your destination", distance: 600, coordinate: polyline[polyline.count - 1], maneuverSymbol: "flag.fill"),
        ])
    }()
}

@Suite("Guidance progress and banner")
@MainActor
struct GuidanceProgressReplayTests {

    @Test("Waiting at the light before a left turn, the banner still says turn left, and the distance holds still")
    func redLightKeepsTheTurn() {
        let (polyline, steps) = Routes.twoTurns
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: polyline, steps: steps)
        let replay = DriveReplay(polyline: polyline)

        let approach = replay.fixes(speed: 12, to: 480)
        DriveReplay.feed(approach, to: engine, clock: clock)
        #expect(engine.instruction == "Turn left onto Main St")

        var shown: Set<String> = []
        var distances: Set<String> = []
        var time = approach[approach.count - 1].timestamp
        var generator = SeededGenerator(seed: 7)
        for _ in 0..<30 {
            time = time.addingTimeInterval(1)
            let jitter = (Double.random(in: -8...8, using: &generator), Double.random(in: -8...8, using: &generator))
            let fix = replay.fix(at: 480, speed: 0, time: time, jitter: jitter)
            DriveReplay.feed([fix], to: engine, clock: clock)
            shown.insert(engine.instruction)
            distances.insert(engine.stepDistance)
        }
        #expect(shown == ["Turn left onto Main St"])
        #expect(distances.count == 1)
        #expect(engine.maneuverType == "arrow.turn.up.left")

        let onward = replay.fixes(speed: 8, from: 480, to: 560, startingAt: time.addingTimeInterval(1))
        DriveReplay.feed(onward, to: engine, clock: clock)
        #expect(engine.instruction == "Turn right onto Oak Ave")
        engine.stopNavigation()
    }

    @Test("On a loop ramp the banner counts the road ahead, not the straight line across")
    func distanceFollowsTheRoad() throws {
        let approach = TestGeometry.path(legs: [(0, 200)])
        let ramp = TestGeometry.arc(from: approach[approach.count - 1], bearing: 0, radius: 100, degrees: 90, points: 16)
        let exit = TestGeometry.path(from: ramp[ramp.count - 1], legs: [(90, 200)]).dropFirst()
        let polyline = approach + ramp + exit
        let steps = [
            NavStep(instruction: "Head north", distance: 0, coordinate: polyline[0], maneuverSymbol: "location.fill"),
            NavStep(instruction: "Turn right onto Pine St", distance: 357, coordinate: ramp[ramp.count - 1], maneuverSymbol: "arrow.turn.up.right"),
            NavStep(instruction: "Arrive at your destination", distance: 200, coordinate: polyline[polyline.count - 1], maneuverSymbol: "flag.fill"),
        ]
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: polyline, steps: steps)
        var atRampStart: Double?
        DriveReplay(polyline: polyline).drive(engine, clock: clock, speed: 10, to: 220) { _ in
            if let along = engine.navPose?.distanceAlongRoute, abs(along - 200) < 1 { atRampStart = engine.stepDistanceRaw }
        }
        let distance = try #require(atRampStart)
        #expect(abs(distance - 157) < 5)
        engine.stopNavigation()
    }

    @Test("Banner distances are rounded the way a driver reads them")
    func roundedDistances() {
        #expect(MeasurementUnit.miles.formatManeuverDistance(meters: 133.2) == "450 ft")
        #expect(MeasurementUnit.miles.formatManeuverDistance(meters: 119.2) == "400 ft")
        #expect(MeasurementUnit.miles.formatManeuverDistance(meters: 20) == "70 ft")
        #expect(MeasurementUnit.miles.formatManeuverDistance(meters: 0) == "0 ft")
        #expect(MeasurementUnit.miles.formatManeuverDistance(meters: 1609.34) == "1.0 mi")
        #expect(MeasurementUnit.kilometers.formatManeuverDistance(meters: 437) == "450 m")
        #expect(MeasurementUnit.kilometers.formatManeuverDistance(meters: 1500) == "1.5 km")
    }

    /// Stands at the start for a while, then drives off. Returns how often the first line was given.
    private func openings(parkedSeconds: Int, carAfter: Int? = nil, cutByCar: Bool = false, drivesOff: Bool = true) -> Int {
        let line = TestGeometry.path(legs: [(0, 3000)])
        let (engine, speech, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: line, steps: [])
        let replay = DriveReplay(polyline: line)
        for second in 0...parkedSeconds {
            DriveReplay.feed([replay.fix(at: 0, speed: 0, time: clock.now.addingTimeInterval(1))], to: engine, clock: clock)
            if second == carAfter {
                engine.carConnected()
                if cutByCar, let key = speech.prompts.first?.key { speech.onPromptLost?(key) }
            }
        }
        if drivesOff {
            DriveReplay.feed(replay.fixes(speed: 10, to: 600, startingAt: clock.now.addingTimeInterval(1)), to: engine, clock: clock)
        }
        engine.stopNavigation()
        return speech.texts.filter { $0.hasPrefix("Head") }.count
    }

    @Test("The first line is given again when the driver takes a while to get to the car, and only once")
    func openingIsRepeated() {
        #expect(openings(parkedSeconds: 20) == 1)
        #expect(openings(parkedSeconds: 60) == 2)
        #expect(openings(parkedSeconds: 60, drivesOff: false) == 1)
        #expect(openings(parkedSeconds: 70, carAfter: 60, drivesOff: false) == 2)
        #expect(openings(parkedSeconds: 70, carAfter: 60) == 2)
        #expect(openings(parkedSeconds: 20, carAfter: 10) == 1)
        #expect(openings(parkedSeconds: 20, carAfter: 10, cutByCar: true, drivesOff: false) == 2)
    }

    @Test("On the last stretch the distance left is the number on the turn card, also at a red light")
    func oneNumberOnTheLastStretch() {
        let line = TestGeometry.path(legs: [(0, 1000)])
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: line, steps: [])
        let replay = DriveReplay(polyline: line)
        DriveReplay.feed(replay.fixes(speed: 10, to: 850), to: engine, clock: clock) { _ in
            #expect(engine.distanceRemaining == engine.stepDistance)
        }
        for along in [853.0, 847, 855] {
            DriveReplay.feed([replay.fix(at: along, speed: 0, time: clock.now.addingTimeInterval(1))], to: engine, clock: clock)
            #expect(engine.distanceRemaining == engine.stepDistance)
            #expect(engine.distanceRemainingMeters == engine.stepDistanceRaw)
        }
        engine.stopNavigation()
    }

    @Test("On a long stretch the banner names the road to stay on, with the maneuver as the follow-on")
    func cruiseBanner() {
        let (polyline, steps) = Routes.highwayExit
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: polyline, steps: steps)
        DriveReplay(polyline: polyline).drive(engine, clock: clock, speed: 29, to: 600)
        #expect(engine.instruction == "Continue on Highway 9")
        #expect(CarPlayGuidance.maneuvers(from: engine).map(\.instructions.first) == ["Continue on Highway 9"])
        #expect(engine.followOnInstruction.isEmpty)
        #expect(engine.upcomingManeuvers.first?.display == "Take exit 12 toward Harbor Blvd")
        #expect(engine.roadName == "Highway 9")
        #expect(engine.currentManeuver?.kind == .exit)
        #expect(engine.upcomingManeuvers.count == 2)

        DriveReplay.feed(DriveReplay(polyline: polyline).fixes(speed: 29, from: 600, to: 4000, startingAt: clock.now.addingTimeInterval(1)), to: engine, clock: clock)
        #expect(engine.instruction == "Take exit 12 toward Harbor Blvd")
        #expect(engine.maneuverType == "arrow.up.right")
        engine.stopNavigation()
    }

    @Test("A position that falls back before a passed maneuver brings that maneuver back")
    func targetFollowsPositionBack() {
        let (polyline, steps) = Routes.twoTurns
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: polyline, steps: steps)
        let replay = DriveReplay(polyline: polyline)

        // A first match well past the first turn, as after a wrong snap.
        DriveReplay.feed(replay.fixes(speed: 10, from: 700, to: 740), to: engine, clock: clock)
        #expect(engine.currentStepIndex == 2)

        DriveReplay.feed(replay.fixes(speed: 10, from: 300, to: 360, startingAt: clock.now.addingTimeInterval(1)), to: engine, clock: clock)
        #expect(engine.currentStepIndex == 1)
        #expect(engine.instruction == "Turn left onto Main St")
        engine.stopNavigation()
    }
}

@Suite("Guidance prompts")
@MainActor
struct GuidancePromptReplayTests {

    @Test("A highway exit is announced two miles out, again at half a mile, and at the exit")
    func exitIsAnnouncedThreeTimes() throws {
        let (polyline, steps) = Routes.highwayExit
        let (engine, speech, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: polyline, steps: steps)
        DriveReplay(polyline: polyline).drive(engine, clock: clock, speed: 29, to: 5150)

        #expect(speech.prompts.first?.text == "Head north on Highway 9")
        let exitPrompts = speech.prompts.filter { $0.key?.hasPrefix("1-") == true }
        #expect(exitPrompts.map(\.key) == ["1-1", "1-2", "1-3"])
        let early = try #require(exitPrompts.first)
        #expect(early.text == "In 2 miles, take exit 12 toward Harbor Boulevard")
        #expect(abs(5200 - (early.along ?? 0) - 3200) < 40)
        #expect(exitPrompts[1].text == "In half a mile, take exit 12 toward Harbor Boulevard")
        #expect(abs(5200 - (exitPrompts[1].along ?? 0) - 800) < 40)
        #expect(exitPrompts[2].text == "Take exit 12 toward Harbor Boulevard")
        #expect(abs(5200 - (exitPrompts[2].along ?? 0) - 150) < 40)
        engine.stopNavigation()
    }

    @Test("The drive ends with the arrival spoken once")
    func arrivalSpokenOnce() {
        let (polyline, steps) = Routes.twoTurns
        let (engine, speech, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: polyline, steps: steps)
        DriveReplay(polyline: polyline).drive(engine, clock: clock, speed: 10)
        #expect(engine.hasArrived)
        #expect(speech.prompts.filter { $0.priority == .arrival }.count == 1)
        #expect(speech.texts.contains { $0.contains("turn left onto Main Street") || $0.contains("Turn left onto Main Street") })
        #expect(speech.texts.contains { $0.lowercased().contains("turn right onto oak avenue") })
        engine.stopNavigation()
    }

    @Test("A restart mid-drive skips the depart line and says where the next maneuver is")
    func restartOrientsInsteadOfDeparting() {
        let (polyline, steps) = Routes.highwayExit
        let (engine, speech, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: polyline, steps: steps, preservingAlerts: true)
        DriveReplay(polyline: polyline).drive(engine, clock: clock, speed: 29, from: 200, to: 300)
        #expect(speech.texts == ["In 3 miles, take exit 12 toward Harbor Boulevard"])
        engine.stopNavigation()
    }

    @Test("Asked for the next turn, the voice says it with the distance, unless a prompt is due")
    func nextTurnOnRequest() {
        let (polyline, steps) = Routes.highwayExit
        let (engine, speech, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: polyline, steps: steps)
        let replay = DriveReplay(polyline: polyline)
        replay.drive(engine, clock: clock, speed: 29, to: 3800)
        speech.clear()
        speech.onNextTurnWanted?(4)
        #expect(speech.texts == ["In three quarters of a mile, take exit 12 toward Harbor Boulevard"])

        DriveReplay.feed(replay.fixes(speed: 29, from: 3829, to: 4350, startingAt: clock.now.addingTimeInterval(1)), to: engine, clock: clock)
        speech.clear()
        speech.onNextTurnWanted?(20)
        #expect(speech.texts.isEmpty)
        #expect(speech.nextPromptDue?() != nil)
        engine.stopNavigation()
        #expect(speech.endings == [false])
        #expect(speech.onNextTurnWanted == nil)
    }
}

@Suite("GuidanceAnnouncer")
@MainActor
struct GuidanceAnnouncerTests {

    private struct FixedPolicy: GuidancePolicy {
        let level: GuidanceLevel
        func level(for maneuver: Maneuver, in route: GuidanceRoute) -> GuidanceLevel { level }
    }

    private func route() -> GuidanceRoute {
        let (polyline, steps) = Routes.twoTurns
        return GuidanceRoute(polyline: polyline, steps: steps, expectedTravelTime: nil)
    }

    /// Run the announcer along the route at a steady speed, one update per second, targeting maneuver `target`.
    private func run(
        _ announcer: inout GuidanceAnnouncer,
        route: GuidanceRoute,
        target: Int,
        from: Double,
        to: Double,
        speed: Double,
        isRestart: Bool = false
    ) -> [Announcement] {
        var out: [Announcement] = []
        var along = from
        while along <= to {
            out += announcer.update(GuidanceAnnouncer.Input(
                route: route, targetIndex: target,
                distanceToTarget: max(0, route.maneuvers[target].along - along),
                along: along, speed: speed, isRestart: isRestart, time: along / speed
            ))
            along += speed
        }
        return out
    }

    @Test("A street turn gets a near prompt with one tap and a now prompt with two")
    func nearThenNow() {
        let route = route()
        var announcer = GuidanceAnnouncer()
        let said = run(&announcer, route: route, target: 1, from: 0, to: 500, speed: 10).filter { $0.tier >= .near }
        #expect(said.map(\.tier) == [.near, .now])
        #expect(said.map(\.hapticTaps) == [1, 2])
        #expect(said[0].distanceToAlong == route.maneuvers[1].along)
        #expect(said[1].distanceToAlong == nil)
        #expect(said[1].body == "Turn left onto Main Street")
    }

    @Test("Two turns close together are announced in one breath, and the second is not announced early again")
    func chainedTurns() {
        let polyline = TestGeometry.path(legs: [(0, 400), (270, 100), (0, 400)])
        let steps = [
            NavStep(instruction: "Turn left onto Main St", distance: 400, coordinate: polyline[20], maneuverSymbol: ""),
            NavStep(instruction: "Turn right onto Oak Ave", distance: 100, coordinate: polyline[25], maneuverSymbol: ""),
        ]
        let route = GuidanceRoute(polyline: polyline, steps: steps, expectedTravelTime: nil)
        var announcer = GuidanceAnnouncer()
        let first = run(&announcer, route: route, target: 1, from: 0, to: 400, speed: 10)
        #expect(first.first { $0.tier == .near }?.body == "Turn left onto Main Street, then turn right onto Oak Avenue")
        let second = run(&announcer, route: route, target: 2, from: 415, to: 500, speed: 10)
        #expect(second.map(\.tier) == [.now])
    }

    @Test("The policy decides how much is said about a maneuver")
    func policyIsHonored() {
        let route = route()
        var nowOnly = GuidanceAnnouncer()
        nowOnly.policy = FixedPolicy(level: .nowOnly)
        #expect(run(&nowOnly, route: route, target: 1, from: 0, to: 500, speed: 10).map(\.tier) == [.now])

        var silent = GuidanceAnnouncer()
        silent.policy = FixedPolicy(level: .silent)
        #expect(run(&silent, route: route, target: 1, from: 0, to: 500, speed: 10).isEmpty)

        var full = GuidanceAnnouncer()
        let said = run(&full, route: route, target: 1, from: 0, to: 500, speed: 10)
        #expect(said.map(\.tier) == [.confirmation, .near, .now])
    }

    @Test("A prompt lost to a phone call is spoken again while it is still true")
    func lostPromptIsRearmed() {
        let route = route()
        var announcer = GuidanceAnnouncer()
        let first = run(&announcer, route: route, target: 1, from: 0, to: 390, speed: 10).filter { $0.tier == .near }
        #expect(first.count == 1)
        guard first.count == 1 else { return }
        announcer.rearm(key: first[0].key)
        let again = run(&announcer, route: route, target: 1, from: 400, to: 410, speed: 10)
        #expect(again.map(\.tier) == [.near])
        #expect(again.first?.distanceToAlong == route.maneuvers[1].along)
    }

    @Test("Staying on the same road is shown but not spoken")
    func continueIsSilent() {
        let polyline = TestGeometry.path(legs: [(0, 900)])
        let steps = [
            NavStep(instruction: "Continue on Main St", distance: 400, coordinate: polyline[20], maneuverSymbol: "arrow.up"),
        ]
        let route = GuidanceRoute(polyline: polyline, steps: steps, expectedTravelTime: nil)
        #expect(route.maneuvers[1].kind == .continueOn)
        var announcer = GuidanceAnnouncer()
        let said = run(&announcer, route: route, target: 1, from: 200, to: 400, speed: 10)
        #expect(said.isEmpty)
    }

    @Test("A route that begins by staying on the road still says which way to start")
    func departIsSpokenBeforeStayingOn() {
        let polyline = TestGeometry.path(legs: [(0, 900)])
        let steps = [
            NavStep(instruction: "Continue on Main St", distance: 400, coordinate: polyline[20], maneuverSymbol: "arrow.up"),
        ]
        let route = GuidanceRoute(polyline: polyline, steps: steps, expectedTravelTime: nil)
        var announcer = GuidanceAnnouncer()
        let said = run(&announcer, route: route, target: 1, from: 0, to: 300, speed: 10)
        #expect(said.map(\.body) == [route.maneuvers[0].spoken])
    }

    @Test("After a reroute with the next exit far off, the first line says how long to stay on")
    func farExitAfterReroute() {
        func first(_ depart: String) -> String? {
            let polyline = TestGeometry.path(legs: [(0, 40_000), (40, 600)], spacing: 200)
            let steps = [
                NavStep(instruction: depart, distance: 0, coordinate: polyline[0], maneuverSymbol: "location.fill"),
                NavStep(instruction: "Take exit 12", distance: 40_000, coordinate: polyline[200], maneuverSymbol: "arrow.up.right"),
            ]
            let route = GuidanceRoute(polyline: polyline, steps: steps, expectedTravelTime: nil)
            var announcer = GuidanceAnnouncer()
            let said = run(&announcer, route: route, target: 1, from: 200, to: 500, speed: 29, isRestart: true)
            #expect(said.count == 1)
            return said.first?.body
        }
        #expect(first("Head north on Highway 9") == "Continue on Highway 9 for 25 miles")
        #expect(first("Head north") == "Continue for 25 miles")
    }

    @Test("Seconds to the next prompt of the same turn, and none while stopped or once the last is given")
    func secondsToNextPrompt() throws {
        let route = route()
        var announcer = GuidanceAnnouncer()
        func input(_ along: Double, speed: Double) -> GuidanceAnnouncer.Input {
            GuidanceAnnouncer.Input(
                route: route, targetIndex: 1, distanceToTarget: route.maneuvers[1].along - along,
                along: along, speed: speed, isRestart: false
            )
        }
        _ = announcer.update(input(0, speed: 10))
        _ = announcer.update(input(385, speed: 10))
        let due = try #require(announcer.secondsUntilNextPrompt(input(400, speed: 10)))
        #expect(abs(due - 6) < 0.2)
        #expect(announcer.secondsUntilNextPrompt(input(400, speed: 0)) == nil)
        _ = announcer.update(input(470, speed: 10))
        #expect(announcer.secondsUntilNextPrompt(input(480, speed: 10)) == nil)
    }

    @Test("In a crawl an exit is still called at 2 miles and half a mile, once more at a quarter mile, and at 200 feet")
    func exitInSlowTraffic() {
        let (polyline, steps) = Routes.highwayExit
        let route = GuidanceRoute(polyline: polyline, steps: steps, expectedTravelTime: nil)
        var steady = GuidanceAnnouncer()
        let at15 = run(&steady, route: route, target: 1, from: 0, to: 5195, speed: 6.7).filter { $0.maneuverID == 1 }
        #expect(at15.map(\.tier) == [.early, .near, .now])

        var crawling = GuidanceAnnouncer()
        let at9 = run(&crawling, route: route, target: 1, from: 0, to: 5195, speed: 4).filter { $0.maneuverID == 1 }
        #expect(at9.map(\.tier) == [.early, .near, .near, .now])

        let slow = GuidanceAnnouncer.thresholds(speed: 6.7, kind: .exit, leadDistance: 5200)
        #expect(slow.early == 3200)
        #expect(slow.near == 800)
        #expect(slow.now == 61)
        #expect(GuidanceAnnouncer.thresholds(speed: 6.7, kind: .fork, leadDistance: 5200).near == 120)
        #expect(GuidanceAnnouncer.thresholds(speed: 6.7, kind: .fork, leadDistance: 5200, isFreewayChoice: true).near == 800)
    }

    @Test("Speed swinging around 25 mph before an exit does not repeat its calls")
    func exitWithSwingingSpeed() {
        let (polyline, steps) = Routes.highwayExit
        let route = GuidanceRoute(polyline: polyline, steps: steps, expectedTravelTime: nil)
        var announcer = GuidanceAnnouncer()
        var said: [Announcement] = []
        var along = 4300.0
        var second = 0
        while along < 5195 {
            let speed = second % 10 < 5 ? 9.5 : 13.0
            said += announcer.update(GuidanceAnnouncer.Input(
                route: route, targetIndex: 1, distanceToTarget: 5200 - along,
                along: along, speed: speed, isRestart: false, time: Double(second)
            ))
            along += speed
            second += 1
        }
        #expect(said.filter { $0.tier == .near }.count <= 1)
        #expect(said.filter { $0.tier == .now }.count == 1)
    }

    @Test("A merge with no other way to go is not spoken; eight seconds later the next exit is")
    func joiningAFreeway() throws {
        @MainActor func texts(exitAt: Double, trait: ManeuverTrait?) -> [RecordingSpeech.Prompt] {
            let polyline = TestGeometry.path(legs: [(0, 400), (40, 600), (0, exitAt - 1000), (40, 400)], spacing: 50)
            func point(_ along: Double) -> CLLocationCoordinate2D { DriveReplay(polyline: polyline).coordinate(at: along) }
            let (engine, speech, clock) = DriveReplay.makeEngine()
            engine.startNavigation(polyline: polyline, steps: [
                NavStep(instruction: "Head north on Main St", distance: 0, coordinate: polyline[0], maneuverSymbol: "", kind: .depart),
                NavStep(instruction: "Take the ramp onto I-80", distance: 400, coordinate: point(400), maneuverSymbol: "", kind: .rampOn, roadAfter: "I-80"),
                NavStep(instruction: "Merge onto I-80", distance: 600, coordinate: point(1000), maneuverSymbol: "", kind: .merge, roadAfter: "I-80", trait: trait),
                NavStep(instruction: "Take exit 42B", distance: exitAt - 1000, coordinate: point(exitAt), maneuverSymbol: "", kind: .exit),
            ])
            DriveReplay(polyline: polyline).drive(engine, clock: clock, speed: 25, to: min(exitAt - 1000, 2000))
            engine.stopNavigation()
            return speech.prompts
        }
        let near = texts(exitAt: 4200, trait: .onlyWay)
        #expect(!near.contains { $0.text.lowercased().contains("merge") })
        let exit = try #require(near.last)
        #expect(exit.text == "In 2 miles, take exit 42B")
        #expect(abs((exit.along ?? 0) - 1225) < 60)

        let far = texts(exitAt: 20_000, trait: .onlyWay)
        #expect(far.last?.text == "Continue on I 80 for 12 miles")
        #expect(texts(exitAt: 4200, trait: nil).contains { $0.text.lowercased().contains("merge onto i 80") })
    }

    @Test("Once both signs of an exit and its split were read out, the last call is short")
    func shortLastCall() throws {
        let polyline = TestGeometry.path(legs: [(0, 5200), (20, 140), (0, 800)])
        let route = GuidanceRoute(polyline: polyline, steps: [
            NavStep(instruction: "Take exit 42B onto SR-9 toward Sample Ave", distance: 5200, coordinate: polyline[260], maneuverSymbol: "", kind: .exit),
            NavStep(instruction: "Keep left toward Eastport", distance: 140, coordinate: polyline[267], maneuverSymbol: "", kind: .fork),
        ], expectedTravelTime: nil)
        @MainActor func lastCall(heard: Bool) throws -> String {
            var announcer = GuidanceAnnouncer()
            let first = run(&announcer, route: route, target: 1, from: 4300, to: 4700, speed: 25)
            let near = try #require(first.last { $0.tier == .near })
            if heard { announcer.finished(key: near.key) }
            let later = run(&announcer, route: route, target: 1, from: 4725, to: 5190, speed: 25)
            return try #require(later.last).body
        }
        #expect(try lastCall(heard: true) == "Take exit 42B, then keep left")
        #expect(try lastCall(heard: false) == "Take exit 42B onto State Route 9 toward Sample Avenue, then keep left toward Eastport")
    }

    @Test("The arrow comes from the action, not from the road's name", arguments: [
        ("Turn right onto Bear Creek Road", ManeuverKind.turn), ("Turn left onto North Fork Road", .turn),
        ("Turn right onto Merge Street", .turn), ("Turn left onto Exit Road", .turn),
        ("Continue on Rotary Way", .continueOn), ("Bear right onto Main St", .bear),
        ("Take exit 12 toward Left Fork", .exit), ("Keep left at the fork onto I-80", .fork),
        ("Merge onto I-80", .merge), ("Turn right onto Destination Drive", .turn), ("Head toward Main St", .depart),
    ])
    func kindFromAction(text: String, kind: ManeuverKind) {
        #expect(ManeuverText.kind(of: text) == kind)
    }

    @Test("Stopped in traffic, nothing new is announced")
    func stoppedSaysNothing() {
        let route = route()
        var announcer = GuidanceAnnouncer()
        var said: [Announcement] = []
        for _ in 0..<20 {
            said += announcer.update(GuidanceAnnouncer.Input(
                route: route, targetIndex: 1, distanceToTarget: 100, along: 400, speed: 0, isRestart: true
            ))
        }
        #expect(said.count <= 1)
    }

    @Test("Prompt distances follow speed: sooner on a freeway, later on a street")
    func thresholdsByRoadClass() {
        let freeway = GuidanceAnnouncer.thresholds(speed: 29, kind: .exit, leadDistance: 20_000)
        #expect(freeway.early == 3200)
        #expect(freeway.near == 800)
        #expect(freeway.now == 150)
        let street = GuidanceAnnouncer.thresholds(speed: 8, kind: .turn, leadDistance: 300)
        #expect(street.early == nil)
        #expect(street.near == 120)
        #expect(street.now == 32)
        let arterial = GuidanceAnnouncer.thresholds(speed: 18, kind: .turn, leadDistance: 2000)
        #expect(arterial.early == 800)
    }
}

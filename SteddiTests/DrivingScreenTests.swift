import Testing
import Foundation
import CoreLocation
@testable import Steddi

private func startDate() -> Date { Date(timeIntervalSince1970: 1_800_000_000) }

private func northMeters(_ coordinate: CLLocationCoordinate2D) -> Double {
    RouteGeometry.haversineDistance(from: TestGeometry.origin, to: coordinate)
}

@Suite("Cameras a driver passes often")
struct CameraAlarmTests {

    private func camera(_ meters: Double, id: String = "osm-1") -> SpeedCameraAlert {
        SpeedCameraAlert(alertID: id, kind: .speedCamera, coordinate: TestGeometry.origin, distanceMeters: meters)
    }

    private func car(_ mph: Double, limit: Double?) -> CameraAlarm.Car {
        CameraAlarm.Car(speedMPS: mph / 2.23694, limitMPS: limit.map { $0 / 2.23694 })
    }

    @Test("How a camera is first announced", arguments: [
        (false, 45, 45, 340, .speak),
        (false, 45, nil, 340, .speak),
        (true, 45, 45, 340, .iconOnly),
        (true, 50, 45, 340, .iconOnly),
        (true, 53, 45, 340, .speak),
        (true, 45, nil, 340, .tone),
        (false, 45, 45, 60, .cardOnly),
        (false, 55, 45, 60, .tone),
    ] as [(Bool, Double, Double?, Double, AlertClass)])
    func first(isFamiliar: Bool, mph: Double, limit: Double?, meters: Double, expected: AlertClass) {
        var alarm = CameraAlarm()
        let seen = alarm.see(camera(meters), bearing: 0, car: car(mph, limit: limit)) { _, _ in isFamiliar }
        #expect(seen.isNew && seen.alert.alertClass == expected)
    }

    @Test("Speeding up toward a known camera sounds once, and only while there is time")
    func soundsLater() {
        var alarm = CameraAlarm()
        func see(_ meters: Double, _ mph: Double) -> (alert: SpeedCameraAlert, isNew: Bool) {
            alarm.see(camera(meters), bearing: 0, car: car(mph, limit: 45)) { _, _ in true }
        }
        #expect(see(340, 45).alert.alertClass == .iconOnly)
        let louder = see(250, 55)
        #expect(louder.isNew && louder.alert.alertClass == .speak)
        #expect(!see(220, 56).isNew)

        alarm = CameraAlarm()
        _ = see(340, 45)
        #expect(!see(60, 55).isNew)
    }

    @Test("A camera counts as passed once, and not when a new road takes it out of view")
    func passing() {
        var alarm = CameraAlarm()
        let driving = car(45, limit: 45)
        func passed(ahead: [SpeedCameraAlert] = []) -> [String] {
            alarm.takePassed(ahead: ahead, speedMPS: 20).map { $0.id }
        }
        _ = alarm.see(camera(30), bearing: 10, car: driving) { _, _ in false }
        alarm.startNewRoad()
        #expect(passed().isEmpty)
        _ = alarm.see(camera(30), bearing: 10, car: driving) { _, _ in false }
        #expect(passed(ahead: [camera(30)]).isEmpty)
        #expect(passed() == ["osm-1"])
        _ = alarm.see(camera(30), bearing: 10, car: driving) { _, _ in false }
        #expect(passed().isEmpty)
        _ = alarm.see(camera(300, id: "osm-2"), bearing: 10, car: driving) { _, _ in false }
        #expect(passed().isEmpty)
    }

    @Test("The warning comes twelve seconds ahead, and never nearer than 150 or farther than 500 meters", arguments: [
        (30.0, 161.0), (45, 241), (80, 429), (5, 150), (110, 500),
    ])
    func warnsInTime(mph: Double, meters: Double) {
        let alarm = CameraAlarm()
        #expect(alarm.isDue(camera(meters - 1), speedMPS: mph / 2.23694))
        #expect(!alarm.isDue(camera(meters + 1), speedMPS: mph / 2.23694))
    }

    @Test("A camera on screen stays there when the car slows down")
    func staysDue() {
        var alarm = CameraAlarm()
        _ = alarm.see(camera(400), bearing: 0, car: car(75, limit: 65)) { _, _ in false }
        #expect(alarm.isDue(camera(300), speedMPS: 0))
    }

    private func warning(mph: Double, limit: Double?, meters: Double) -> CameraSounds {
        var sounds = CameraSounds()
        sounds.add(CameraSounds.Warning(alert: camera(meters), car: car(mph, limit: limit), since: startDate()))
        return sounds
    }

    @Test("The chime and the words wait for the turn instruction, and the words wait for the chime")
    func soundsWaitForTurn() {
        var sounds = warning(mph: 45, limit: 45, meters: 240)
        func tick(_ seconds: Double, busy: Bool) -> [CameraSounds.Action] {
            sounds.tick(now: startDate().addingTimeInterval(seconds), isVoiceBusy: busy)
        }
        #expect(tick(0, busy: true).isEmpty)
        #expect(tick(3, busy: false) == [.chime])
        #expect(tick(3.1, busy: false).isEmpty)
        #expect(tick(3.4, busy: false) == [.words(alertID: "osm-1")])
        #expect(sounds.isIdle)
    }

    @Test("When the voice ends too late only a driver over the limit still hears the chime", arguments: [
        (45.0, []), (53, [CameraSounds.Action.chime]),
    ] as [(Double, [CameraSounds.Action])])
    func tooLate(mph: Double, expected: [CameraSounds.Action]) {
        var sounds = warning(mph: mph, limit: 45, meters: 240)
        func tick(_ seconds: Double, busy: Bool) -> [CameraSounds.Action] {
            sounds.tick(now: startDate().addingTimeInterval(seconds), isVoiceBusy: busy)
        }
        #expect(tick(0, busy: true).isEmpty)
        #expect(tick(8.5, busy: false) == expected)
        #expect(sounds.isIdle)
    }

    @Test("From 30 percent over the chime does not wait for the voice, the words do")
    func wellOverChimesAtOnce() {
        var sounds = warning(mph: 60, limit: 45, meters: 320)
        func tick(_ seconds: Double, busy: Bool) -> [CameraSounds.Action] {
            sounds.tick(now: startDate().addingTimeInterval(seconds), isVoiceBusy: busy)
        }
        #expect(tick(0, busy: true) == [.chime])
        #expect(tick(1, busy: true).isEmpty)
        #expect(tick(2, busy: false) == [.words(alertID: "osm-1")])
    }

    @Test("The words say how far the camera is")
    @MainActor
    func saysDistance() {
        let request = CameraSoundPlayer.request(camera(160), car: car(30, limit: 30), along: 1_000)
        #expect(request.text(at: 1_008) == "In 500 feet, speed camera ahead")
        #expect(CameraSoundPlayer.request(camera(160), car: car(30, limit: 30), along: nil).text(at: 1_008) == "Speed camera ahead")
    }

    @Test("A camera is known after three drives in its direction, and new again after 60 days")
    func history() throws {
        let name = "camera-history-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let history = CameraHistory(defaults: defaults)
        let day = 86_400.0
        for drive in 0..<3 {
            #expect(!history.isFamiliar("osm-1", bearing: 350, now: startDate()))
            history.notePassed("osm-1", bearing: drive == 1 ? 5 : 350, now: startDate().addingTimeInterval(Double(drive) * day))
        }
        let later = startDate().addingTimeInterval(3 * day)
        #expect(CameraHistory(defaults: defaults).isFamiliar("osm-1", bearing: 355, now: later))
        #expect(!history.isFamiliar("osm-1", bearing: 175, now: later))
        #expect(!history.isFamiliar("osm-2", bearing: 355, now: later))
        #expect(!history.isFamiliar("osm-1", bearing: 355, now: later.addingTimeInterval(61 * day)))
    }

    @Test("A small camera card keeps Not there for the driver's own report")
    func smallCard() {
        var own = camera(300, id: "report-\(UUID().uuidString)")
        own.alertClass = .iconOnly
        let card = NavDisplay.cameraCard(own, hasRerouteCard: false)
        #expect(card.isCompact && card.canDismiss)
    }
}

@Suite("Color of the speed after the limit goes down")
struct FallingLimitTests {

    /// Speeds one second apart after the limit drops from 65 to `limit`.
    private func levels(_ speeds: [Double], limit: Double = 45, before: Double = 65) -> [SpeedWarning.Level] {
        var warning = SpeedWarning()
        for second in -4...(-1) {
            warning.update(
                speedMph: before, limitMph: 65, isEstimated: false, at: startDate().addingTimeInterval(Double(second))
            )
        }
        return speeds.enumerated().map { second, speed in
            warning.update(
                speedMph: speed, limitMph: limit, isEstimated: false, at: startDate().addingTimeInterval(Double(second))
            )
            return warning.level
        }
    }

    @Test("Slowing down stays yellow, for eight seconds at most")
    func slowing() {
        let found = levels((0..<10).map { 76 - Double($0) })
        #expect(found.prefix(8).allSatisfy { $0 == .over })
        #expect(found[8] == .wellOver)
        #expect(levels([65, 63, 61, 59, 57, 54, 50, 46]).last == SpeedWarning.Level.none)
    }

    @Test("Down to 25 or less it waits four seconds")
    func lowLimit() {
        let found = levels((0..<6).map { 60 - 2 * Double($0) }, limit: 25)
        #expect(found.prefix(4).allSatisfy { $0 == .over })
        #expect(found[4] == .wellOver)
    }

    @Test("Not slowing turns red after three seconds, and speeding up at once")
    func notSlowing() {
        #expect(levels([65, 65, 65, 65]) == [.over, .over, .over, .wellOver])
        #expect(levels([65, 66, 67.5]) == [.over, .over, .wellOver])
    }

    @Test("A dial that was red before the change stays red")
    func alreadyRed() {
        #expect(levels([88, 86], before: 88) == [.wellOver, .wellOver])
    }
}

@Suite("Arrival minute")
struct ArrivalClockTests {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ minute: Double, _ second: Double = 0) -> Date {
        now.addingTimeInterval(minute * 60 + second)
    }
    private func minute(_ date: Date) -> Int { Int(date.timeIntervalSince(now) / 60) }

    @Test("A new minute has to last three minutes, 20 seconds past the change")
    func waits() {
        var clock = ArrivalClock()
        func shown(_ arrival: Date, now: Date) -> Int { minute(clock.update(arrival, now: now)) }
        #expect(shown(at(30, 50), now: now) == 30)
        #expect(shown(at(31, 15), now: at(1)) == 30)
        #expect(shown(at(31, 30), now: at(2)) == 30)
        #expect(shown(at(31, 10), now: at(3)) == 30)
        #expect(shown(at(31, 30), now: at(4)) == 30)
        #expect(shown(at(31, 30), now: at(6, 59)) == 30)
        #expect(shown(at(31, 30), now: at(7)) == 31)
        #expect(shown(at(30, 30), now: at(8)) == 31)
        #expect(shown(at(30, 30), now: at(11)) == 30)
    }

    @Test("It changes at once when it is two minutes off, when the clock reaches it, and near the end")
    func atOnce() {
        var clock = ArrivalClock()
        func shown(_ arrival: Date, now: Date) -> Int { minute(clock.update(arrival, now: now)) }
        _ = clock.update(at(30), now: now)
        #expect(shown(at(32, 30), now: at(1)) == 32)
        #expect(shown(at(30, 30), now: at(2)) == 30)
        #expect(shown(at(31, 30), now: at(27)) == 31)
        #expect(shown(at(32, 5), now: at(31, 10)) == 32)
    }

    @Test("Standing at a red light does not move the arrival time")
    @MainActor
    func redLight() {
        let line = TestGeometry.path(legs: [(0, 56_000)], spacing: 500)
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: line, steps: [], expectedTravelTime: 39 * 60)
        let replay = DriveReplay(polyline: line)
        replay.drive(engine, clock: clock, speed: 24, to: 2_400)
        let before = engine.arrivalTime
        for _ in 0..<45 {
            DriveReplay.feed(
                [replay.fix(at: 2_400, speed: 0, time: clock.now.addingTimeInterval(1))], to: engine, clock: clock
            )
            #expect(engine.arrivalTime == before)
        }
        #expect(engine.etaSeconds > 0)
        engine.stopNavigation()
    }
}

@Suite("The card, the voice and the next turn")
@MainActor
struct TurnOnScreenTests {

    private func start(_ legs: [(bearing: Double, meters: Double)]) -> (NavigationEngine, ReplayClock, DriveReplay) {
        let line = TestGeometry.path(legs: legs)
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: line, steps: CustomRouteBuilder.buildSteps(from: line))
        return (engine, clock, DriveReplay(polyline: line))
    }

    private func go(
        _ engine: NavigationEngine, _ clock: ReplayClock, _ replay: DriveReplay, from: Double, to: Double
    ) {
        DriveReplay.feed(
            replay.fixes(speed: 13, from: from, to: to, startingAt: clock.now.addingTimeInterval(1)),
            to: engine, clock: clock
        )
    }

    @Test("The card changes to the exit in the same second the voice names it, and never goes back")
    func cardFollowsVoice() {
        let line = TestGeometry.path(legs: [(0, 9_000), (45, 500)], spacing: 50)
        let exit = DriveReplay(polyline: line).coordinate(at: 9_000)
        let steps = [
            NavStep(instruction: "Head north on Highway 9", distance: 0, coordinate: line[0], maneuverSymbol: "location.fill"),
            NavStep(
                instruction: "Take exit 12 toward Harbor Blvd", distance: 9_000, coordinate: exit,
                maneuverSymbol: "arrow.up.right"
            ),
            NavStep(
                instruction: "Arrive at your destination", distance: 500, coordinate: line[line.count - 1],
                maneuverSymbol: "flag.fill"
            ),
        ]
        let (engine, speech, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: line, steps: steps)
        var shownAt: Double?
        DriveReplay(polyline: line).drive(engine, clock: clock, speed: 25, to: 8_900) { _ in
            let isNamed = speech.texts.contains { $0.contains("12") }
            #expect((engine.instruction == "Take exit 12 toward Harbor Blvd") == isNamed)
            if isNamed, shownAt == nil { shownAt = engine.stepDistanceRaw }
        }
        #expect((shownAt ?? 0) > 3_000)
        engine.stopNavigation()
    }

    @Test("Two quick turns are marked from shortly before the first until it is done")
    func quickTurns() {
        let (engine, clock, replay) = start([(0, 800), (90, 140), (0, 1_500)])
        go(engine, clock, replay, from: 0, to: 400)
        #expect(!engine.followOnIsClose && !engine.followOnInstruction.isEmpty)
        go(engine, clock, replay, from: 413, to: 780)
        #expect(engine.followOnIsClose)
        #expect(NavDisplay.banner(NavReadout(engine: engine, session: nil)).next?.close != nil)
        go(engine, clock, replay, from: 830, to: 920)
        #expect(!engine.followOnIsClose)
        engine.stopNavigation()

        let (apart, apartClock, apartReplay) = start([(0, 800), (90, 250), (0, 1_500)])
        go(apart, apartClock, apartReplay, from: 0, to: 780)
        #expect(!apart.followOnIsClose && !apart.followOnInstruction.isEmpty)
        #expect(NavDisplay.banner(NavReadout(engine: apart, session: nil)).next?.close == nil)
        apart.stopNavigation()
    }

    @Test("The screen is quiet from 800 feet before a turn until three seconds after it")
    func nearTurn() {
        let (engine, clock, replay) = start([(0, 800), (90, 2_000)])
        go(engine, clock, replay, from: 0, to: 500)
        #expect(!engine.isNearTurn)
        go(engine, clock, replay, from: 513, to: 790)
        #expect(engine.isNearTurn)
        go(engine, clock, replay, from: 803, to: 950)
        #expect(!engine.isNearTurn)
        engine.stopNavigation()
    }
}

@Suite("The road ahead with weak GPS")
@MainActor
struct WeakGPSRoadTests {

    @Test("The limit and the camera follow the estimated position")
    func followsEstimate() {
        let line = TestGeometry.path(legs: [(0, 4_000)])
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: line, steps: [])
        engine.speedLimitProvider = { coordinate, _, _ in
            (mph: northMeters(coordinate) < 800 ? 45 : 25, isEstimated: false)
        }
        engine.speedCameraProvider = { coordinate, _ in
            let ahead = 1_120 - northMeters(coordinate)
            guard ahead > 15, ahead <= 500 else { return [] }
            return [SpeedCameraAlert(
                alertID: "osm-1", kind: .speedCamera, coordinate: TestGeometry.origin, distanceMeters: ahead
            )]
        }
        var announced = 0
        engine.onSpeedCameraApproaching = { _ in announced += 1 }
        var replay = DriveReplay(polyline: line)
        replay.drive(engine, clock: clock, speed: 13, to: 500)
        #expect(engine.speedLimitMph == 45 && engine.approachingCamera == nil)

        replay.accuracy = 80
        func goOn(from: Double, to: Double) {
            DriveReplay.feed(
                replay.fixes(speed: 13, from: from, to: to, startingAt: clock.now.addingTimeInterval(1)),
                to: engine, clock: clock
            )
        }
        goOn(from: 513, to: 1_000)
        #expect(engine.isGPSWeak && engine.speedLimitMph == 25 && announced == 1)
        let first = engine.approachingCamera?.distanceMeters ?? 0
        #expect(ReportSpot(engine: engine) == nil)
        goOn(from: 1_013, to: 1_100)
        #expect((engine.approachingCamera?.distanceMeters ?? .infinity) < first - 50)
        goOn(from: 1_113, to: 1_350)
        #expect(engine.approachingCamera == nil)
        engine.stopNavigation()
    }

    @Test("With no position at all the limit and the camera are gone")
    func lost() async {
        let h = DriveHarness()
        h.useSavedCommute()
        _ = await h.session.start(.commute(id: nil, direction: .originToDestination))
        h.engine.speedLimitProvider = { _, _, _ in (mph: 45, isEstimated: false) }
        h.drive(from: 0, to: 200)
        #expect(h.engine.speedLimitMph == 45)
        h.location.state = .lost
        h.clock.advance(12)
        h.session.housekeep()
        #expect(h.engine.speedLimitMph == nil)
    }

    @Test("While the car is moved on along the route the limit stays, and it goes when the guess ends")
    func keptWhileGuessing() async {
        let h = DriveHarness()
        h.useSavedCommute()
        _ = await h.session.start(.commute(id: nil, direction: .originToDestination))
        h.engine.speedLimitProvider = { coordinate, _, _ in
            (mph: coordinate.longitude < DriveTestRoad.point(east: 300).longitude ? 45 : 25, isEstimated: false)
        }
        h.drive(from: 0, to: 260)
        #expect(h.engine.speedLimitMph == 45)
        h.location.state = .lost
        func wait(_ seconds: Int) {
            for _ in 0..<seconds {
                h.clock.advance(1)
                h.engine.tick()
                h.session.housekeep()
            }
        }
        wait(8)
        #expect(h.engine.speedLimitMph == 25)
        wait(30)
        #expect(h.engine.speedLimitMph == nil)
    }
}

@Suite("The phone beside the car's screen, and after the drive")
struct PhoneBesideCarTests {

    private func shown(_ steps: [(second: Double, isCovered: Bool, toTurn: Double?)]) -> [Bool] {
        var cover = CarMapCover()
        return steps.map { step in
            cover.update(
                isCovered: step.isCovered, secondsToTurn: step.toTurn, at: startDate().addingTimeInterval(step.second)
            )
            return cover.isPhoneShowingMap
        }
    }

    @Test("The phone takes the map after three covered seconds and gives it back after two")
    func takesAndReturns() {
        #expect(shown([
            (0, true, 90), (2.5, true, 88), (3, true, 87), (4, false, 86), (5.5, false, 85), (6, false, 84)
        ]) == [false, false, true, true, true, false])
    }

    @Test("A short cover changes nothing, a close turn does not wait, and the last ten seconds stay as they are")
    func aroundTurns() {
        #expect(shown([(0, true, nil), (2, false, nil), (4, true, nil), (6, true, nil)]) == [false, false, false, false])
        #expect(shown([(0, true, 29), (1, false, 12), (4, false, 9), (9, false, 40)]) == [true, true, true, false])
    }

    @Test("A car that never says its screen is covered keeps today's list on the phone")
    @MainActor
    func silentCar() {
        let screens = CarScreens()
        #expect(!screens.isMapCovered)
        screens.mainScreen(isInFront: false)
        #expect(screens.isMapCovered)
        screens.dashboard(isInFront: true)
        #expect(!screens.isMapCovered)
    }

    @Test("Each extra tap after Done holds the home list a little longer, up to two seconds")
    func holdsTaps() {
        var hold = AfterDriveHold()
        hold.touch()
        #expect(hold.until == nil)
        hold.start(at: startDate())
        #expect(hold.until == startDate().addingTimeInterval(0.7))
        hold.touch()
        #expect(abs((hold.until ?? .distantPast).timeIntervalSince(startDate()) - 1.1) < 0.001)
        for _ in 0..<5 { hold.touch() }
        #expect(hold.until == startDate().addingTimeInterval(2))
    }
}

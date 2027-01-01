import Testing
import Foundation
import CoreLocation
@testable import Steddi

@MainActor
@Suite("GPS signal")
struct GPSSignalTests {

    private func makeEngine() -> (NavigationEngine, ReplayClock) {
        let made = DriveReplay.makeEngine()
        begin(made.engine)
        return (made.engine, made.clock)
    }

    private func begin(_ engine: NavigationEngine, preservingAlerts: Bool = false) {
        let route = (0...50).map { DriveTestRoad.point(east: Double($0) * 100) }
        engine.startNavigation(polyline: route, steps: [
            NavStep(instruction: "", distance: 5_000, coordinate: route[0], maneuverSymbol: "arrow.up"),
            NavStep(instruction: "", distance: 0, coordinate: route[50], maneuverSymbol: "flag.fill")
        ], preservingAlerts: preservingAlerts)
    }

    private func drive(_ engine: NavigationEngine, _ clock: ReplayClock, seconds: Int = 3, speed: Double = 20) {
        for second in 0..<seconds {
            clock.now += 1
            engine.updateLocation(DriveTestRoad.fix(east: 100 + Double(second) * max(0, speed), speed: speed, at: clock.now))
        }
    }

    private func wait(_ engine: NavigationEngine, _ clock: ReplayClock, _ seconds: TimeInterval) {
        clock.now += seconds
        engine.updateSignal()
    }

    @Test("Moving: the signal counts as lost after 5 seconds, and the first position brings it back")
    func moving() {
        let (engine, clock) = makeEngine()
        defer { engine.stopNavigation() }
        drive(engine, clock)
        wait(engine, clock, 5)
        #expect(engine.signal == .good && engine.knownSpeedMph != nil)
        wait(engine, clock, 1)
        #expect(engine.signal == .lost && engine.knownSpeedMph == nil)
        drive(engine, clock, seconds: 1)
        #expect(engine.signal == .good && engine.knownSpeedMph != nil)
    }

    @Test("Standing still: 0 stays for 10 seconds")
    func standing() {
        let (engine, clock) = makeEngine()
        defer { engine.stopNavigation() }
        drive(engine, clock, speed: 0)
        wait(engine, clock, 9)
        #expect(engine.signal == .good && engine.knownSpeedMph == 0)
        wait(engine, clock, 2)
        #expect(engine.signal == .lost)
    }

    @Test("Positions without a speed keep the last one for 5 seconds, then it is unknown, never 0")
    func speedlessFixes() {
        let (engine, clock) = makeEngine()
        defer { engine.stopNavigation() }
        drive(engine, clock)
        let last = engine.currentSpeedMph
        #expect(last > 0)
        drive(engine, clock, seconds: 5, speed: -1)
        #expect(engine.knownSpeedMph == last)
        drive(engine, clock, seconds: 1, speed: -1)
        #expect(engine.knownSpeedMph == nil && engine.signal == .good)
    }

    @Test("Starting in a garage waits for the first position, after a moment")
    func garage() {
        let (engine, clock) = makeEngine()
        defer { engine.stopNavigation() }
        wait(engine, clock, 1)
        #expect(engine.signal == .good)
        wait(engine, clock, 1)
        #expect(engine.signal == .waiting)
        drive(engine, clock, seconds: 1)
        #expect(engine.signal == .good)
    }

    @Test("A new route during the drive neither hides a lost signal nor looks like one")
    func reroute() {
        let (engine, clock) = makeEngine()
        defer { engine.stopNavigation() }
        drive(engine, clock)
        begin(engine, preservingAlerts: true)
        wait(engine, clock, 3)
        #expect(engine.signal == .good && engine.knownSpeedMph != nil)
        wait(engine, clock, 3)
        #expect(engine.signal == .lost)
        begin(engine, preservingAlerts: true)
        #expect(engine.signal == .lost)
    }

    @Test("Imprecise positions are weak, not lost")
    func weak() {
        let (engine, clock) = makeEngine()
        defer { engine.stopNavigation() }
        drive(engine, clock)
        clock.now += 1
        engine.updateLocation(DriveTestRoad.fix(east: 200, accuracy: 80, at: clock.now))
        #expect(engine.signal == .weak)
    }

    @Test("The arrow is half as strong only while the signal is lost")
    func arrow() {
        #expect(NavMapFollower.puckOpacity(.lost) == 0.5)
        #expect(NavMapFollower.puckOpacity(.weak) == 1 && NavMapFollower.puckOpacity(.good) == 1)
    }

    @Test("The car says No GPS without a limit or a warning, and dashes for an unknown speed")
    func carSpeed() {
        let lost = CarPlaySpeed(
            mph: nil, limitMph: 65, isEstimated: false, level: .wellOver, unit: .miles, signal: .lost
        )
        #expect(lost.display == "No GPS" && lost.level == .none)
        let unknown = CarPlaySpeed(mph: nil, limitMph: 65, isEstimated: false, level: .none, unit: .miles)
        #expect(unknown.display == "-- · limit 65")
    }

    @Test("The Lock Screen is told every second while no position comes in")
    func lockScreenIsTold() async {
        let h = DriveHarness()
        h.useSavedCommute()
        _ = await h.session.start(.commute(id: nil, direction: .originToDestination))
        h.drive(from: 0, to: 260)
        let before = h.activityUpdates
        h.clock.advance(3)
        h.session.housekeep()
        #expect(h.activityUpdates == before)
        h.clock.advance(3)
        h.session.housekeep()
        h.clock.advance(1)
        h.session.housekeep()
        #expect(h.activityUpdates == before + 2)
    }
}

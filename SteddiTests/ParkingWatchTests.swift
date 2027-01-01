import Testing
import Foundation
import CoreLocation
@testable import Steddi

@Suite("Parked or only waiting")
struct ParkingWatchTests {

    private let begin = Date(timeIntervalSince1970: 1_800_000_000)
    private let door = DriveTestRoad.point(east: 10_000)

    private func watch(places: [CLLocationCoordinate2D] = [], inCar: Bool = false) -> ParkingWatch {
        ParkingWatch(
            doors: [door], places: places, start: DriveTestRoad.point(east: 0), isCarConnected: inCar, now: begin
        )
    }

    private func note(
        _ watch: inout ParkingWatch, east: Double, speed: Double, accuracy: Double = 5, from second: Double, for seconds: Double
    ) {
        for offset in stride(from: 0, through: seconds, by: 1) {
            watch.note(DriveTestRoad.fix(
                east: east, speed: speed, accuracy: accuracy, at: begin.addingTimeInterval(second + offset)
            ))
        }
    }

    private func verdict(_ watch: ParkingWatch, at second: Double, locked: Bool = true, tunnel: Bool = false) -> ParkingWatch.Verdict {
        watch.verdict(at: begin.addingTimeInterval(second), isPhoneLocked: locked, isInTunnel: tunnel)
    }

    @Test("Walking, or one jumpy position, is not driving")
    func walkingIsNotDriving() {
        var w = watch()
        note(&w, east: 9_800, speed: 1.4, from: 0, for: 60)
        w.note(DriveTestRoad.fix(east: 9_800, speed: 9, at: begin.addingTimeInterval(61)))
        note(&w, east: 9_800, speed: 1.4, from: 62, for: 10)
        #expect(w.lastRolledAt == nil)
        #expect(w.lastDroveAt == nil)
    }

    @Test("Waiting in the driveway before leaving ends nothing")
    func drivewayBeforeLeaving() {
        var w = watch(places: [DriveTestRoad.point(east: 0)])
        note(&w, east: 5, speed: 0, from: 0, for: 60)
        #expect(verdict(w, at: 700) == .driving)
    }

    @Test("Back home ten minutes after giving up on the trip: the drive is not finished")
    func backHome() {
        var w = watch(places: [DriveTestRoad.point(east: 30)])
        note(&w, east: 2_000, speed: 13, from: 0, for: 10)
        note(&w, east: 40, speed: 13, from: 200, for: 10)
        note(&w, east: 30, speed: 0, from: 211, for: 10)
        #expect(verdict(w, at: 800) == .driving)
        #expect(verdict(w, at: 811) == .notFinished)
    }

    @Test("Ten minutes near the destination is an arrival, and the clock stands while the car is connected")
    func nearTheDoor() {
        var w = watch()
        note(&w, east: 9_700, speed: 13, from: 0, for: 10)
        note(&w, east: 9_700, speed: 0, from: 11, for: 5)
        #expect(verdict(w, at: 600) == .driving)
        #expect(verdict(w, at: 611) == .arrived)

        w.carCame()
        #expect(verdict(w, at: 5_000) == .driving)
        #expect(w.parkedSeconds(at: begin.addingTimeInterval(5_000)) == 0)
    }

    @Test("A gas stop far from everything keeps the drive for an hour and a half")
    func gasStop() {
        var w = watch()
        note(&w, east: 4_000, speed: 13, from: 0, for: 10)
        note(&w, east: 4_000, speed: 0, from: 11, for: 10)
        #expect(verdict(w, at: 3_600) == .driving)
        #expect(verdict(w, at: 5_420) == .notFinished)
    }

    @Test("The car's screen goes away: only slow, near the door and with the phone locked is that parking")
    func carLeft() {
        var slow = watch(inCar: true)
        note(&slow, east: 9_700, speed: 13, from: 0, for: 10)
        note(&slow, east: 9_700, speed: 1, from: 11, for: 5)
        let slowParked = slow.carLeft(at: begin.addingTimeInterval(17))
        #expect(slowParked)
        #expect(verdict(slow, at: 80) == .driving)
        #expect(verdict(slow, at: 87, locked: false) == .driving)
        #expect(verdict(slow, at: 87) == .arrived)

        var moving = watch(inCar: true)
        note(&moving, east: 9_700, speed: 13, from: 0, for: 10)
        let movingParked = moving.carLeft(at: begin.addingTimeInterval(11))
        #expect(!movingParked)

        var far = watch(inCar: true)
        note(&far, east: 9_000, speed: 13, from: 0, for: 10)
        note(&far, east: 9_000, speed: 0, from: 11, for: 5)
        let farParked = far.carLeft(at: begin.addingTimeInterval(17))
        #expect(!farParked)
    }

    @Test("Signal lost in the garage is an arrival after 90 seconds, in a tunnel or at speed it is not")
    func signalLost() {
        var w = watch(inCar: true)
        note(&w, east: 9_800, speed: 7, from: 0, for: 10)
        #expect(verdict(w, at: 99) == .driving)
        #expect(verdict(w, at: 100) == .arrived)
        #expect(verdict(w, at: 100, tunnel: true) == .driving)

        note(&w, east: 9_800, speed: 7, accuracy: 120, from: 101, for: 10)
        #expect(verdict(w, at: 120) == .driving)

        var fast = watch(inCar: true)
        note(&fast, east: 9_800, speed: 15, from: 0, for: 10)
        #expect(verdict(fast, at: 200) == .driving)
    }
}

@MainActor
@Suite("A drive nobody ends")
struct ParkedDriveTests {

    private let outbound = DriveStartRequest.commute(id: nil, direction: .originToDestination)

    private func started(lastTurn: Double? = nil) async -> DriveHarness {
        let h = DriveHarness()
        h.useSavedCommute()
        if let lastTurn {
            h.store.commute?.savedPlan?.steps.append(NavStep(
                instruction: "Turn right onto Garage Way", distance: 10_000 - lastTurn,
                coordinate: DriveTestRoad.point(east: lastTurn), maneuverSymbol: "arrow.turn.up.right"
            ))
        }
        _ = await h.session.start(outbound)
        return h
    }

    /// Drives to 300 m before the door and is switched off there.
    private func switchedOff() async -> (DriveHarness, rolled: Date) {
        let h = await started()
        h.session.carConnected()
        h.drive(from: 0, to: 9_697)
        let rolled = h.clock.now
        h.stand(at: 9_700, seconds: 5, every: 1)
        h.session.carDisconnected()
        h.isPhoneLocked = true
        return (h, rolled)
    }

    private func saysArrived(_ h: DriveHarness) -> Bool {
        h.guidanceSpeech.texts.contains { $0.contains("arrived") }
    }

    @Test("Twenty minutes at a gas station: the drive goes on, with its voice")
    func gasStop() async {
        let h = await started()
        h.drive(from: 0, to: 3_003)
        h.stand(at: 3_010, seconds: 20 * 60)
        #expect(h.session.phase == .active)
        #expect(!h.engine.isQuiet)
        h.guidanceSpeech.clear()
        h.drive(from: 3_016, to: 4_000)
        #expect(h.session.phase == .active)
        #expect(h.guidanceSpeech.texts.contains { $0.contains("Street 3") })
        #expect(h.records.isEmpty)
    }

    @Test("Three minutes at a light with one turn left: nothing ends, and the turn is spoken")
    func longLight() async {
        let h = await started(lastTurn: 9_930)
        h.drive(from: 0, to: 9_841)
        h.stand(at: 9_845, seconds: 185)
        #expect(h.session.phase == .active)
        #expect(!h.engine.hasArrived)
        h.drive(from: 9_850, to: 9_925, speed: 8)
        #expect(h.guidanceSpeech.texts.contains { $0.contains("Garage Way") })
        #expect(h.records.isEmpty)
    }

    @Test("Switched off near the door: silence at once, arrived after 70 seconds, saved without the time parked")
    func switchedOffNearTheDoor() async {
        let (h, rolled) = await switchedOff()
        #expect(h.engine.isQuiet)
        #expect(h.guidanceSpeech.stopCount == 1)
        #expect(h.session.phase == .active)
        h.guidanceSpeech.clear()
        h.guidanceSpeech.onNextTurnWanted?(0)

        h.stand(at: 9_700, seconds: 75)
        #expect(h.session.phase == .arrived)
        #expect(h.location.isEased)
        #expect(h.activity.last == "arrived")
        #expect(h.records.isEmpty)

        h.wait(600)
        #expect(h.session.phase == .idle)
        #expect(!h.location.navigationMode)
        #expect(h.activity.last == "end:cancelled")
        #expect(h.guidanceSpeech.texts.isEmpty)
        #expect(h.spoken.isEmpty)
        #expect(h.records.first?.completed == true)
        #expect(h.records.first?.endedAt == rolled)
    }

    @Test("The car drives on after being taken for parked: guidance and voice are back, and one drive is saved")
    func drivesOn() async {
        let (h, _) = await switchedOff()
        h.stand(at: 9_700, seconds: 75)
        #expect(h.session.phase == .arrived)
        h.guidanceSpeech.clear()

        h.drive(from: 9_705, to: 9_770)
        #expect(h.session.phase == .active)
        #expect(!h.engine.hasArrived)
        #expect(!h.engine.isQuiet)
        #expect(!h.location.isEased)
        #expect(h.mirror.isNavigating)
        h.drive(from: 9_783, to: 9_990)
        #expect(h.session.phase == .arrived)
        #expect(saysArrived(h))
        _ = h.session.end(.userEnded)
        #expect(h.records.count == 1)
        #expect((h.records.first?.endLongitude ?? -200) > DriveTestRoad.point(east: 9_900).longitude)
    }

    @Test("The car comes back within ten minutes: the drive goes on")
    func carComesBack() async {
        let (h, _) = await switchedOff()
        h.stand(at: 9_700, seconds: 75)
        h.session.carConnected()
        #expect(h.session.phase == .active)
        #expect(!h.engine.isQuiet)
    }

    @Test("The screen drops out while the car moves: the voice stays")
    func dropOutWhileMoving() async {
        let h = await started()
        h.session.carConnected()
        h.drive(from: 0, to: 9_700)
        h.session.carDisconnected()
        #expect(!h.engine.isQuiet)
    }

    @Test("Killed while it waits: the drive is saved as finished and not resumed")
    func killedWhileWaiting() async {
        let (h, rolled) = await switchedOff()
        h.stand(at: 9_700, seconds: 75)

        let relaunched = DriveHarness(relaunching: h)
        relaunched.clock.now = h.clock.now.addingTimeInterval(60)
        relaunched.session.resumeInterruptedDrive()
        #expect(relaunched.session.phase == .idle)
        #expect(relaunched.spoken.isEmpty)
        #expect(relaunched.records.first?.completed == true)
        #expect(relaunched.records.first?.endedAt == rolled)
    }

    @Test("The signal goes on the garage ramp: the drive ends there without a word")
    func garage() async {
        let h = await started()
        h.session.carConnected()
        h.drive(from: 0, to: 9_500)
        h.drive(from: 9_507, to: 9_850, speed: 7)
        h.guidanceSpeech.clear()
        h.wait(89)
        #expect(h.session.phase == .active)
        h.wait(2)
        #expect(h.session.phase == .arrived)
        #expect(h.guidanceSpeech.texts.isEmpty)
    }

    @Test("Forgotten far away overnight: the drive ends as not finished, where the car stopped")
    func forgotten() async {
        let h = await started()
        h.drive(from: 0, to: 3_003)
        let rolled = h.clock.now
        h.stand(at: 3_010, seconds: 91 * 60, every: 20)
        #expect(h.session.phase == .idle)
        #expect(h.records.first?.completed == false)
        #expect(h.records.first?.endedAt == rolled)
        #expect(h.activity.last == "end:cancelled")
    }

    @Test("A new start replaces a drive that has stood for ten minutes, and not one that is moving")
    func newStartReplacesAParkedDrive() async {
        let h = await started()
        h.drive(from: 0, to: 3_003)
        let busy = await h.session.start(outbound)
        #expect(!busy.didStart)
        h.stand(at: 3_010, seconds: 601)
        let outcome = await h.session.start(outbound)
        #expect(outcome.didStart)
        #expect(h.records.count == 1)
    }

    @Test("On foot to the door: the arrival shows and is not spoken")
    func walkingIn() async {
        let h = await started()
        h.drive(from: 0, to: 9_900)
        h.stand(at: 9_900, seconds: 50)
        h.guidanceSpeech.clear()
        h.drive(from: 9_901.4, to: 9_985, speed: 1.4)
        #expect(h.session.phase == .arrived)
        #expect(h.guidanceSpeech.texts.isEmpty)
    }

    @Test("In the car the arrival is spoken even after creeping to the door")
    func creepingInTheCar() async {
        let h = await started()
        h.engine.isHeardInCar = { true }
        h.drive(from: 0, to: 9_900)
        h.stand(at: 9_900, seconds: 50)
        h.drive(from: 9_901.4, to: 9_985, speed: 1.4)
        #expect(saysArrived(h))
    }

    @Test("Switched off at a trip stop: the stop counts, the next leg waits for the car, and the trip pauses after four hours")
    func tripStop() async {
        let h = DriveHarness()
        let trip = UUID()
        func leg(_ index: Int) -> TripLeg {
            TripLeg(
                context: DriveContext(
                    commuteID: nil, direction: nil, tripID: trip,
                    leg: TripLegInfo(tripName: "Trip", legIndex: index, totalLegs: 2),
                    destinationName: "Stop \(index)", destination: DriveTestRoad.point(east: 1_000),
                    origin: nil, preferences: nil
                ),
                address: nil, savedPlan: DriveTestRoad.savedPlan(lengthMeters: 1_000),
                preferences: RoutePreferences(avoidsTolls: false, avoidsHighways: false), isContinuous: true
            )
        }
        h.store.legs = [leg(1), leg(2)]
        h.session.carConnected()
        _ = await h.session.start(.trip(id: trip))
        h.drive(from: 0, to: 700)
        h.stand(at: 705, seconds: 5, every: 1)
        h.session.carDisconnected()
        h.isPhoneLocked = true
        h.stand(at: 705, seconds: 75)
        #expect(h.store.legIndex == 1)
        await h.session.autoAdvanceTask?.value
        #expect(h.session.isAtTripStop)
        #expect(h.session.drive?.context.destinationName == "Stop 2")
        #expect(h.guidanceSpeech.texts.filter { $0.contains("arrived") }.isEmpty)

        h.stand(at: 705, seconds: 3_600, every: 60)
        #expect(h.session.isAtTripStop)
        h.stand(at: 705, seconds: 3 * 3_600, every: 60)
        #expect(h.session.phase == .idle)
        #expect(h.store.pausedTrips == 1)
    }
}

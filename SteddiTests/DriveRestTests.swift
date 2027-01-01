import Testing
import Foundation
import CoreLocation
@testable import Steddi

@MainActor
@Suite("A breakdown, and Apple Maps opened from Emergency")
struct DriveRestTests {

    private func driving(to east: Double = 650) async -> DriveHarness {
        let h = DriveHarness()
        h.useSavedCommute(lengthMeters: 10_000)
        _ = await h.session.start(.commute(id: nil, direction: .originToDestination))
        h.drive(from: 0, to: east)
        return h
    }

    private func standStill(_ h: DriveHarness, at east: Double = 650, seconds: Int) {
        for _ in 0..<seconds {
            h.clock.advance(1)
            h.session.ingest(DriveTestRoad.fix(east: east, speed: 0, at: h.clock.now))
            h.session.housekeep()
        }
    }

    @Test("On battery, a car that stands for 15 minutes lets the screen go dark, and the drive goes on")
    func restsOnBattery() async {
        let h = await driving()
        h.isCharging = false
        standStill(h, seconds: 14 * 60)
        #expect(!h.location.isEased)
        standStill(h, seconds: 70)
        #expect(h.location.isEased)
        #expect(h.location.navigationMode)
        #expect(h.screenAwake == [true, false])
        #expect(h.session.phase == .active)

        h.drive(from: 663, to: 690)
        #expect(!h.location.isEased)
        #expect(h.screenAwake == [true, false, true])
    }

    @Test("Plugged in, or with Emergency open, nothing eases off")
    func staysAwake() async {
        let plugged = await driving()
        standStill(plugged, seconds: 20 * 60)
        #expect(!plugged.location.isEased)

        let asking = await driving()
        asking.isCharging = false
        asking.emergencyIsOpen = true
        standStill(asking, seconds: 20 * 60)
        #expect(!asking.location.isEased)
        asking.emergencyIsOpen = false
        standStill(asking, seconds: 2)
        #expect(asking.location.isEased)
    }

    @Test("After Emergency was opened at this stop, three minutes are enough")
    func restsSoonerAfterEmergency() async {
        let h = await driving()
        h.isCharging = false
        h.emergencyIsOpen = true
        standStill(h, seconds: 20)
        h.emergencyIsOpen = false
        standStill(h, seconds: 120)
        #expect(!h.location.isEased)
        standStill(h, seconds: 60)
        #expect(h.location.isEased)
    }

    @Test("One stray position is not movement, two in a row are, and no position at all is not standing")
    func strayPositions() {
        let start = Date(timeIntervalSince1970: 1_780_000_000)
        func rests(strays: Int, lastSeenAgo: TimeInterval = 1) -> Bool {
            var rest = DriveRest()
            rest.note(DriveTestRoad.fix(east: 0, speed: 0, at: start))
            for index in 0..<strays {
                rest.note(DriveTestRoad.fix(east: 90, speed: 0, at: start.addingTimeInterval(600 + Double(index))))
            }
            let now = start.addingTimeInterval(901)
            rest.update(
                now: now, lastFixSeenAt: now.addingTimeInterval(-lastSeenAgo), isCharging: false, emergencyIsOpen: false
            )
            return rest.isResting
        }
        #expect(rests(strays: 1))
        #expect(!rests(strays: 2))
        #expect(!rests(strays: 0, lastSeenAgo: 90))
    }

    @Test("The voice is quiet while Apple Maps is open, until the driver is back")
    func quietUntilBack() async {
        let h = await driving()
        h.session.endHush()
        #expect(!h.isHushed)
        h.session.hushForMaps()
        #expect(h.isHushed)
        h.drive(from: 663, to: 1_500)
        #expect(h.isHushed)
        h.session.endHush()
        #expect(!h.isHushed)
    }

    @Test("Still on the planned route a mile later, the voice comes back by itself")
    func quietForAMile() async {
        let h = await driving()
        h.session.hushForMaps()
        h.drive(from: 663, to: 2_150)
        #expect(h.isHushed)
        h.drive(from: 2_163, to: 2_400)
        #expect(!h.isHushed)
    }

    @Test("A drive that ends does not leave the next one without a voice")
    func endLiftsTheQuiet() async {
        let h = await driving()
        h.session.hushForMaps()
        h.session.end(.userEnded)
        #expect(!h.isHushed)
    }
}

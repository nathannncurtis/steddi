import CoreLocation
import Foundation
import Testing
@testable import Steddi

@Suite("At a stop of a trip")
struct TripStopWatchTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let notice = TripArrivalNotice(id: UUID(), arrivedStopName: "Lunch", nextStopName: "Lake", tripCompleted: false)

    private func watch(speed: Double, arrivedAt east: Double = 0) -> TripStopWatch {
        TripStopWatch(
            place: DriveTestRoad.point(east: 0), position: DriveTestRoad.point(east: east), notice: notice,
            speed: speed, now: start
        )
    }

    private func move(_ watch: inout TripStopWatch, from: Double, to: Double, speed: Double, after: Double = 1) {
        var east = from, time = start.addingTimeInterval(after)
        while from <= to ? east <= to : east >= to {
            watch.note(DriveTestRoad.fix(east: east, speed: speed, at: time), lastRolledAt: speed >= 2.5 ? time : nil)
            east += from <= to ? speed : -speed
            time += 1
        }
    }

    @Test("Above 25 mph the stop is behind the car at once")
    func passed() {
        let fast = watch(speed: 12), slow = watch(speed: 11)
        #expect(fast.hasLeft)
        #expect(!slow.hasLeft)
    }

    @Test("Looking for a space at 10 mph is not leaving, and going back to the road is")
    func leaving() {
        var stop = watch(speed: 9)
        move(&stop, from: 0, to: 60, speed: 4.5)
        #expect(!stop.hasLeft)
        move(&stop, from: 60, to: 90, speed: 9, after: 20)
        #expect(stop.hasLeft)
    }

    @Test("A car that never slows leaves 500 feet later")
    func rollsPast() {
        var stop = watch(speed: 9)
        move(&stop, from: 0, to: 150, speed: 9)
        #expect(!stop.hasLeft)
        move(&stop, from: 153, to: 172, speed: 9, after: 20)
        #expect(stop.hasLeft)
    }

    @Test("Walking away from the car does not leave the stop")
    func onFoot() {
        var stop = watch(speed: 3)
        move(&stop, from: 0, to: 400, speed: 1.4, after: 120)
        #expect(!stop.hasLeft)
    }

    @Test("Counted at a light one street short, the stop is still ahead")
    func lightBeforeTheStop() {
        var stop = watch(speed: 0, arrivedAt: -220)
        move(&stop, from: -220, to: -2, speed: 10)
        #expect(!stop.hasLeft)
    }

    @Test("The rest is counted from the last time the car rolled")
    func resting() {
        var stop = watch(speed: 3)
        #expect(stop.restingSeconds(at: start.addingTimeInterval(100)) == 100)
        stop.note(DriveTestRoad.fix(east: 10, speed: 3, at: start.addingTimeInterval(90)), lastRolledAt: start.addingTimeInterval(90))
        #expect(stop.restingSeconds(at: start.addingTimeInterval(100)) == 10)
    }
}

@Suite("Between two stops of a trip")
@MainActor
struct TripStopSessionTests {
    private func leg(_ index: Int, trip: UUID, meters: Double, continuous: Bool, saved: Bool) -> TripLeg {
        TripLeg(
            context: DriveContext(
                commuteID: nil, direction: nil, tripID: trip,
                leg: TripLegInfo(tripName: "Coast", legIndex: index, totalLegs: 2),
                destinationName: "Stop \(index)", destination: DriveTestRoad.point(east: meters),
                origin: nil, preferences: nil
            ),
            address: nil,
            savedPlan: saved ? DriveTestRoad.savedPlan(lengthMeters: meters) : nil,
            preferences: RoutePreferences(avoidsTolls: true, avoidsHighways: false),
            isContinuous: continuous
        )
    }

    private func started(continuous: Bool = true, secondSaved: Bool = true) async -> DriveHarness {
        let h = DriveHarness()
        let trip = UUID()
        h.store.legs = [
            leg(1, trip: trip, meters: 1_000, continuous: continuous, saved: true),
            leg(2, trip: trip, meters: 9_000, continuous: continuous, saved: secondSaved),
        ]
        h.placeFreshFix()
        _ = await h.session.start(.trip(id: trip))
        return h
    }

    private func atStop() async -> DriveHarness {
        let h = await started()
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        h.stand(at: 996, seconds: 12, every: 1)
        await h.session.autoAdvanceTask?.value
        return h
    }

    @Test("At lunch the next turn is shown and nothing is said; the screen may sleep after three minutes")
    func lunch() async {
        let h = await atStop()
        #expect(h.session.isAtTripStop)
        #expect(h.session.drive?.context.destinationName == "Stop 2")
        #expect(h.session.tripArrival?.arrivedStopName == "Stop 1")
        #expect(h.archive.load() == nil)
        let said = h.guidanceSpeech.texts.count
        h.stand(at: 996, seconds: 100)
        #expect(!h.location.isEased)
        h.stand(at: 996, seconds: 100)
        #expect(h.location.isEased)
        #expect(h.location.navigationMode)
        #expect(h.screenAwake.last == false)
        h.drive(from: 1_000, to: 1_040, speed: 4)
        #expect(!h.location.isEased)
        #expect(h.screenAwake.last == true)
        #expect(h.session.isAtTripStop)
        #expect(h.guidanceSpeech.texts.count == said)

        h.drive(from: 1_050, to: 1_110)
        #expect(!h.session.isAtTripStop)
        #expect(h.session.phase == .active)
        #expect(h.session.tripArrival == nil)
        #expect(h.guidanceSpeech.texts.count > said)
        #expect(h.archive.load() != nil)
    }

    @Test("Closed at a stop with the car connected, the trip is paused there")
    func closedAtTheStop() async {
        let h = await atStop()
        h.session.carConnected()
        h.session.appWasClosed(.now)
        #expect(h.session.phase == .idle)
        #expect(h.store.pausedTrips == 1)
        #expect(h.archive.load() == nil)
    }

    @Test("After four hours the trip pauses")
    func overnight() async {
        let h = await atStop()
        h.stand(at: 996, seconds: 4 * 3_600 - 120, every: 60)
        #expect(h.session.isAtTripStop)
        h.stand(at: 996, seconds: 180, every: 60)
        #expect(h.session.phase == .idle)
        #expect(h.store.pausedTrips == 1)
        #expect(!h.location.navigationMode)
    }

    @Test("Passed at speed, the next leg takes over at once and speaks; standing near the stop brings it back")
    func passedAtSpeed() async {
        let h = await started()
        h.drive(from: 0, to: 1_001)
        #expect(h.session.phase == .betweenLegs)
        #expect(h.session.drive?.context.destinationName == "Stop 1")
        await h.session.autoAdvanceTask?.value
        #expect(h.session.drive?.context.destinationName == "Stop 2")
        #expect(!h.session.isAtTripStop)

        h.drive(from: 1_014, to: 1_060)
        h.stand(at: 1_062, seconds: 30)
        #expect(!h.session.isAtTripStop)
        h.stand(at: 1_062, seconds: 40)
        #expect(h.session.isAtTripStop)
    }

    @Test("The leg after this one is looked up at the start, with the trip's own road choices, and used without a signal")
    func keptForNoSignal() async throws {
        let h = await started(secondSaved: false)
        h.drive(from: 0, to: 130)
        await h.session.nextLegTask?.value
        #expect(h.fetcher.calls.count == 1)
        #expect(h.fetcher.calls.first?.preferences.avoidsTolls == true)
        #expect(h.session.nextLeg != nil)
        h.fetcher.fails = true
        h.drive(from: 143, to: 950)
        h.arrive(lengthMeters: 1_000)
        h.stand(at: 996, seconds: 12, every: 1)
        h.placeFreshFix(east: 996)
        await h.session.autoAdvanceTask?.value
        #expect(h.session.drive?.context.destinationName == "Stop 2")
        #expect(!h.session.lacksLiveTraffic)
    }

    @Test("A route kept for longer is driven when Apple does not answer, and says it has no live traffic", arguments: [
        (1_200.0, true), (13 * 3_600.0, false),
    ])
    func olderKeptRoute(seconds: Double, isUsed: Bool) async {
        let h = await started(continuous: false, secondSaved: false)
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        h.stand(at: 996, seconds: 12, every: 1)
        #expect(h.session.awaitingNextLeg)
        await h.session.nextLegTask?.value
        #expect(h.session.nextLeg?.isNearStop == true)
        h.fetcher.fails = true
        h.clock.advance(seconds)
        h.placeFreshFix(east: 996)
        await h.session.advanceLeg()
        #expect((h.session.drive != nil) == isUsed)
        #expect(h.session.lacksLiveTraffic == isUsed)
        #expect(h.spoken.contains("No live traffic.") == isUsed)
    }

    @Test("The route is looked up while the driver reads the question, and not again right after")
    func readyBehindTheQuestion() async {
        let h = await started(continuous: false, secondSaved: false)
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        h.stand(at: 996, seconds: 12, every: 1)
        await h.session.nextLegTask?.value
        let asked = h.fetcher.calls.count
        h.placeFreshFix(east: 996)
        await h.session.advanceLeg()
        #expect(h.session.drive?.context.destinationName == "Stop 2")
        #expect(h.fetcher.calls.count == asked)
        #expect(!h.session.isAtTripStop)
    }

    @Test("A kept route is not used once the stop or the road choices changed")
    func changed() {
        let to = DriveTestRoad.point(east: 9_000), from = DriveTestRoad.point(east: 1_000)
        let preferences = RoutePreferences(avoidsTolls: true, avoidsHighways: false)
        let now = Date()
        let kept = KeptLeg(
            from: from, to: to, preferences: preferences,
            choice: .init(routes: [DriveTestRoad.fetched(from: from, to: to)]), fetchedAt: now, isNearStop: true
        )
        #expect(kept.leads(to: to, with: preferences))
        #expect(!kept.leads(to: DriveTestRoad.point(east: 9_100), with: preferences))
        #expect(!kept.leads(to: to, with: RoutePreferences(avoidsTolls: false, avoidsHighways: false)))
        #expect(kept.isUsable(from: DriveTestRoad.point(east: 1_240), at: now))
        #expect(!kept.isUsable(from: DriveTestRoad.point(east: 1_250), at: now))
        #expect(!kept.isFresh(from: DriveTestRoad.point(east: 1_160), at: now))
        #expect(!kept.isFresh(from: from, at: now.addingTimeInterval(601)))
    }
}

import CoreLocation
import Foundation
import Testing
@testable import Steddi

@Suite("When a faster route may be offered")
struct RouteOfferGateTests {

    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private typealias Moment = RouteOfferGate.Moment

    @Test("The question waits for the turn and three seconds more")
    func waitsForTheTurn() {
        var gate = RouteOfferGate()
        func update(_ moment: Moment, isShown: Bool, after seconds: Double = 0) -> RouteOfferGate.Verdict {
            gate.update(moment, isShown: isShown, now: start.addingTimeInterval(seconds))
        }
        #expect(update(Moment(secondsToTurn: 14), isShown: false) == .hide)
        let passed = Moment(secondsToTurn: 200)
        #expect(update(passed, isShown: false, after: 2) == .hide)
        #expect(update(passed, isShown: false, after: 3) == .show)
        #expect(update(Moment(secondsToTurn: 15), isShown: true, after: 4) == .show)
    }

    @Test("A camera card takes the question off the screen")
    func yieldsToCameras() {
        var gate = RouteOfferGate()
        func update(_ moment: Moment, isShown: Bool, after seconds: Double = 0) -> RouteOfferGate.Verdict {
            gate.update(moment, isShown: isShown, now: start.addingTimeInterval(seconds))
        }
        #expect(update(Moment(), isShown: false) == .show)
        #expect(update(Moment(hasCameraCard: true), isShown: true) == .hide)
    }

    @Test("Under 25 seconds to the split it does not ask, and a card that is up leaves at 15")
    func leavesBeforeTheSplit() {
        var gate = RouteOfferGate()
        func update(_ moment: Moment, isShown: Bool, after seconds: Double = 0) -> RouteOfferGate.Verdict {
            gate.update(moment, isShown: isShown, now: start.addingTimeInterval(seconds))
        }
        #expect(update(Moment(secondsToSplit: 24), isShown: false) == .drop)
        #expect(update(Moment(secondsToSplit: 24), isShown: true) == .show)
        #expect(update(Moment(secondsToSplit: 15), isShown: true) == .drop)
        #expect(update(Moment(secondsToSplit: 25), isShown: false) == .show)
    }

    @Test("An offer that finds no room within a minute is dropped")
    func dropsAfterAMinute() {
        var gate = RouteOfferGate()
        func update(_ moment: Moment, isShown: Bool, after seconds: Double = 0) -> RouteOfferGate.Verdict {
            gate.update(moment, isShown: isShown, now: start.addingTimeInterval(seconds))
        }
        let hidden = Moment(isInView: false)
        #expect(update(hidden, isShown: false) == .hide)
        #expect(update(hidden, isShown: false, after: 59) == .hide)
        #expect(update(hidden, isShown: false, after: 60) == .drop)
    }

    @Test("Off the route there is nothing to ask")
    func offRoute() {
        var gate = RouteOfferGate()
        func update(_ moment: Moment, isShown: Bool, after seconds: Double = 0) -> RouteOfferGate.Verdict {
            gate.update(moment, isShown: isShown, now: start.addingTimeInterval(seconds))
        }
        #expect(update(Moment(isOffRoute: true), isShown: true) == .drop)
    }

    /// Leaves the straight road at 2 km, runs 300 m north of it and comes back.
    static let detour: [CLLocationCoordinate2D] =
        stride(from: 0.0, through: 2_000, by: 100).map { DriveTestRoad.point(east: $0) }
        + stride(from: 2_000.0, through: 6_000, by: 100).map { DriveTestRoad.point(east: $0, north: 300) }
        + stride(from: 6_000.0, through: 10_000, by: 100).map { DriveTestRoad.point(east: $0) }

    @Test("The split is where the other road turns away, and past it there is none")
    func splitPosition() throws {
        let road = DriveTestRoad.line(lengthMeters: 10_000)
        let split = try #require(RouteOfferGate.splitAlong(of: road, from: Self.detour, after: 500))
        #expect(abs(split - 2_000) <= 40)
        #expect(RouteOfferGate.splitAlong(of: road, from: Self.detour, after: 3_000) == nil)
        #expect(RouteOfferGate.splitAlong(of: road, from: road, after: 500) == nil)
    }
}

@Suite("Roads turned down day after day")
struct RouteStaysTests {

    private let day = Date(timeIntervalSince1970: 1_800_000_000)
    private let faster = UUID()
    private let commute = UUID()

    private func emptyStays() throws -> RouteStays {
        RouteStays(defaults: try #require(UserDefaults(suiteName: "stays-\(UUID().uuidString)")))
    }

    private func ordered(_ order: [UUID]) -> RouteStays.Way {
        RouteStays.Way(commuteID: commute, direction: .originToDestination, order: order)
    }

    @Test("After Stay on three days the usual saving no longer asks, five minutes more does")
    func quietAfterThreeDays() throws {
        let stays = try emptyStays()
        let way = ordered([UUID(), faster])
        for index in 0..<3 {
            #expect(stays.quieted(on: way, now: day).isEmpty)
            let now = day.addingTimeInterval(Double(index) * 86_400)
            stays.noteStay(on: faster, way: way, savingsSeconds: index == 1 ? 480 : 360, now: now)
            stays.noteStay(on: faster, way: way, savingsSeconds: 300, now: now)
        }
        let after = day.addingTimeInterval(3 * 86_400)
        #expect(stays.quieted(on: way, now: after) == [faster: 480 + 300])
        let later = day.addingTimeInterval(40 * 86_400)
        #expect(stays.quieted(on: way, now: later).isEmpty)
    }

    @Test("It starts over when the driver takes the road or changes the order of the routes")
    func startsOver() throws {
        let stays = try emptyStays()
        let usual = UUID()
        let way = ordered([usual, faster])
        for index in 0..<3 {
            stays.noteStay(
                on: faster, way: way, savingsSeconds: 360, now: day.addingTimeInterval(Double(index) * 86_400)
            )
        }
        let now = day.addingTimeInterval(3 * 86_400)
        #expect(stays.quieted(on: ordered([usual, UUID(), faster]), now: now).count == 1)
        #expect(stays.quieted(on: ordered([faster, usual]), now: now).isEmpty)
        stays.forget(faster, way: way)
        #expect(stays.quieted(on: way, now: now).isEmpty)
    }
}

/// The engine's line is straight for 10 km with a turn every 2 km, so the next turn is at 2 km.
@Suite("Faster route on the drive")
@MainActor
struct FasterRouteDriveTests {

    private let faster = UUID()

    private func started() async -> DriveHarness {
        let h = DriveHarness()
        h.useSavedCommute()
        _ = await h.session.start(.commute(id: nil, direction: .originToDestination))
        return h
    }

    private func suggestion(
        minutes: Double = 9, splitAlong: Double? = nil, h: DriveHarness
    ) -> NavigationStateManager.RerouteSuggestionSnapshot {
        NavigationStateManager.RerouteSuggestionSnapshot(
            routeID: faster, routeName: "Canyon Road", savingsMinutes: minutes, savingsPercentage: 0.4,
            live: NavigationStateManager.RerouteSuggestionSnapshot.LiveTimes(
                offered: 600, current: 600 + minutes * 60, measuredAt: h.clock.now
            ),
            splitAlong: splitAlong
        )
    }

    private func saveDetour(_ h: DriveHarness) {
        h.store.savedPlans[faster] = RoutePlan(
            kind: .saved(routeID: faster), polyline: RouteOfferGateTests.detour,
            steps: [
                NavStep(
                    instruction: "Turn left onto Canyon Road", distance: 2_000,
                    coordinate: DriveTestRoad.point(east: 2_000), maneuverSymbol: "arrow.turn.up.left"
                )
            ],
            expectedTravelTime: 1_500, mkRoute: nil
        )
    }

    @Test("A road offered for the first time buzzes once and is named once, without cutting anything off")
    func firstOfferIsSpoken() async {
        let h = await started()
        h.drive(from: 0, to: 260)
        h.mirror.offer(suggestion(h: h))
        #expect(h.mirror.rerouteSuggestion != nil)
        #expect(h.haptics == [.rerouteSuggestion])
        let line = h.guidanceSpeech.prompts.last
        #expect(line?.text == "Canyon Road is 9 minutes faster")
        #expect(line?.priority.isAlert == true)

        h.mirror.expireRerouteSuggestion()
        h.mirror.offer(suggestion(h: h))
        #expect(h.mirror.rerouteSuggestion != nil)
        #expect(h.haptics.count == 1)
        #expect(h.guidanceSpeech.texts.filter { $0.contains("faster") }.count == 1)
    }

    @Test("Close to a turn the offer waits, and it comes up after the turn")
    func offerWaitsForTheTurn() async {
        let h = await started()
        h.drive(from: 0, to: 1_900)
        h.mirror.offer(suggestion(h: h))
        #expect(h.mirror.rerouteSuggestion == nil)
        #expect(h.haptics.isEmpty)
        h.drive(from: 1_913, to: 2_100)
        #expect(h.mirror.rerouteSuggestion?.routeID == faster)
    }

    @Test("Only time on the screen counts toward the thirty seconds")
    func hiddenTimeDoesNotCount() async throws {
        let h = await started()
        h.drive(from: 0, to: 260)
        h.mirror.offer(suggestion(h: h))
        h.clock.advance(10)
        h.mirror.isOfferInView = { false }
        h.mirror.tendOffer()
        #expect(h.mirror.rerouteSuggestion == nil)
        h.clock.advance(20)
        h.mirror.isOfferInView = { true }
        h.mirror.tendOffer()
        let ends = try #require(h.mirror.suggestionExpiresAt)
        #expect(abs(ends.timeIntervalSince(h.clock.now) - 20) < 0.01)
    }

    @Test("Leaving the route takes the card away, and that is no answer")
    func offRouteClosesTheCard() async {
        let h = await started()
        h.drive(from: 0, to: 260)
        h.mirror.offer(suggestion(h: h))
        h.drive(from: 273, to: 400, north: 120)
        #expect(h.engine.isOffRoute)
        #expect(h.mirror.rerouteSuggestion == nil)
        #expect(!h.mirror.isRerouteSuppressed(routeID: faster, savingsSeconds: 540))
    }

    @Test("A card left standing twice, untouched, counts as Stay; a touched one does not")
    func twoUnansweredOffers() async {
        let h = await started()
        h.drive(from: 0, to: 260)
        h.mirror.offer(suggestion(h: h))
        h.mirror.expireRerouteSuggestion()
        h.mirror.offer(suggestion(h: h))
        h.mirror.offerTouched(true)
        h.mirror.offerTouched(false)
        h.mirror.expireRerouteSuggestion()
        #expect(!h.mirror.isRerouteSuppressed(routeID: faster, savingsSeconds: 540))
        h.mirror.offer(suggestion(h: h))
        h.mirror.expireRerouteSuggestion()
        #expect(h.mirror.isRerouteSuppressed(routeID: faster, savingsSeconds: 540))
        #expect(!h.mirror.isRerouteSuppressed(routeID: faster, savingsSeconds: 660))
    }

    @Test("A Stay on one road outlives a switch to another")
    func stayOutlivesASwitch() async {
        let h = await started()
        h.drive(from: 0, to: 260)
        h.mirror.offer(suggestion(h: h))
        h.mirror.dismissRerouteSuggestion()
        let other = UUID()
        h.store.savedPlans[other] = DriveTestRoad.savedPlan(routeID: other)
        #expect(h.session.switchRoute(to: other))
        #expect(h.mirror.isRerouteSuppressed(routeID: faster, savingsSeconds: 540))
    }

    @Test("Before the split a switch takes effect at once, from where the car is, on the live time")
    func switchesFromTheCar() async {
        let h = await started()
        saveDetour(h)
        h.drive(from: 0, to: 1_014)
        h.mirror.offer(suggestion(h: h))
        h.clock.advance(5)
        #expect(h.session.switchRoute(to: faster))
        #expect(h.session.drive?.plan.savedRouteID == faster)
        #expect(h.mirror.rerouteSuggestion == nil)
        #expect(h.fetcher.calls.isEmpty)
        #expect(abs(h.engine.stepDistanceRaw - 986) < 20)
        #expect(abs((h.engine.navPose?.distanceAlongRoute ?? 0) - 1_014) < 20)
        #expect(abs(h.engine.etaSeconds - 595) < 1)
        #expect(h.guidanceSpeech.texts.contains("Switching to Canyon Road."))
        #expect(!h.guidanceSpeech.texts.contains { $0.contains("Rerouting") })
    }

    @Test("Past the split the old directions go on until the way over is known")
    func switchesPastTheSplit() async {
        let h = await started()
        saveDetour(h)
        h.drive(from: 0, to: 2_509)
        h.mirror.rerouteSuggestion = suggestion(h: h)
        #expect(h.session.switchRoute(to: faster))
        #expect(h.mirror.switchingRouteID == faster)
        #expect(h.mirror.rerouteSuggestion != nil)
        #expect(h.session.drive?.plan.polyline.count == 101)
        #expect(h.session.guidance == .onRoute)

        await h.session.switchTask?.value
        #expect(h.mirror.switchingRouteID == nil)
        #expect(h.mirror.rerouteSuggestion == nil)
        #expect(h.session.drive?.plan.savedRouteID == faster)
        #expect(h.engine.steps.contains { $0.instruction == "Turn right onto Detour Road" })
        #expect(h.guidanceSpeech.texts.contains("Switching to Canyon Road."))
        #expect(!h.guidanceSpeech.texts.contains { $0.contains("Rerouting") || $0.contains("Off route") })
    }

    @Test("Leaving the old road while the way over is looked up starts no search of its own and does not buzz")
    func leavesWhileSwitching() async {
        let h = await started()
        saveDetour(h)
        h.drive(from: 0, to: 2_509)
        h.mirror.rerouteSuggestion = suggestion(h: h)
        h.fetcher.delay = .seconds(5)
        #expect(h.session.switchRoute(to: faster))
        h.drive(from: 2_522, to: 2_652, north: 150)
        #expect(h.engine.isOffRoute)
        #expect(h.mirror.switchingRouteID == faster)
        #expect(h.session.recoveryTask == nil)
        #expect(h.haptics.isEmpty)
        h.session.end(.userEnded)
    }

    @Test("With no way over in time, or none that still saves enough, the driver stays and is told", arguments: [true, false])
    func staysWithoutAWayOver(isLate: Bool) async {
        let h = await started()
        saveDetour(h)
        h.drive(from: 0, to: 2_509)
        h.mirror.rerouteSuggestion = suggestion(h: h)
        if isLate {
            h.session.switchLookupSeconds = 0.05
            h.fetcher.delay = .milliseconds(400)
        } else {
            h.fetcher.respond = { [DriveTestRoad.fetched(from: $0, to: $1, seconds: 2_000)] }
        }
        #expect(h.session.switchRoute(to: faster))
        await h.session.switchTask?.value
        #expect(h.mirror.switchingRouteID == nil)
        #expect(h.mirror.rerouteSuggestion == nil)
        #expect(h.session.drive?.plan.polyline.count == 101)
        #expect(h.guidanceSpeech.texts.last == "Staying on this route.")
        #expect(!h.mirror.isRerouteSuppressed(routeID: faster, savingsSeconds: 540))
    }

    @Test("The card says when it closes in the singular too")
    func closingWords() {
        #expect(RerouteCardView.closing(in: 1) == "Closes in 1 second. Your route stays the same.")
        #expect(RerouteCardView.closing(in: 12) == "Closes in 12 seconds. Your route stays the same.")
    }
}

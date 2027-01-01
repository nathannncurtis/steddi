import Testing
import Foundation
import CarPlay
import CoreLocation
@testable import Steddi

@MainActor
private final class RecordingSurface: CarPlaySurface {
    private(set) var log: [String] = []
    private(set) var maneuvers: [CarPlayManeuver] = []
    private(set) var maneuverMeters: Double?
    private(set) var tripMeters: Double?
    private(set) var speed: CarPlaySpeed?
    private(set) var pauses: [CarPlayPause] = []
    private(set) var alert: CarPlayAlert?
    private(set) var limit: String?

    func count(_ entry: String) -> Int { log.filter { $0 == entry }.count }
    func clearLog() { log = [] }

    func beginTrip(to name: String, destination: CLLocationCoordinate2D?, route: [CLLocationCoordinate2D]) {
        log.append("begin:\(name)")
    }
    func setManeuvers(_ maneuvers: [CarPlayManeuver]) {
        self.maneuvers = maneuvers
        log.append("maneuvers")
    }
    func updateManeuver(id: Int, _ estimate: CarPlayEstimate) {
        maneuverMeters = estimate.meters
        log.append("turn")
    }
    func updateTrip(_ estimate: CarPlayEstimate, speed: CarPlaySpeed?) {
        tripMeters = estimate.meters
        self.speed = speed
        log.append("trip")
    }
    func pause(_ reason: CarPlayPause) {
        pauses.append(reason)
        log.append("pause")
    }
    func resume(
        _ maneuvers: [CarPlayManeuver], maneuver: CarPlayEstimate, trip: CarPlayEstimate, speed: CarPlaySpeed?
    ) {
        self.maneuvers = maneuvers
        log.append("resume")
    }
    func finishTrip() { log.append("finish") }
    func cancelTrip() { log.append("cancel") }
    func showIdle() { log.append("idle") }
    func present(_ alert: CarPlayAlert) {
        self.alert = alert
        log.append("alert")
    }
    func updateAlert(_ alert: CarPlayAlert) {
        self.alert = alert
        log.append("alertText")
    }
    func dismissAlert() {
        alert = nil
        log.append("dismiss")
    }
    func showSpeedLimit(_ text: String?) { limit = text }
    func showFinding(_ isFinding: Bool) { log.append(isFinding ? "finding" : "found") }
    func showPhonePreview(_ open: OpenPreview) { log.append("preview:\(open.selectedIndex)") }
    func closePhonePreview(_ id: UUID) { log.append("closePreview") }
}

@MainActor
@Suite("CarPlay follows the drive session")
struct CarPlayDriveCoordinatorTests {

    private let surface = RecordingSurface()

    private func started(lengthMeters: Double = 10_000) async -> DriveHarness {
        let h = DriveHarness()
        h.useSavedCommute(lengthMeters: lengthMeters)
        _ = await h.session.start(.commute(id: nil, direction: .originToDestination))
        return h
    }

    private func coordinator(
        _ h: DriveHarness, locationProblem: @escaping () -> LocationProblem? = { nil }
    ) -> CarPlayDriveCoordinator {
        let clock = h.clock
        return CarPlayDriveCoordinator(
            session: h.session, mirror: h.mirror, surface: surface, locationProblem: locationProblem,
            unit: { .miles }, now: { clock.now }, sleep: { _ in }
        )
    }

    @Test("The arrival card gets the engine's speed, also when the car was connected before the drive")
    func speedOnTheCard() async throws {
        let h = DriveHarness()
        h.useSavedCommute(lengthMeters: 10_000)
        let car = coordinator(h)
        car.start()
        _ = await h.session.start(.commute(id: nil, direction: .originToDestination))
        h.drive(from: 0, to: 500)
        car.refresh()
        #expect(h.engine.currentSpeedMph > 0)
        #expect(surface.speed?.text == MeasurementUnit.miles.formatSpeed(mph: h.engine.currentSpeedMph))

        h.engine.currentSpeedMph = 41
        car.refresh()
        #expect(surface.speed?.text == MeasurementUnit.miles.formatSpeed(mph: 41))
    }

    // MARK: - Connecting

    @Test("Plugged in mid-drive: the turn ahead and the distance to it show at once")
    func connectMidDrive() async throws {
        let h = await started()
        h.drive(from: 0, to: 500)
        let car = coordinator(h)
        car.start()

        #expect(surface.count("begin:Work") == 1)
        #expect(surface.maneuvers == CarPlayGuidance.maneuvers(from: h.engine))
        #expect(surface.maneuvers.first?.instructions.first == h.engine.instruction)
        let along = try #require(h.engine.currentManeuver?.along)
        let pose = try #require(h.engine.navPose?.distanceAlongRoute)
        #expect(surface.maneuverMeters == along - pose)
        #expect(surface.tripMeters == h.engine.distanceRemainingMeters)
    }

    @Test("Unplugged mid-drive: the drive keeps running, and plugging back in picks it up")
    func disconnectKeepsTheDrive() async {
        let h = await started()
        h.drive(from: 0, to: 260)
        let first = coordinator(h)
        first.start()
        first.stop()

        #expect(h.session.phase == .active)
        #expect(surface.log.last == "cancel")
        surface.clearLog()
        h.drive(from: 273, to: 520)
        first.refresh()
        #expect(surface.log.isEmpty)

        let second = coordinator(h)
        second.start()
        #expect(surface.count("begin:Work") == 1)
        #expect(h.session.phase == .active)
    }

    @Test("A drive started on the phone reaches the car without polling")
    func observesTheSession() async {
        let h = DriveHarness()
        h.useSavedCommute()
        let car = coordinator(h)
        car.start()
        #expect(surface.log == ["idle"])

        _ = await h.session.start(.commute(id: nil, direction: .originToDestination))
        for _ in 0..<50 where surface.count("begin:Work") == 0 { await Task.yield() }
        #expect(surface.count("begin:Work") == 1)
        withExtendedLifetime(car) {}
    }

    @Test("Parked: nothing is resent while nothing the driver reads has changed")
    func unchangedEstimatesAreNotResent() async {
        let h = await started()
        h.drive(from: 0, to: 260)
        let car = coordinator(h)
        car.start()
        surface.clearLog()
        car.refresh()
        #expect(surface.log.isEmpty)
    }

    // MARK: - Starting from the car

    /// No saved route, and a route service that takes a while.
    private func slowRoutes() -> DriveHarness {
        let h = DriveHarness()
        h.placeFreshFix()
        h.fetcher.delay = .milliseconds(200)
        return h
    }

    private func place(_ name: String) -> DriveStartRequest {
        .place(name: name, coordinate: DriveTestRoad.point(east: 8_000), address: nil)
    }

    @Test("A second press replaces the first: only the last place starts, and each row stops spinning once")
    func lastPressWins() async {
        let h = slowRoutes()
        let start = CarPlayStart(session: h.session)
        var stopped: [String] = [], outcomes: [String] = []
        let first = start.begin(
            place("Library"), preview: .never, stopped: { stopped.append("Library") },
            finished: { _ in outcomes.append("Library") }
        )
        while h.session.phase != .routing { await Task.yield() }
        let second = start.begin(
            place("Museum"), preview: .never, stopped: { stopped.append("Museum") },
            finished: { _ in outcomes.append("Museum") }
        )
        #expect(stopped == ["Library"])
        await first.value
        await second.value
        #expect(h.session.drive?.context.destinationName == "Museum")
        #expect(stopped == ["Library", "Museum"])
        #expect(outcomes == ["Museum"])
    }

    @Test("Called off while the route is being found: no drive starts and nothing is reported")
    func cancelledStart() async {
        let h = slowRoutes()
        let start = CarPlayStart(session: h.session)
        var stops = 0, outcomes = 0
        let task = start.begin(
            place("Library"), preview: .never, stopped: { stops += 1 }, finished: { _ in outcomes += 1 }
        )
        while h.session.phase != .routing { await Task.yield() }
        start.cancel()
        await task.value
        #expect(h.session.phase == .idle)
        #expect(h.session.drive == nil)
        #expect(h.session.failedStart == nil)
        #expect(stops == 1)
        #expect(outcomes == 0)
    }

    @Test("Calling off a start leaves a running drive alone")
    func cancelWhileDriving() async {
        let h = await started()
        h.session.cancelStart()
        #expect(h.session.phase == .active)
    }

    @Test("While a route is being found the car says so, and the split screen does too")
    func finding() async {
        let h = slowRoutes()
        let car = coordinator(h)
        car.start()
        let start = CarPlayStart(session: h.session)
        let task = start.begin(place("Library"), preview: .never, finished: { _ in })
        while h.session.phase != .routing { await Task.yield() }
        car.refresh()
        await car.findingTask?.value
        #expect(surface.log.last == "finding")
        #expect(CarPlayDashboardDelegate.buttons(for: h.session, accent: "sage", locationProblem: nil).kind == .finding)
        car.startCancelled()
        #expect(surface.log.last == "found")
        await task.value
        #expect(h.session.drive == nil)
    }

    @Test("A list that is already open is found again, so no copy of it opens")
    func openLists() {
        let places = CPListTemplate(title: "Places", sections: [])
        places.userInfo = "places"
        let templates: [CPTemplate] = [CPListTemplate(title: "Commutes", sections: []), places]
        #expect(CarPlayBrowser.open("places", in: templates) === places)
        #expect(CarPlayBrowser.open("commutes", in: templates) == nil)
    }

    // MARK: - The phone's route choice

    private func previewOnPhone() -> DriveHarness {
        let h = DriveHarness()
        let start = DriveTestRoad.point(east: 0), end = DriveTestRoad.point(east: 8_000)
        h.placeFreshFix()
        h.session.showPreview(DrivePreview(
            routes: [600, 780].map { DriveTestRoad.fetched(from: start, to: end, seconds: $0) },
            context: .place(name: "Library", coordinate: end),
            preferences: RoutePreferences(avoidsTolls: false, avoidsHighways: false)
        ))
        h.session.selectPreviewed(1)
        return h
    }

    @Test("A route open on the phone shows when the car connects, with the same choice, and closes with it")
    func phonePreview() throws {
        let h = previewOnPhone()
        let car = coordinator(h)
        car.start()
        #expect(surface.log == ["idle", "preview:1"])
        h.session.closePreview()
        car.refresh()
        #expect(surface.log.last == "closePreview")
        car.refresh()
        #expect(surface.count("closePreview") == 1)
    }

    @Test("Cancel in the car closes the phone's route too")
    func cancelPhonePreview() throws {
        let h = previewOnPhone()
        let car = coordinator(h)
        car.start()
        let id = try #require(h.session.openPreview?.id)
        car.phonePreviewCancelled(UUID())
        #expect(h.session.openPreview != nil)
        car.phonePreviewCancelled(id)
        #expect(h.session.openPreview == nil)
    }

    @Test("The car selects its first choice, so the route picked on the phone leads")
    func choiceOrder() {
        #expect(CarPlayScreen.choiceOrder(count: 3, selected: 1) == [1, 0, 2])
        #expect(CarPlayScreen.choiceOrder(count: 1, selected: 0) == [0])
        #expect(CarPlayScreen.choiceOrder(count: 5, selected: 0) == [0, 1, 2])
    }

    // MARK: - Off route

    private func leaveRoute(_ h: DriveHarness, _ car: CarPlayDriveCoordinator) async {
        h.drive(from: 0, to: 260)
        car.start()
        h.fetcher.onCall = { car.refresh() }
        h.drive(from: 273, to: 520, north: 150)
        car.refresh()
        for _ in 0..<100 where h.session.recoveryTask == nil { await Task.yield() }
        await h.session.recoveryTask?.value
        car.refresh()
    }

    @Test("Missed turn: the car says Rerouting, then shows the new turns on the same trip")
    func rerouteResumes() async {
        let h = await started()
        let car = coordinator(h)
        await leaveRoute(h, car)

        #expect(surface.pauses.contains(.rerouting))
        #expect(surface.log.contains("resume"))
        #expect(surface.count("begin:Work") == 1)
        #expect(surface.maneuvers == CarPlayGuidance.maneuvers(from: h.engine))
    }

    @Test("Missed turn with no signal: the car settles on Off route instead of an endless Rerouting")
    func failedRerouteSaysOffRoute() async {
        let h = await started()
        h.fetcher.fails = true
        let car = coordinator(h)
        await leaveRoute(h, car)

        #expect(surface.pauses.contains(.rerouting))
        #expect(surface.pauses.last == .offRoute)
        #expect(!surface.log.contains("resume"))
    }

    // MARK: - No access to the position

    private final class Access {
        var problem: LocationProblem?
    }

    @Test("A saved commute started with location off: the car says so, and guides again once it is on")
    func locationOffMidDrive() async {
        let h = await started()
        let access = Access()
        access.problem = .off
        let car = coordinator(h, locationProblem: { access.problem })
        car.start()
        #expect(surface.pauses == [.noPosition(.off)])
        #expect(CarPlayDashboardDelegate.buttons(for: h.session, accent: "sage", locationProblem: .off).kind == .driving(
            instruction: LocationProblem.off.shortMessage,
            eta: NavigationAttributes.ContentState.duration(minutes: h.engine.etaMinutes),
            distance: h.engine.distanceRemaining
        ))

        access.problem = nil
        h.drive(from: 0, to: 260)
        car.refresh()
        #expect(surface.log.contains("resume"))
    }

    @Test("The Dashboard shows a long drive in hours and minutes")
    func dashboardDuration() async {
        let h = await started()
        h.engine.etaMinutes = 95
        let buttons = CarPlayDashboardDelegate.buttons(for: h.session, accent: "sage", locationProblem: nil)
        guard case .driving(_, let eta, _) = buttons.kind else {
            Issue.record("expected the driving card")
            return
        }
        #expect(eta == "1 hr 35 min")
    }

    // MARK: - Ending

    @Test("Arriving shows the arrival, then clears, and leaves the session to close itself")
    func arrival() async {
        let h = await started(lengthMeters: 1_000)
        h.drive(from: 0, to: 950)
        let car = coordinator(h)
        car.start()
        h.arrive(lengthMeters: 1_000)
        car.refresh()
        #expect(surface.pauses == [.arrived("Work")])
        #expect(!surface.log.contains("finish"))
        guard case .arrived(_, let name)? = surface.alert else {
            Issue.record("No arrival alert, got \(String(describing: surface.alert))")
            return
        }
        #expect(name == "Work")

        await car.arrivalTask?.value
        #expect(surface.alert == nil)
        #expect(Array(surface.log.suffix(2)) == ["finish", "idle"])
        #expect(h.session.phase == .arrived)
        car.refresh()
        #expect(surface.count("begin:Work") == 1)
    }

    @Test("Plugged in after arriving: the car opens on the browse screen")
    func connectAfterArrival() async {
        let h = await started(lengthMeters: 1_000)
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        coordinator(h).start()
        #expect(surface.log == ["idle"])
    }

    @Test("End on the car ends the drive and clears the card at once")
    func endFromTheCar() async {
        let h = await started()
        h.drive(from: 0, to: 260)
        let car = coordinator(h)
        car.start()
        surface.clearLog()
        car.endTapped()
        #expect(h.session.phase == .idle)
        #expect(h.records.count == 1)
        #expect(surface.log == ["cancel", "idle"])
    }

    @Test("Ended on the phone: the car clears with no blank turn")
    func endFromThePhone() async {
        let h = await started()
        h.drive(from: 0, to: 260)
        let car = coordinator(h)
        car.start()
        surface.clearLog()
        _ = h.session.end(.userEnded)
        car.refresh()
        #expect(surface.log == ["cancel", "idle"])
    }

    @Test("The car's own navigation takes over: the drive ends")
    func systemCancel() async {
        let h = await started()
        let car = coordinator(h)
        car.start()
        car.systemCancelled()
        #expect(h.session.phase == .idle)
        #expect(surface.log.contains("cancel"))
    }

    // MARK: - Trips

    private func atFirstStop(secondLegSaved: Bool = true) async -> (DriveHarness, CarPlayDriveCoordinator) {
        let h = DriveHarness()
        let trip = UUID()
        h.store.legs = (1...2).map { index in
            TripLeg(
                context: DriveContext(
                    commuteID: nil, direction: nil, tripID: trip,
                    leg: TripLegInfo(tripName: "Errands", legIndex: index, totalLegs: 2),
                    destinationName: "Stop \(index)", destination: DriveTestRoad.point(east: 1_000),
                    origin: nil, preferences: nil
                ),
                address: nil,
                savedPlan: index == 1 || secondLegSaved ? DriveTestRoad.savedPlan(lengthMeters: 1_000) : nil,
                preferences: RoutePreferences(avoidsTolls: false, avoidsHighways: false),
                isContinuous: false
            )
        }
        _ = await h.session.start(.trip(id: trip))
        h.drive(from: 0, to: 950)
        let car = coordinator(h)
        car.start()
        h.arrive(lengthMeters: 1_000)
        car.refresh()
        return (h, car)
    }

    private func settle(_ h: DriveHarness, until done: () -> Bool) async {
        for _ in 0..<200 where !done() { await Task.yield() }
    }

    @Test("Manual trip: the driver continues to the next stop from the car")
    func continueTrip() async throws {
        let (h, car) = await atFirstStop()
        let alert = try #require(surface.alert)
        guard case .nextLeg(_, let arrivedAt, let next, let failed) = alert else {
            Issue.record("expected the next-stop question")
            return
        }
        #expect(arrivedAt == "Stop 1")
        #expect(next == "Stop 2")
        #expect(!failed)
        #expect(surface.pauses.last == .arrived("Stop 1"))

        car.alertAccepted(alert)
        await settle(h) { h.session.phase == .active }
        car.refresh()
        #expect(h.session.drive?.context.destinationName == "Stop 2")
        #expect(surface.count("begin:Stop 2") == 1)
        #expect(surface.count("finish") == 1)
    }

    @Test("The next stop's route cannot be fetched: the car asks again and says why")
    func nextLegFails() async throws {
        let (h, car) = await atFirstStop(secondLegSaved: false)
        car.alertAccepted(try #require(surface.alert))
        await settle(h) { h.session.awaitingNextLeg && !h.session.isCalculatingRoute }
        car.refresh()
        guard case .nextLeg(_, _, _, let failed)? = surface.alert else {
            Issue.record("expected the question again")
            return
        }
        #expect(failed)
    }

    @Test("The next-stop question closed without an answer is asked again")
    func closeNextStop() async throws {
        let (h, car) = await atFirstStop()
        let alert = try #require(surface.alert)
        surface.clearLog()
        car.alertClosed(alert)
        #expect(surface.log.contains("alert"))
        #expect(h.session.awaitingNextLeg)

        car.alertAccepted(alert)
        surface.clearLog()
        car.alertClosed(alert)
        #expect(!surface.log.contains("alert"))
    }

    @Test("Ending the trip at a stop pauses it")
    func endTripAtStop() async throws {
        let (h, car) = await atFirstStop()
        car.alertDeclined(try #require(surface.alert))
        #expect(h.session.phase == .idle)
        #expect(h.store.pausedTrips == 1)
        #expect(surface.log.last == "idle")
    }

    // MARK: - Alerts

    private func suggest(_ h: DriveHarness, _ routeID: UUID) {
        h.mirror.rerouteSuggestion = NavigationStateManager.RerouteSuggestionSnapshot(
            routeID: routeID, routeName: "Canal Road", savingsMinutes: 6.4, savingsPercentage: 0.3
        )
    }

    @Test("A faster route can be taken from the car, on the same trip")
    func takeFasterRoute() async throws {
        let h = await started()
        h.drive(from: 0, to: 260)
        let car = coordinator(h)
        car.start()
        let faster = UUID()
        h.store.savedPlans[faster] = DriveTestRoad.savedPlan(routeID: faster)
        suggest(h, faster)
        car.refresh()
        #expect(surface.alert == .fasterRoute(routeID: faster, name: "Canal Road", minutes: 6))

        car.alertAccepted(try #require(surface.alert))
        #expect(h.session.drive?.plan.savedRouteID == faster)
        #expect(h.mirror.rerouteSuggestion == nil)
        #expect(surface.count("begin:Work") == 1)
    }

    @Test("Staying on the route is remembered, so the same route is not offered again")
    func stayOnRoute() async throws {
        let h = await started()
        let car = coordinator(h)
        car.start()
        let faster = UUID()
        suggest(h, faster)
        car.refresh()
        car.alertDeclined(try #require(surface.alert))
        #expect(h.mirror.rerouteSuggestion == nil)
        #expect(h.mirror.isRerouteSuppressed(routeID: faster, savingsSeconds: 360))
    }

    @Test("Closing the faster route without an answer counts as staying")
    func closeFasterRoute() async throws {
        let h = await started()
        let car = coordinator(h)
        car.start()
        let faster = UUID()
        suggest(h, faster)
        car.refresh()
        car.alertClosed(try #require(surface.alert))
        #expect(h.mirror.rerouteSuggestion == nil)
        #expect(h.mirror.isRerouteSuppressed(routeID: faster, savingsSeconds: 360))
    }

    @Test("Phone locked: an unanswered suggestion expires, so later ones can appear")
    func suggestionExpires() async {
        let h = await started()
        let car = coordinator(h)
        car.start()
        let faster = UUID()
        h.mirror.suggestionLifetime = .milliseconds(10)
        suggest(h, faster)
        car.refresh()
        await h.mirror.suggestionExpiryTask?.value
        #expect(h.mirror.rerouteSuggestion == nil)
        #expect(!h.mirror.isRerouteSuppressed(routeID: faster, savingsSeconds: 360))
        car.refresh()
        #expect(surface.alert == nil)
    }

    @Test("A camera ahead shows once with its distance and an estimated limit marked as such")
    func cameraAlert() async throws {
        let h = await started()
        h.drive(from: 0, to: 260)
        let car = coordinator(h)
        car.start()
        suggest(h, UUID())
        car.refresh()

        func camera(at meters: Double) -> SpeedCameraAlert {
            SpeedCameraAlert(
                alertID: "osm-1", kind: .speedCamera,
                coordinate: DriveTestRoad.point(east: 1_000), distanceMeters: meters
            )
        }
        h.engine.speedLimitMph = 35
        h.engine.speedLimitIsEstimated = true
        h.engine.approachingCamera = camera(at: 700)
        car.refresh()
        #expect(surface.limit == "~35 mph")
        #expect(surface.alert == .camera(
            id: "osm-1", title: "Speed Camera", detail: "In 0.4 mi, limit ~35 mph", icon: "camera.fill"
        ))

        surface.clearLog()
        h.engine.approachingCamera = camera(at: 200)
        car.refresh()
        #expect(surface.log.contains("alertText"))
        #expect(!surface.log.contains("alert"))

        car.alertAccepted(try #require(surface.alert))
        guard case .fasterRoute? = surface.alert else {
            Issue.record("expected the waiting faster route to return")
            return
        }
    }
}

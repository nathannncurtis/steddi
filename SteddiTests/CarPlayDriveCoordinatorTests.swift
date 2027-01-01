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
    func holdBar() { log.append("holdBar") }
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

    @Test("Voice muted on an earlier drive: the bar with the speaker stays up as the next one starts")
    func voiceIsStillOff() async {
        let h = DriveHarness()
        h.useSavedCommute(lengthMeters: 10_000)
        let car = coordinator(h)
        car.start()
        _ = await h.session.start(.commute(id: nil, direction: .originToDestination))
        car.refresh()
        #expect(surface.count("holdBar") == 0)
        h.session.end(.userEnded)

        h.voiceIsStillOff = true
        _ = await h.session.start(.commute(id: nil, direction: .originToDestination))
        car.refresh()
        car.refresh()
        #expect(surface.count("holdBar") == 1)
        #expect(h.remindersAskedFor == [true, true])
    }

    @Test("At a red light the car shows the same steady distance to the turn as the phone")
    func steadyAtALight() async {
        let h = await started()
        h.drive(from: 0, to: 500)
        let car = coordinator(h)
        car.start()
        h.engine.stepDistanceRaw = 91
        car.refresh()
        #expect(surface.maneuverMeters == 91)
    }

    @Test("Plugged in mid-drive: the turn ahead and the distance to it show at once")
    func connectMidDrive() async throws {
        let h = await started()
        h.drive(from: 0, to: 500)
        let car = coordinator(h)
        car.start()

        #expect(surface.count("begin:Work") == 1)
        #expect(surface.maneuvers == CarPlayGuidance.maneuvers(from: h.engine))
        #expect(surface.maneuvers.first?.instructions.first == h.engine.instruction)
        #expect(h.engine.stepDistanceRaw > 0)
        #expect(surface.maneuverMeters == h.engine.stepDistanceRaw)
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
        // The car holds the drive, and the drive holds the fetcher.
        h.fetcher.onCall = { [weak car] in car?.refresh() }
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

    // MARK: - No signal

    @Test("A tunnel: the speed turns into No GPS, the turn stays up, and the first position brings it back")
    func tunnel() async {
        let h = await started()
        let car = coordinator(h)
        car.start()
        h.drive(from: 0, to: 500)
        car.refresh()
        surface.clearLog()
        h.clock.advance(6)
        h.session.housekeep()
        car.refresh()
        #expect(surface.speed?.display == "No GPS")
        #expect(surface.pauses.isEmpty)
        h.drive(from: 600, to: 613)
        car.refresh()
        #expect(surface.speed?.text == MeasurementUnit.miles.formatSpeed(mph: h.engine.currentSpeedMph))
    }

    @Test("Started in a garage: the car waits for GPS, then guides")
    func garage() async {
        let h = await started()
        let car = coordinator(h)
        car.start()
        #expect(surface.pauses.isEmpty)
        h.clock.advance(3)
        h.session.housekeep()
        car.refresh()
        #expect(surface.pauses == [.waitingForGPS])
        h.drive(from: 0, to: 260)
        car.refresh()
        #expect(surface.log.contains("resume"))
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

    @Test("The split view's button names the place it starts to")
    func dashboardNamesThePlace() {
        let h = DriveHarness()
        let toWork = CarPlayCommuteRow.Choice(
            direction: .originToDestination, title: "To Work", detail: "about 32 min"
        )
        let buttons = CarPlayDashboardDelegate.buttons(
            for: h.session, accent: "sage", locationProblem: nil, commute: toWork
        )
        #expect(buttons.kind == .shortcuts(toWork))
    }

    @Test("The full screen gets what the split view found once, while it is fresh and the car is still there")
    func foundStart() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func leave() {
            CarPlayFoundStart.leave(CarPlayFoundStart(
                name: "Work", outcome: .failed(.noLocation), place: DriveTestRoad.fix(east: 0, at: now), foundAt: now
            ))
        }
        let here = DriveTestRoad.fix(east: 20, at: now)
        leave()
        #expect(CarPlayFoundStart.take(at: here, now: now.addingTimeInterval(5))?.name == "Work")
        #expect(CarPlayFoundStart.take(at: here, now: now.addingTimeInterval(5)) == nil)
        leave()
        #expect(CarPlayFoundStart.take(at: here, now: now.addingTimeInterval(121)) == nil)
        leave()
        #expect(CarPlayFoundStart.take(at: DriveTestRoad.fix(east: 200, at: now), now: now) == nil)
    }

    // MARK: - Ending

    @Test("Arriving shows the sign for eight seconds, and the card and the line until the car has parked")
    func arrival() async {
        let h = await started(lengthMeters: 1_000)
        h.drive(from: 0, to: 950)
        let car = coordinator(h)
        car.start()
        h.arrive(lengthMeters: 1_000)
        car.refresh()
        #expect(surface.pauses == [.arrived("Work")])
        #expect(!surface.log.contains("finish"))
        guard case .arrived(_, let name, _)? = surface.alert else {
            Issue.record("No arrival alert, got \(String(describing: surface.alert))")
            return
        }
        #expect(name == "Work")

        await car.arrivalTask?.value
        #expect(surface.alert == nil)
        #expect(!surface.log.contains("finish"))
        #expect(CarPlayDashboardDelegate.buttons(for: h.session, accent: "sage", locationProblem: nil).kind
            == .arrived(place: "Work"))

        h.stand(at: 996, seconds: 70)
        car.refresh()
        #expect(Array(surface.log.suffix(2)) == ["finish", "idle"])
        #expect(h.session.phase == .arrived)
        car.refresh()
        #expect(surface.count("begin:Work") == 1)
    }

    @Test("The speed in the car keeps changing after the arrival")
    func speedAfterArrival() async {
        let h = await started(lengthMeters: 1_000)
        h.drive(from: 0, to: 950)
        let car = coordinator(h)
        car.start()
        h.arrive(lengthMeters: 1_000)
        car.refresh()
        h.engine.currentSpeedMph = 7
        car.refresh()
        #expect(surface.speed?.text == "7 mph")
        h.engine.currentSpeedMph = 3
        car.refresh()
        #expect(surface.speed?.text == "3 mph")
    }

    @Test("The limit goes with a speed camera and not with a red light camera", arguments: [
        (CameraReportKind.speedCamera, false, "In 500 ft, limit 35 mph"), (.mobileSpeedTrap, false, "In 500 ft, limit 35 mph"),
        (.redLightCamera, false, "In 500 ft"), (.redLightCamera, true, "In 500 ft, limit 35 mph")
    ])
    func limitOnlyForSpeed(kind: CameraReportKind, checksBoth: Bool, detail: String) {
        var camera = SpeedCameraAlert(
            alertID: "osm-1", kind: kind, coordinate: DriveTestRoad.point(east: 1_000), distanceMeters: 152
        )
        camera.checksSpeedAndRed = checksBoth
        guard case .camera(_, _, let found, _) = CarPlayGuidance.cameraAlert(camera, limit: "35 mph", unit: .miles) else {
            Issue.record("expected a camera")
            return
        }
        #expect(found == detail)
    }

    @Test("Plugged in after arriving: the car opens on the browse screen")
    func connectAfterArrival() async {
        let h = await started(lengthMeters: 1_000)
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        coordinator(h).start()
        #expect(surface.log == ["idle"])
    }

    @Test("End on the car after arriving closes the drive with one tap")
    func endAfterArriving() async {
        let h = await started(lengthMeters: 1_000)
        h.drive(from: 0, to: 950)
        let car = coordinator(h)
        car.start()
        h.arrive(lengthMeters: 1_000)
        car.refresh()
        await car.arrivalTask?.value
        car.endTapped()
        #expect(h.session.phase == .idle)
        #expect(surface.log.last == "idle")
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
        #expect(surface.alert == nil)
        h.stand(at: 996, seconds: 12, every: 1)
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
        h.drive(from: 0, to: 65)
        h.mirror.suggestionLifetime = .milliseconds(10)
        suggest(h, faster)
        car.refresh()
        await h.mirror.suggestionExpiryTask?.value
        #expect(h.mirror.rerouteSuggestion == nil)
        #expect(!h.mirror.isRerouteSuppressed(routeID: faster, savingsSeconds: 360))
        car.refresh()
        #expect(surface.alert == nil)
    }

    @Test("A no-go zone coming up shows a card in the car for a few seconds")
    func zoneAhead() async throws {
        let h = DriveHarness()
        h.useSavedCommute()
        let zone = ZoneSnapshot(
            id: UUID(), name: "School zone",
            geometry: .circle(center: DriveTestRoad.point(east: 4_000), radiusMeters: 200), timeWindow: nil
        )
        h.store.zoneList = [zone]
        h.fetcher.fails = true
        _ = await h.session.start(.commute(id: nil, direction: .originToDestination))
        let car = coordinator(h)
        car.start()
        #expect(surface.alert == nil)
        h.drive(from: 0, to: 2_700)
        car.refresh()
        #expect(surface.alert == .zone(id: zone.id, name: "School zone"))
        h.clock.advance(ZoneLines.shownSeconds)
        h.session.housekeep()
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
            id: "osm-1", title: "Speed camera", detail: "In 0.4 mi, limit ~35 mph", icon: "camera.fill"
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

    private func camera(_ id: String = "osm-1", at meters: Double = 200) -> SpeedCameraAlert {
        SpeedCameraAlert(
            alertID: id, kind: .speedCamera, coordinate: DriveTestRoad.point(east: 1_000), distanceMeters: meters
        )
    }

    @Test("Standing in a jam before a camera, the panel closes after 20 seconds")
    func cameraPanelCloses() async {
        let h = await started()
        h.drive(from: 0, to: 260)
        let car = coordinator(h)
        car.start()
        h.engine.speedLimitMph = nil
        h.engine.approachingCamera = camera()
        car.refresh()
        #expect(surface.alert != nil)
        h.clock.advance(21)
        car.refresh()
        #expect(surface.alert == nil)
    }

    @Test("A camera answered with OK does not return after the car's connection dropped")
    func answeredCameraStaysAnswered() async throws {
        let h = await started()
        h.drive(from: 0, to: 260)
        let first = coordinator(h)
        first.start()
        h.engine.approachingCamera = camera()
        first.refresh()
        first.alertAccepted(try #require(surface.alert))
        surface.dismissAlert()
        first.stop()

        let second = coordinator(h)
        second.start()
        #expect(surface.alert == nil)
        h.engine.approachingCamera = camera("osm-2")
        second.refresh()
        #expect(surface.alert != nil)
    }
}

@Suite("How long a camera warning covers the car's map")
struct CarPlayCameraPanelTests {

    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func camera(_ meters: Double, kind: CameraReportKind = .speedCamera) -> SpeedCameraAlert {
        SpeedCameraAlert(
            alertID: "osm-1", kind: kind, coordinate: DriveTestRoad.point(east: 1_000), distanceMeters: meters
        )
    }

    private func shows(
        _ panel: inout CarPlayCameraPanel, _ seen: SpeedCameraAlert?, isOver: Bool = false,
        answered: Set<String> = [], after seconds: TimeInterval
    ) -> Bool {
        panel.camera(seen, isOver: isOver, answered: answered, now: start.addingTimeInterval(seconds)) != nil
    }

    @Test("Over the limit it stays until the camera is passed")
    func staysWhileOver() {
        var panel = CarPlayCameraPanel()
        let early = shows(&panel, camera(250), isOver: true, after: 0)
        let late = shows(&panel, camera(150), isOver: true, after: 60)
        let passed = shows(&panel, nil, isOver: true, after: 61)
        #expect(early && late && !passed)
    }

    @Test("Going over the limit again brings it back once")
    func comesBackOnce() {
        var panel = CarPlayCameraPanel()
        _ = shows(&panel, camera(250), after: 0)
        let closed = shows(&panel, camera(240), after: 20)
        let back = shows(&panel, camera(200), isOver: true, after: 30)
        let closedAgain = shows(&panel, camera(190), after: 51)
        let third = shows(&panel, camera(180), isOver: true, after: 60)
        #expect(!closed && back && !closedAgain && !third)
    }

    @Test("A red light camera has no limit to be over, so it always closes")
    func redLight() {
        var panel = CarPlayCameraPanel()
        let early = shows(&panel, camera(250, kind: .redLightCamera), isOver: true, after: 0)
        let late = shows(&panel, camera(240, kind: .redLightCamera), isOver: true, after: 20)
        #expect(early && !late)
    }

    @Test("Right at the edge of the range it does not come and go")
    func edge() {
        var panel = CarPlayCameraPanel()
        let edge = SpeedCameraTuning.alertRadiusMeters - 1
        _ = shows(&panel, camera(edge), after: 0)
        let gone = shows(&panel, nil, after: 2)
        let again = shows(&panel, camera(edge), after: 4)
        let later = shows(&panel, nil, after: 30)
        #expect(gone && again && !later)
    }

    @Test("Closed with OK, it stays away")
    func answered() {
        var panel = CarPlayCameraPanel()
        _ = shows(&panel, camera(250), after: 0)
        let after = shows(&panel, camera(240), isOver: true, answered: ["osm-1"], after: 5)
        #expect(!after)
    }

    @Test("A new drive forgets the cameras answered on the last one")
    func newDrive() {
        var answered = AnsweredCameras()
        let first = UUID(), second = UUID()
        answered.insert("osm-1", on: first)
        #expect(answered.ids(on: first) == ["osm-1"])
        #expect(answered.ids(on: second).isEmpty)
        answered.insert("osm-2", on: second)
        #expect(answered.ids(on: second) == ["osm-2"])
    }
}

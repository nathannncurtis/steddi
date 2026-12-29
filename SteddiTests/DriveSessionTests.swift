import Testing
import Foundation
import CoreLocation
@testable import Steddi

@MainActor
@Suite("Drive session")
struct DriveSessionTests {

    private let outbound = DriveStartRequest.commute(id: nil, direction: .originToDestination)

    private func startedHarness(lengthMeters: Double = 10_000) async -> DriveHarness {
        let h = DriveHarness()
        h.useSavedCommute(lengthMeters: lengthMeters)
        _ = await h.session.start(outbound)
        return h
    }

    private func offRouteEvent(east: Double) -> OffRouteEvent {
        OffRouteEvent(
            coordinate: DriveTestRoad.point(east: east, north: 150),
            courseDegrees: 90, speedMPS: 13, distanceAlongRoute: east, currentStepIndex: 0
        )
    }

    private func leaveRoute(_ h: DriveHarness, east: Double) {
        h.clock.advance(1)
        h.session.ingest(DriveTestRoad.fix(east: east, north: 150, at: h.clock.now))
    }

    // MARK: - Feed

    @Test("Phone locked, no view mounted: fixes still move the drive")
    func feedRunsWithoutAView() async {
        let h = await startedHarness()
        h.drive(from: 0, to: 300)
        #expect((h.engine.navPose?.distanceAlongRoute ?? 0) > 250)
        #expect(h.mirror.isNavigating)
        #expect(h.mirror.activeEngine === h.engine)
        #expect(h.location.navigationMode)
        #expect(h.screenAwake == [true])
    }

    @Test("A fix from where the app was last open is not fed into a new drive")
    func staleFixIsIgnored() async {
        let h = await startedHarness(lengthMeters: 1_000)
        h.session.ingest(DriveTestRoad.fix(east: 995, speed: 0, at: h.clock.now.addingTimeInterval(-8 * 3600)))
        #expect(!h.engine.hasArrived)
        #expect(h.engine.currentCoordinate == nil)
        #expect(h.session.phase == .active)
    }

    @Test("An invalid fix is not fed")
    func invalidFixIsIgnored() async {
        let h = await startedHarness()
        h.clock.advance(1)
        h.session.ingest(DriveTestRoad.fix(east: 50, accuracy: -1, at: h.clock.now))
        #expect(h.engine.currentCoordinate == nil)
    }

    // MARK: - Start

    @Test("CarPlay start with no phone window: the session routes and starts on its own")
    func placeStartNeedsNoView() async {
        let h = DriveHarness()
        h.placeFreshFix()
        let outcome = await h.session.start(
            .place(name: "Depot", coordinate: DriveTestRoad.point(east: 5_000), address: nil)
        )
        #expect(outcome.didStart)
        #expect(h.session.drive?.plan.kind == .adhoc)
        #expect(h.session.drive?.context.destinationName == "Depot")
        #expect(h.location.permissionRequests == 1)
    }

    @Test("The same start arriving twice begins one drive")
    func startsAreSingleFlight() async {
        let h = DriveHarness()
        h.placeFreshFix()
        let request = DriveStartRequest.place(name: "Depot", coordinate: DriveTestRoad.point(east: 5_000), address: nil)
        async let first = h.session.start(request)
        async let second = h.session.start(request)
        let outcomes = await [first, second]
        #expect(outcomes.filter(\.didStart).count == 1)
        #expect(h.fetcher.calls.count == 1)
        #expect(h.activity == ["start:Depot"])
    }

    @Test("No fresh position: the start fails and says why instead of routing from an old place")
    func startWithoutAFixFails() async {
        let h = DriveHarness()
        h.location.currentLocation = DriveTestRoad.fix(east: 0, at: h.clock.now.addingTimeInterval(-8 * 3600))
        let outcome = await h.session.start(
            .place(name: "Depot", coordinate: DriveTestRoad.point(east: 5_000), address: nil)
        )
        #expect(!outcome.didStart)
        #expect(h.session.lastStartFailure == .noLocation)
        #expect(h.session.phase == .idle)
        #expect(h.fetcher.calls.isEmpty)
    }

    @Test("A commute with no saved route and a preview asked for hands the routes to the screen")
    func previewIsReturned() async {
        let h = DriveHarness()
        h.placeFreshFix()
        h.store.commute = CommuteStart(
            context: h.commuteContext(), address: nil, savedPlan: nil, skipsPreview: false,
            preferences: RoutePreferences(avoidsTolls: true, avoidsHighways: false)
        )
        let outcome = await h.session.start(outbound, preview: .whenCommuteAsks)
        guard case .needsPreview(let preview) = outcome else {
            Issue.record("expected a preview")
            return
        }
        #expect(preview.preferences.avoidsTolls)
        #expect(h.session.phase == .idle)
        #expect(h.store.loggedStarts == 0)

        h.session.begin(plan: preview.routes[0].adhocPlan, context: preview.context)
        #expect(h.session.phase == .active)
        #expect(h.store.loggedStarts == 1)
    }

    @Test("Siri start with the phone locked: the queued request starts the saved route with no view")
    func queuedCommuteStarts() async {
        let h = DriveHarness()
        h.useSavedCommute()
        h.commuteStarts.request(.firstActive, at: h.clock.now)
        h.session.drainPendingStarts()
        await h.session.pendingStartTask?.value
        #expect(h.session.phase == .active)
        #expect(h.session.drive?.plan.isSaved == true)
        #expect(h.commuteStarts.pending == nil)
    }

    @Test("A request nobody picked up for five minutes is not started late")
    func staleRequestIsDropped() {
        let h = DriveHarness()
        h.useSavedCommute()
        h.commuteStarts.request(.firstActive, at: h.clock.now.addingTimeInterval(-300))
        h.uiRoutes.request(
            .navigate(name: "Depot", coordinate: DriveTestRoad.point(east: 5_000)),
            at: h.clock.now.addingTimeInterval(-300)
        )
        h.session.drainPendingStarts()
        #expect(h.session.pendingStartTask == nil)
        #expect(h.session.phase == .idle)
        #expect(h.uiRoutes.pending == nil)
    }

    // MARK: - End and saving

    @Test("End from CarPlay or the companion mid-drive saves the drive")
    func endSavesTheDrive() async {
        let h = await startedHarness()
        h.drive(from: 0, to: 650)
        let ended = h.session.end(.userEnded)
        #expect(ended?.points.count == 51)
        #expect(ended?.completed == false)
        #expect(h.store.savedDrives.count == 1)
        #expect(h.activity.last == "end:cancelled")
        #expect(h.session.phase == .idle)
        #expect(!h.mirror.isNavigating)
        #expect(!h.location.navigationMode)
        #expect(h.screenAwake.last == false)
        #expect(h.wiring.cancelled == 1)
    }

    @Test("Arrive and walk away: the drive is saved at arrival and its clock stops there")
    func arrivalSavesOnce() async {
        let h = await startedHarness(lengthMeters: 1_000)
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        #expect(h.session.phase == .arrived)
        #expect(h.store.savedDrives.count == 1)
        #expect(h.store.savedDrives[0].completed)
        #expect(h.screenAwake.last == false)
        #expect(!h.location.navigationMode)

        h.clock.advance(65 * 60)
        h.session.ingest(DriveTestRoad.fix(east: 996, speed: 0, at: h.clock.now))
        let ended = h.session.end(.userEnded)
        #expect(h.store.savedDrives.count == 1)
        #expect(ended?.id == h.store.savedDrives[0].id)
        #expect((ended?.endedAt.timeIntervalSince(ended!.startedAt) ?? .infinity) < 120)
        #expect(h.activity.last == "end:arrived")
    }

    @Test("Arrived and never ended: the next start ends the old drive and begins the new one")
    func startWhileArrived() async {
        let h = await startedHarness(lengthMeters: 1_000)
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        let oldID = h.session.drive?.id

        let outcome = await h.session.start(outbound)
        #expect(outcome.didStart)
        #expect(h.session.phase == .active)
        #expect(h.session.drive?.id != oldID)
        #expect(h.store.savedDrives.count == 1)
    }

    @Test("An arrived drive ends itself after ten minutes")
    func arrivedDriveTimesOut() async {
        let h = await startedHarness(lengthMeters: 1_000)
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        h.clock.advance(601)
        h.session.housekeep(tick: 1)
        #expect(h.session.phase == .idle)
        #expect(h.session.drive == nil)
    }

    @Test("An arrived drive ends once the car has left")
    func arrivedDriveEndsOnLeaving() async {
        let h = await startedHarness(lengthMeters: 1_000)
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        h.clock.advance(30)
        h.session.ingest(DriveTestRoad.fix(east: 1_300, at: h.clock.now))
        #expect(h.session.phase == .idle)
    }

    @Test("A commute with no saved route offers the trace once it reaches the destination")
    func routeSaveOffer() async {
        let h = DriveHarness()
        h.useSavedCommute(lengthMeters: 1_000)
        h.store.preferredRouteExists = false
        _ = await h.session.start(outbound)
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        #expect(h.session.routeSaveOffer?.points.count == 75)
        #expect(h.routeSavePrompts == 1)
        _ = h.session.end(.userEnded)
        #expect(h.session.routeSaveOffer != nil)
        #expect(h.routeSavePrompts == 1)
    }

    @Test("A drive ended at a fuel stop is not offered as the commute's route")
    func earlyEndIsNotOffered() async {
        let h = DriveHarness()
        h.useSavedCommute()
        h.store.preferredRouteExists = false
        _ = await h.session.start(outbound)
        h.drive(from: 0, to: 3_000)
        _ = h.session.end(.userEnded)
        #expect(h.store.savedDrives.count == 1)
        #expect(h.session.routeSaveOffer == nil)
        #expect(h.routeSavePrompts == 0)

        let points = [0.0, 5_000].map { GPSPoint(from: DriveTestRoad.fix(east: $0, at: h.clock.now)) }
        let target = DriveTestRoad.point(east: 10_000)
        #expect(!DriveSession.shouldOfferRouteSave(points: points, target: target, origin: nil, hasArrived: false))
        #expect(DriveSession.shouldOfferRouteSave(points: points, target: target, origin: nil, hasArrived: true))
        #expect(!DriveSession.shouldOfferRouteSave(
            points: points, target: target, origin: DriveTestRoad.point(east: 2_000), hasArrived: true
        ))
    }

    // MARK: - Route switch

    @Test("Switching to a faster route keeps the whole trace and one Live Activity")
    func switchKeepsTheTrace() async {
        let h = await startedHarness()
        h.drive(from: 0, to: 507)
        let faster = UUID()
        h.store.savedPlans[faster] = DriveTestRoad.savedPlan(routeID: faster)
        let driveID = h.session.drive?.id

        #expect(h.session.switchRoute(to: faster))
        #expect(h.session.drive?.id == driveID)
        #expect(h.session.drive?.plan.savedRouteID == faster)
        h.drive(from: 520, to: 1_027)

        let ended = h.session.end(.userEnded)
        #expect(ended?.points.count == 80)
        #expect(h.activity == ["start:Work", "end:legHandoff", "start:Work", "end:cancelled"])
    }

    @Test("A suggested route deleted before the tap leaves the drive running")
    func switchToMissingRoute() async {
        let h = await startedHarness()
        let engine = h.engine
        #expect(!h.session.switchRoute(to: UUID()))
        #expect(h.session.drive?.engine === engine)
        #expect(h.session.phase == .active)
    }

    // MARK: - Off-route recovery

    @Test("Missed turn on a saved route: the detour is applied and its first turn is spoken with Rerouting")
    func rejoinIsAppliedAndSpoken() async {
        let h = await startedHarness()
        h.drive(from: 0, to: 260)
        leaveRoute(h, east: 273)
        h.session.offRouteFired(offRouteEvent(east: 273), engine: h.engine)
        #expect(h.session.guidance == .rerouting)
        await h.session.recoveryTask?.value

        #expect(h.session.drive?.plan.isSaved == true)
        #expect(h.session.drive?.plan.polyline.count != 101)
        #expect(h.engine.instruction == "Turn right onto Detour Road")
        #expect(h.spoken.last?.hasPrefix("Rerouting to rejoin your route.") == true)
        #expect(h.spoken.last?.contains("Turn right onto Detour Road") == true)
        #expect(h.mirror.activeRouteCoords.count == h.session.drive?.plan.polyline.count)
        #expect(h.wiring.rewarmed == 1)
        #expect(h.haptics == [.rerouteSuggestion])
        #expect(h.session.guidance == .onRoute)
    }

    @Test("Closed road on a saved commute: the drive becomes a live route to the destination")
    func abandonBecomesALiveRoute() async {
        let h = await startedHarness()
        let destination = DriveTestRoad.point(east: 10_000)
        h.fetcher.respond = { origin, target in
            let direct = NavigationEngine.haversineDistance(from: target, to: destination) < 1
            return [DriveTestRoad.fetched(from: origin, to: target, seconds: direct ? 400 : 4_000)]
        }
        h.drive(from: 0, to: 260)
        leaveRoute(h, east: 273)
        h.session.offRouteFired(offRouteEvent(east: 273), engine: h.engine)
        await h.session.recoveryTask?.value

        #expect(h.session.drive?.plan.kind == .adhoc)
        #expect(h.spoken.last?.hasPrefix("Rerouting.") == true)
        #expect(h.engine.isNavigating)
    }

    @Test("GPS wanders off and back while the fetch is out: the route is left alone")
    func lateRecoveryIsNotApplied() async {
        let h = await startedHarness()
        h.drive(from: 0, to: 260)
        leaveRoute(h, east: 273)
        h.fetcher.onCall = {
            h.fetcher.onCall = nil
            h.drive(from: 286, to: 312)
        }
        h.session.offRouteFired(offRouteEvent(east: 273), engine: h.engine)
        await h.session.recoveryTask?.value

        #expect(h.session.drive?.plan.polyline.count == 101)
        #expect(h.session.recovery.rejoinTimes.isEmpty)
        #expect(h.spoken.isEmpty)
        #expect(h.session.guidance == .onRoute)
    }

    @Test("No signal: guidance holds, one line is spoken, and the retry waits its turn")
    func failedRecoveryHolds() async {
        let h = await startedHarness()
        h.fetcher.fails = true
        h.drive(from: 0, to: 260)
        leaveRoute(h, east: 273)
        h.session.offRouteFired(offRouteEvent(east: 273), engine: h.engine)
        await h.session.recoveryTask?.value
        let rounds = h.fetcher.calls.count

        #expect(h.spoken == [OffRouteRecoveryController.failureLine])
        #expect(h.session.guidance == .offRoute)
        for east in stride(from: 286.0, through: 520, by: 13) { leaveRoute(h, east: east) }
        #expect(h.fetcher.calls.count == rounds)
    }

    @Test("The new route's first turn is already behind the car: the second miss is caught within three fixes")
    func missRightAfterAReroute() async {
        let h = await startedHarness()
        h.drive(from: 0, to: 260)
        leaveRoute(h, east: 273)
        h.session.offRouteFired(offRouteEvent(east: 273), engine: h.engine)
        await h.session.recoveryTask?.value
        let rounds = h.fetcher.calls.count
        let restartedAt = h.clock.now

        for east in [400.0, 413, 426] {
            h.clock.advance(1)
            h.session.ingest(DriveTestRoad.fix(east: east, north: 900, at: h.clock.now))
        }
        await h.session.recoveryTask?.value
        #expect(h.fetcher.calls.count > rounds)
        #expect(h.clock.now.timeIntervalSince(restartedAt) < 12)
    }

    // MARK: - Trips

    private func leg(_ name: String, trip: UUID, index: Int, continuous: Bool, saved: Bool = true) -> TripLeg {
        TripLeg(
            context: DriveContext(
                commuteID: nil, direction: nil, tripID: trip,
                leg: TripLegInfo(tripName: "Errands", legIndex: index, totalLegs: 2),
                destinationName: name, destination: DriveTestRoad.point(east: 1_000),
                origin: nil, preferences: nil
            ),
            address: nil,
            savedPlan: saved ? DriveTestRoad.savedPlan(lengthMeters: 1_000) : nil,
            preferences: RoutePreferences(avoidsTolls: false, avoidsHighways: false),
            isContinuous: continuous
        )
    }

    private func tripHarness(continuous: Bool, secondLegSaved: Bool = true) async -> DriveHarness {
        let h = DriveHarness()
        let trip = UUID()
        h.store.legs = [
            leg("Stop 1", trip: trip, index: 1, continuous: continuous),
            leg("Stop 2", trip: trip, index: 2, continuous: continuous, saved: secondLegSaved),
        ]
        _ = await h.session.start(.trip(id: trip))
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        return h
    }

    @Test("Continuous trip, phone locked: the next leg starts by itself")
    func continuousTripAdvances() async {
        let h = await tripHarness(continuous: true)
        await h.session.autoAdvanceTask?.value

        #expect(h.session.phase == .active)
        #expect(h.session.drive?.context.destinationName == "Stop 2")
        #expect(h.activity == ["start:Stop 1", "end:legHandoff", "start:Stop 2"])
        #expect(h.store.savedDrives.isEmpty)
    }

    @Test("The next leg's route cannot be fetched: the trip waits for the driver and the Live Activity is cancelled")
    func failedAdvanceAsksTheDriver() async {
        let h = await tripHarness(continuous: true, secondLegSaved: false)
        await h.session.autoAdvanceTask?.value

        #expect(h.session.phase == .betweenLegs)
        #expect(h.session.awaitingNextLeg)
        #expect(h.session.drive == nil)
        #expect(h.session.tripArrival?.arrivedStopName == "Stop 1")
        #expect(h.activity.last == "end:cancelled")

        _ = h.session.end(.tripPaused)
        #expect(h.store.pausedTrips == 1)
        #expect(h.session.phase == .idle)
    }

    @Test("Manual trip: the leg stands down and the driver starts the next one")
    func manualTripWaits() async {
        let h = await tripHarness(continuous: false)
        #expect(h.session.awaitingNextLeg)
        #expect(h.session.drive == nil)
        #expect(h.activity.last == "end:arrived")

        await h.session.advanceLeg()
        #expect(h.session.phase == .active)
        #expect(h.session.drive?.context.destinationName == "Stop 2")
        #expect(!h.session.awaitingNextLeg)
    }

    @Test("Final stop: the trip ends with the arrival message")
    func finalStopCompletes() async {
        let h = await tripHarness(continuous: false)
        await h.session.advanceLeg()
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)

        #expect(h.session.phase == .idle)
        #expect(h.session.tripArrival?.tripCompleted == true)
        #expect(h.session.activeTripID == nil)
        #expect(h.activity.last == "end:arrived")
        #expect(h.store.pausedTrips == 0)
    }

    @Test("The active trip is deleted from the Trips list: the session ends the drive")
    func deletedTripEndsTheDrive() async {
        let h = DriveHarness()
        h.session.attach()
        let trip = UUID()
        h.store.legs = [leg("Stop 1", trip: trip, index: 1, continuous: true)]
        _ = await h.session.start(.trip(id: trip))

        h.mirror.endActiveTripSession()
        #expect(h.session.phase == .idle)
        #expect(h.session.drive == nil)
        #expect(h.store.pausedTrips == 0)
    }

    // MARK: - Resume

    @Test("App killed mid-drive and reopened: the same drive resumes with its trace")
    func killedDriveResumes() async {
        let first = await startedHarness()
        first.drive(from: 0, to: 780)
        let driveID = first.session.drive?.id

        let relaunched = DriveHarness(archive: first.archive)
        relaunched.clock.now = first.clock.now.addingTimeInterval(120)
        relaunched.session.resumeInterruptedDrive()

        #expect(relaunched.session.phase == .active)
        #expect(relaunched.session.drive?.id == driveID)
        #expect(relaunched.session.drive?.plan.polyline.count == 101)
        #expect(relaunched.session.drive?.plan.steps.count == 5)
        #expect(relaunched.session.drive?.context.destinationName == "Work")
        #expect(relaunched.spoken == ["Resuming navigation to Work."])

        let ended = relaunched.session.end(.userEnded)
        #expect(ended?.points.count == 61)
    }

    @Test("Reopened an hour later: the drive is not resumed and its trace is kept")
    func oldDriveIsFinalized() async {
        let first = await startedHarness()
        first.drive(from: 0, to: 780)

        let relaunched = DriveHarness(archive: first.archive)
        relaunched.clock.now = first.clock.now.addingTimeInterval(3_600)
        relaunched.session.resumeInterruptedDrive()

        #expect(relaunched.session.phase == .idle)
        #expect(relaunched.store.savedDrives.count == 1)
        #expect(relaunched.store.savedDrives[0].points.count == 61)
        #expect(relaunched.archive.load() == nil)
    }
}

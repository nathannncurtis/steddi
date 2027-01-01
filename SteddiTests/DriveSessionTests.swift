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

    /// Passes the turn at 273 m and keeps going on a street 150 m to the north until guidance notices.
    private func missTurn(_ h: DriveHarness) async {
        h.drive(from: 0, to: 260)
        h.drive(from: 273, to: 338, north: 150)
        await h.session.recoveryTask?.value
    }

    private func zone(east: Double, radius: Double = 200) -> ZoneSnapshot {
        ZoneSnapshot(
            id: UUID(), name: "School",
            geometry: .circle(center: DriveTestRoad.point(east: east), radiusMeters: radius), timeWindow: nil
        )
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
        #expect(h.activityUpdates == 24)
    }

    @Test("Fixes delivered by the location service reach the drive")
    func attachedFeed() async {
        let h = await startedHarness()
        h.session.attach()
        h.clock.advance(1)
        h.location.onFix?(DriveTestRoad.fix(east: 50, at: h.clock.now))
        #expect(h.engine.currentCoordinate != nil)
    }

    @Test("Normal turn: it is announced, passed, and the banner moves to the next one")
    func normalTurn() async {
        let h = await startedHarness()
        h.drive(from: 0, to: 1_980)
        #expect(h.guidanceSpeech.texts.contains { $0.contains("Street 2") })
        #expect(h.engine.instruction.contains("Street 2"))
        h.drive(from: 1_993, to: 2_200)
        #expect(h.engine.instruction == "Continue on Street 2")
        #expect(h.engine.upcomingManeuvers.first?.display.contains("Street 3") == true)
        h.drive(from: 2_213, to: 3_000)
        #expect(h.engine.instruction.contains("Street 3"))
        #expect(h.session.guidance == .onRoute)
        #expect(h.fetcher.calls.isEmpty)
    }

    @Test("Lost GPS: the driver is told, the speed is unknown, and guidance goes on when fixes return")
    func lostGPS() async {
        let h = await startedHarness()
        h.drive(from: 0, to: 650)
        #expect(h.session.locationHealth == .ok)
        h.location.state = .lost
        h.clock.advance(12)
        h.session.housekeep()
        #expect(h.session.locationHealth == .lost)
        #expect(h.engine.signal == .lost)
        #expect(h.engine.knownSpeedMph == nil)

        h.location.state = .ok
        h.drive(from: 819, to: 1_000)
        #expect(h.session.locationHealth == .ok)
        #expect(h.session.guidance == .onRoute)
        #expect((h.engine.navPose?.distanceAlongRoute ?? 0) > 950)
        #expect(h.fetcher.calls.isEmpty)
    }

    /// Drives like `DriveHarness.drive`, letting each answer about the live time come in.
    private func driveAnswered(_ h: DriveHarness, from start: Double, to end: Double) async {
        for east in stride(from: start, through: end, by: 13) {
            h.drive(from: east, to: east)
            await h.session.timeRefreshTask?.value
        }
    }

    @Test("Heavy traffic on a saved commute: the live time along the same road is in from the first fix")
    func liveTimeAtStart() async throws {
        let h = await startedHarness()
        h.liveSeconds = 1_800
        await driveAnswered(h, from: 0, to: 13)
        #expect(abs(h.engine.etaSeconds - 1_800) < 5)
        #expect(!h.session.lacksLiveTraffic)
        let asked = try #require(h.liveAsks.first)
        #expect(asked.line.last?.longitude == h.session.drive?.plan.polyline.last?.longitude)
        #expect(h.fetcher.calls.isEmpty)
    }

    @Test("With a live time in, it is asked for again every five minutes, and under a minute of change moves nothing")
    func liveTimeIsRefreshed() async {
        let h = await startedHarness()
        h.liveSeconds = 770
        await driveAnswered(h, from: 0, to: 3_887)
        #expect(h.liveAsks.count == 1)
        let before = h.engine.etaSeconds
        h.liveSeconds = before + 45
        await driveAnswered(h, from: 3_900, to: 3_900)
        #expect(h.liveAsks.count == 2)
        #expect(h.engine.etaSeconds < before + 10)

        h.liveSeconds = 600
        await driveAnswered(h, from: 3_913, to: 7_800)
        #expect(h.liveAsks.count == 3)
        #expect(abs(h.engine.etaSeconds - 600) < 5)
    }

    @Test("No live time: the label comes after ten seconds, and it is asked for after 15 and 30 seconds, then every minute")
    func noLiveTime() async throws {
        let h = await startedHarness()
        await driveAnswered(h, from: 0, to: 117)
        #expect(!h.session.lacksLiveTraffic)
        await driveAnswered(h, from: 130, to: 130)
        #expect(h.session.lacksLiveTraffic)
        await driveAnswered(h, from: 143, to: 1_950)
        let first = try #require(h.liveAsks.first?.at)
        #expect(h.liveAsks.map { Int($0.at.timeIntervalSince(first).rounded()) } == [0, 15, 30, 90, 150])

        h.liveSeconds = 1_500
        await driveAnswered(h, from: 1_963, to: 2_900)
        #expect(!h.session.lacksLiveTraffic)
        #expect(h.liveAsks.count == 6)
    }

    @Test("Reopened on a saved route that had no live time: the route is not compared with others")
    func resumedSavedRouteIsNotChecked() async {
        let first = await startedHarness()
        await driveAnswered(first, from: 0, to: 300)
        #expect(first.session.lacksLiveTraffic)
        #expect(first.archive.snapshot?.lacksLiveTraffic == false)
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

    @Test("A saved commute with its direction known asks for location too, and only when iOS never has")
    func savedCommuteAsksForLocation() async {
        let h = DriveHarness()
        h.useSavedCommute()
        #expect(await h.session.start(outbound).didStart)
        #expect(h.location.permissionRequests == 1)

        let asked = DriveHarness()
        asked.useSavedCommute()
        asked.location.wasNeverAsked = false
        #expect(await asked.session.start(outbound).didStart)
        #expect(asked.location.permissionRequests == 0)
    }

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

    @Test("Asking Siri for the commute during a drive: it says and shows why nothing starts")
    func startDuringADrive() async {
        let h = await startedHarness()
        h.session.attach()
        h.drive(from: 0, to: 650)
        h.commuteStarts.request(.firstActive, at: h.clock.now)
        h.session.drainPendingStarts()
        await h.session.pendingStartTask?.value
        #expect(h.spoken == ["You're still on a drive to Work. End it first."])
        #expect(h.session.failedStart?.failure == .underway(to: "Work"))
        #expect(h.session.failedStart?.request == nil)
        #expect(h.session.phase == .active)
    }

    @Test("No fresh position: the start fails and says why instead of routing from an old place")
    func startWithoutAFixFails() async {
        let h = DriveHarness()
        h.location.currentLocation = DriveTestRoad.fix(east: 0, at: h.clock.now.addingTimeInterval(-8 * 3600))
        let outcome = await h.session.start(
            .place(name: "Depot", coordinate: DriveTestRoad.point(east: 5_000), address: nil)
        )
        #expect(!outcome.didStart)
        #expect(h.session.failedStart?.failure == .noLocation)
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
        #expect(h.clearedAlerts.isEmpty)

        h.session.begin(plan: preview.routes[0].adhocPlan, context: preview.context)
        #expect(h.session.phase == .active)
        #expect(h.clearedAlerts.count == 1)
    }

    @Test("Leaving counts once the car has gone 500 m, at the time the drive began")
    func departureIsNotedOnTheRoad() async {
        let h = DriveHarness()
        h.useSavedCommute()
        let start = h.clock.now
        _ = await h.session.start(outbound)
        #expect(h.clearedAlerts.count == 1)
        h.drive(from: 0, to: 450)
        #expect(h.store.departures.isEmpty)
        h.drive(from: 460, to: 1_500)
        #expect(h.store.departures.map(\.direction) == [.originToDestination])
        #expect(h.store.departures.first?.start == start)
    }

    @Test("From a store off the route, the first turn is the way out of there, with no reroute and no buzz")
    func startsFromAStore() async throws {
        let h = DriveHarness()
        h.useSavedCommute()
        let routeID = try #require(h.store.commute?.savedPlan?.savedRouteID)
        h.location.currentLocation = DriveTestRoad.fix(east: 4_000, north: 400, speed: 0, at: h.clock.now)
        #expect(await h.session.start(.commute(id: nil, direction: .originToDestination)).didStart)

        let plan = try #require(h.session.drive?.plan)
        let first = try #require(plan.polyline.first)
        #expect(DriveGeometry.meters(first, DriveTestRoad.point(east: 4_000, north: 400)) < 1)
        #expect(plan.savedRouteID == routeID)
        #expect(plan.steps.first?.instruction == "Turn right onto Detour Road")
        // The stretch already behind the car is not in the time: about 6 of the 10 km are left.
        #expect((plan.expectedTravelTime ?? 0) < 650)
        #expect(h.fetcher.calls.allSatisfy { $0.destination.longitude > DriveTestRoad.point(east: 4_200).longitude })
        #expect(h.session.guidance == .onRoute)
        #expect(h.spoken.isEmpty && h.haptics.isEmpty)
    }

    @Test("With no way out of there known, the drive starts without showing the route's far first turn")
    func startsFromAStoreWithNoAnswer() async throws {
        let h = DriveHarness()
        h.useSavedCommute()
        h.fetcher.fails = true
        h.location.currentLocation = DriveTestRoad.fix(east: 4_000, north: 400, speed: 0, at: h.clock.now)
        #expect(await h.session.start(.commute(id: nil, direction: .originToDestination)).didStart)
        #expect(h.session.guidance == .offRoute)
        h.clock.advance(1)
        h.session.ingest(DriveTestRoad.fix(east: 4_000, north: 400, speed: 0, at: h.clock.now))
        #expect(h.session.guidance == .offRoute)
        #expect(h.spoken.isEmpty && h.haptics.isEmpty)
        #expect(!h.guidanceSpeech.texts.contains { $0.contains("Street") })
    }

    @Test("On the saved road or near its beginning the drive starts at once")
    func startsOnTheRoad() async {
        for (east, north) in [(4_000.0, 10.0), (0, 140)] {
            let h = DriveHarness()
            h.useSavedCommute()
            h.location.currentLocation = DriveTestRoad.fix(east: east, north: north, speed: 0, at: h.clock.now)
            _ = await h.session.start(.commute(id: nil, direction: .originToDestination))
            #expect(h.fetcher.calls.isEmpty)
            #expect(h.session.drive?.plan.polyline.count == 101)
        }
    }

    @Test("A start by voice names the drive once; a start by touch says nothing")
    func saysWhatStarted() async {
        let h = DriveHarness()
        h.useSavedCommute()
        // The next turn from here is 1,000 m ahead, and half of the 15 minutes is behind the car.
        h.placeFreshFix(east: 5_000)
        h.commuteStarts.request(.firstActive, at: h.clock.now)
        h.session.drainPendingStarts()
        await h.session.pendingStartTask?.value
        #expect(h.spoken == ["Starting your drive to Work, about 8 minutes."])

        let touched = DriveHarness()
        touched.useSavedCommute()
        touched.placeFreshFix(east: 5_000)
        _ = await touched.session.start(.commute(id: nil, direction: nil))
        #expect(touched.spoken.isEmpty)
    }

    @Test("With the first turn close, the turn is said instead of the drive's name")
    func closeFirstTurn() async {
        let h = DriveHarness()
        h.useSavedCommute()
        h.placeFreshFix(east: 5_900)
        h.commuteStarts.request(.firstActive, at: h.clock.now)
        h.session.drainPendingStarts()
        await h.session.pendingStartTask?.value
        #expect(h.session.phase == .active)
        #expect(h.spoken.isEmpty)
    }

    @Test("Ending a commute on the way tells the store where, and arriving tells it the drive is done")
    func endingsReachTheStore() async throws {
        let h = await startedHarness()
        h.drive(from: 0, to: 4_000)
        _ = h.session.end(.userEnded)
        let ended = try #require(h.store.endings.first)
        #expect(!ended.arrived && h.store.endings.count == 1)
        #expect(h.store.begun == [.originToDestination])
        #expect(ended.endedAt.timeIntervalSince(ended.startedAt) > 300)
        let end = try #require(ended.end)
        #expect(DriveGeometry.meters(end, DriveTestRoad.point(east: 4_000)) < 50)
    }

    @Test("Starting a paused commute by voice says it is paused")
    func pausedCommute() async {
        let h = DriveHarness()
        h.store.isPaused = true
        h.commuteStarts.request(.firstActive, at: h.clock.now)
        h.session.drainPendingStarts()
        await h.session.pendingStartTask?.value
        #expect(h.session.failedStart?.failure == .paused)
        #expect(h.spoken == ["Your commute is paused. Turn it on in Steddi."])
    }

    @Test("At work, the widget is asked for the time of the drive home, once")
    func wayBackAfterArrival() async {
        let h = DriveHarness()
        h.useSavedCommute(lengthMeters: 1_000)
        _ = await h.session.start(outbound)
        h.drive(from: 0, to: 950)
        #expect(h.waysBack.isEmpty)
        h.arrive(lengthMeters: 1_000)
        h.session.end(.userEnded)
        #expect(h.waysBack == [.originToDestination])
    }

    private func previewed(_ h: DriveHarness) async {
        h.placeFreshFix()
        h.store.commute = CommuteStart(
            context: h.commuteContext(), address: nil, savedPlan: nil, skipsPreview: false,
            preferences: RoutePreferences(avoidsTolls: false, avoidsHighways: false)
        )
        if case .needsPreview(let preview) = await h.session.start(outbound, preview: .whenCommuteAsks) {
            h.session.showPreview(preview)
        }
    }

    @Test("A drive started in the car closes the route left open on the phone")
    func driveClosesPreview() async {
        let h = DriveHarness()
        await previewed(h)
        #expect(h.session.openPreview != nil)
        h.useSavedCommute()
        _ = await h.session.start(outbound)
        #expect(h.session.phase == .active)
        #expect(h.session.openPreview == nil)
    }

    @Test("The car shows the phone's open route only while it is recent and begins where the car is")
    func previewForCar() async {
        let h = DriveHarness()
        await previewed(h)
        #expect(h.session.previewForCar?.id == h.session.openPreview?.id)
        #expect(h.session.previewForCar != nil)
        h.placeFreshFix(east: 400)
        #expect(h.session.previewForCar == nil)
        h.placeFreshFix(east: 200)
        #expect(h.session.previewForCar != nil)
        h.clock.advance(31 * 60)
        #expect(h.session.previewForCar == nil)
    }

    @Test("Asked to start while driving: the driver hears why nothing changes, and the drive goes on")
    func startWhileDriving() async {
        let h = DriveHarness()
        h.useSavedCommute()
        _ = await h.session.start(outbound)
        let drive = h.session.drive?.id
        h.commuteStarts.request(.firstActive, at: h.clock.now)
        h.session.drainPendingStarts()
        await h.session.pendingStartTask?.value
        #expect(h.spoken == ["You're still on a drive to Work. End it first."])
        #expect(h.session.drive?.id == drive)
    }

    @Test("A page counts as half filled in until its last form is closed")
    func openForms() {
        let forms = OpenForms()
        #expect(!forms.isOpen)
        forms.opened()
        forms.opened()
        forms.closed()
        #expect(forms.isOpen)
        forms.closed()
        forms.closed()
        #expect(!forms.isOpen)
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

    @Test("Siri start with nothing to say which way: the driver is asked, and the answer starts the drive")
    func unclearDirectionAsks() async throws {
        let h = DriveHarness()
        h.useSavedCommute()
        let commuteID = UUID()
        h.store.commute?.question = DriveDirectionQuestion(
            commuteID: commuteID, commuteName: "Work run",
            choices: [
                .init(direction: .originToDestination, destinationName: "Work"),
                .init(direction: .destinationToOrigin, destinationName: "Home"),
            ]
        )
        h.commuteStarts.request(.firstActive, at: h.clock.now)
        h.session.drainPendingStarts()
        await h.session.pendingStartTask?.value

        #expect(h.session.phase == .idle)
        #expect(h.clearedAlerts.isEmpty)
        let question = try #require(h.session.directionQuestion)
        #expect(question.choices.map(\.destinationName) == ["Work", "Home"])

        h.store.commute?.question = nil
        _ = await h.session.start(.commute(id: question.commuteID, direction: .originToDestination))
        #expect(h.session.phase == .active)
        #expect(h.session.directionQuestion == nil)
    }

    @Test("A slow commute shows minutes over the usual time; with no usual time known it shows none")
    func usualTimeReachesTheLiveActivity() async {
        let known = DriveHarness()
        known.useSavedCommute()
        known.placeFreshFix()
        known.store.usual = 300
        _ = await known.session.start(.commute(id: nil, direction: .originToDestination))
        await driveAnswered(known, from: 0, to: 130)
        #expect(known.usualDelta == nil)
        known.liveSeconds = 1_200
        await driveAnswered(known, from: 143, to: 300)
        #expect((known.usualDelta ?? 0) >= 14)

        let unknown = await startedHarness()
        unknown.drive(from: 0, to: 130)
        #expect(unknown.activityUpdates > 0)
        #expect(unknown.usualDelta == nil)
    }

    @Test("Minutes over the usual time stay put on the edge between two numbers")
    func usualTimeIsSteady() {
        #expect(DriveSession.usualDelta(seconds: 205, shown: nil) == 3)
        #expect(DriveSession.usualDelta(seconds: 215, shown: 3) == 3)
        #expect(DriveSession.usualDelta(seconds: 205, shown: 4) == 4)
        #expect(DriveSession.usualDelta(seconds: 225, shown: 3) == 4)
        #expect(DriveSession.usualDelta(seconds: 60, shown: 3) == 1)
    }

    @Test("Switching to another saved route compares with that route's usual time, or with none")
    func usualTimeFollowsTheRoute() async throws {
        let h = DriveHarness()
        h.useSavedCommute()
        h.placeFreshFix()
        h.liveSeconds = 1_200
        let routeID = try #require(h.store.commute?.savedPlan?.savedRouteID)
        h.store.usualByRoute[routeID] = 300
        _ = await h.session.start(outbound)
        await driveAnswered(h, from: 0, to: 52)
        #expect(h.usualDelta != nil)

        let other = UUID()
        h.store.savedPlans[other] = DriveTestRoad.savedPlan(routeID: other)
        #expect(h.session.switchRoute(to: other))
        await driveAnswered(h, from: 65, to: 117)
        #expect(h.usualDelta == nil)
    }

    @Test("Reopened mid-commute: the usual time is looked up from where the drive began")
    func resumedDriveKeepsItsStart() async throws {
        let first = await startedHarness()
        first.drive(from: 0, to: 780)

        let relaunched = DriveHarness(relaunching: first)
        relaunched.clock.now = first.clock.now.addingTimeInterval(60)
        relaunched.placeFreshFix(east: 780)
        relaunched.session.resumeInterruptedDrive()

        let start = try #require(relaunched.store.usualStarts.first)
        #expect(abs(start.longitude - DriveTestRoad.point(east: 0).longitude) < 0.0001)
    }

    @Test("A drive that avoids tolls still does after it is reopened")
    func resumedDriveKeepsItsChoices() {
        let first = DriveHarness()
        first.placeFreshFix()
        var context = first.commuteContext()
        context.preferences = RoutePreferences(avoidsTolls: true, avoidsHighways: false)
        first.session.begin(plan: DriveTestRoad.savedPlan(), context: context)
        first.drive(from: 0, to: 780)

        let relaunched = DriveHarness(relaunching: first)
        relaunched.clock.now = first.clock.now.addingTimeInterval(60)
        relaunched.placeFreshFix(east: 780)
        relaunched.session.resumeInterruptedDrive()
        #expect(relaunched.session.drive?.context.preferences?.avoidsTolls == true)
        #expect(relaunched.session.drive?.context.preferences?.avoidsHighways == false)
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

    @Test("A saved route through a no-go zone gives way to a road around it")
    func savedRouteAroundZone() async {
        let h = DriveHarness()
        h.placeFreshFix()
        h.useSavedCommute()
        h.store.zoneList = [zone(east: 5_000)]
        h.fetcher.respond = { origin, target in
            var around = DriveTestRoad.fetched(from: origin, to: target, seconds: 900)
            around.polyline = [origin, DriveTestRoad.point(east: 5_000, north: 1_500), target]
            return [DriveTestRoad.fetched(from: origin, to: target, seconds: 700), around]
        }
        _ = await h.session.start(outbound)
        #expect(h.session.drive?.plan.kind == .adhoc)
        #expect(h.session.drive?.plan.polyline.count == 3)
        #expect(h.session.zoneWarning == nil)
        #expect(h.session.drive?.plan.zoneNote?.label == "Avoiding School")
        #expect(h.spoken == ["Going around School, about 3 minutes longer."])

        h.session.end(.userEnded)
        h.placeFreshFix()
        _ = await h.session.start(outbound)
        #expect(h.session.drive?.plan.zoneNote?.label == "Avoiding School")
        #expect(h.spoken.count == 1)
    }

    private func answerLate(_ h: DriveHarness) {
        h.placeFreshFix()
        h.useSavedCommute()
        h.store.zoneList = [zone(east: 5_000)]
        h.fetcher.delay = .seconds(4)
        h.fetcher.respond = { origin, target in
            var around = DriveTestRoad.fetched(from: origin, to: target, seconds: 900)
            around.polyline = [origin, DriveTestRoad.point(east: 5_000, north: 1_500), target]
            return [DriveTestRoad.fetched(from: origin, to: target, seconds: 700), around]
        }
    }

    @Test("A slow answer does not hold the start: the saved route begins, and a clear road found while still parked replaces it")
    func wayAroundFoundWhileParked() async {
        let h = DriveHarness()
        answerLate(h)
        _ = await h.session.start(outbound)
        #expect(h.session.drive?.plan.isSaved == true)
        #expect(h.session.zoneWarning == nil)
        #expect(h.spoken.isEmpty)

        await h.session.wayAroundTask?.value
        #expect(h.session.drive?.plan.kind == .adhoc)
        #expect(h.guidanceSpeech.texts.contains("Going around School"))
        #expect(h.session.zoneWarning == nil)

        h.drive(from: 0, to: 600)
        #expect(h.session.drive?.plan.kind == .adhoc)
    }

    @Test("A clear road that leaves where the car already is comes too late: the saved route stays and its zone is named")
    func wayAroundFoundTooLate() async {
        let h = DriveHarness()
        answerLate(h)
        _ = await h.session.start(outbound)
        let search = h.session.wayAroundTask
        h.drive(from: 0, to: 200)
        await search?.value
        #expect(h.session.drive?.plan.isSaved == true)
        #expect(h.session.zoneWarning == "Your route goes through School")
        #expect(h.spoken == ["Your route goes through School."])
    }

    @Test("Still looking half a mile before the zone: the looking ends and the zone is named")
    func wayAroundGivesUp() async {
        let h = DriveHarness()
        answerLate(h)
        _ = await h.session.start(outbound)
        let search = h.session.wayAroundTask
        h.drive(from: 0, to: 3_900)
        #expect(h.spoken.isEmpty)
        h.drive(from: 3_913, to: 4_100)
        #expect(h.spoken == ["Your route goes through School."])
        await search?.value
        #expect(h.session.drive?.plan.isSaved == true)
        #expect(h.spoken.count == 1)
    }

    @Test("The road given around a zone is still known for what it is when the drive is saved, also after an app kill")
    func zoneDetourIsKept() async throws {
        let h = DriveHarness()
        h.placeFreshFix()
        h.useSavedCommute()
        h.store.zoneList = [zone(east: 5_000)]
        h.fetcher.respond = { origin, target in
            var around = DriveTestRoad.fetched(from: origin, to: target, seconds: 900)
            around.polyline = [origin, DriveTestRoad.point(east: 5_000, north: 1_500), target]
            return [DriveTestRoad.fetched(from: origin, to: target, seconds: 700), around]
        }
        _ = await h.session.start(outbound)
        let detour = try #require(h.session.drive?.zoneDetour)
        #expect(detour.lastingZones.map(\.name) == ["School"])
        #expect(h.archive.snapshot?.zoneDetour == detour)
        h.drive(from: 0, to: 150)
        _ = h.session.end(.userEnded)
        #expect(h.store.offeredDetours == [detour])
    }

    @Test("A road around a zone from newer routes on an open route choice is known for what it is too")
    func zoneDetourFromNewerRoutes() async throws {
        let h = DriveHarness()
        h.placeFreshFix()
        h.store.commute = CommuteStart(
            context: h.commuteContext(), address: nil, savedPlan: nil, skipsPreview: false,
            preferences: RoutePreferences(avoidsTolls: false, avoidsHighways: false)
        )
        h.store.zoneList = [zone(east: 5_000)]
        func answer(north: Double) {
            h.fetcher.respond = { origin, target in
                var around = DriveTestRoad.fetched(from: origin, to: target, seconds: 900)
                around.polyline = [origin, DriveTestRoad.point(east: 5_000, north: north), target]
                return [DriveTestRoad.fetched(from: origin, to: target, seconds: 700), around]
            }
        }
        answer(north: 1_500)
        guard case .needsPreview(let old) = await h.session.start(outbound, preview: .always) else {
            Issue.record("expected the route screen")
            return
        }
        h.clock.advance(DrivePreview.oldSeconds)
        h.placeFreshFix()
        answer(north: 1_800)
        let newer = try #require(await h.session.newerPreview(than: old))
        h.session.begin(plan: newer.routes[0].adhocPlan, context: newer.context)
        let detour = try #require(h.session.drive?.zoneDetour)
        #expect(detour.begins(with: newer.routes[0].polyline))
        #expect(detour.lastingZones.map(\.name) == ["School"])
    }

    @Test("A saved route that no zone blocks carries no such note")
    func noZoneNoDetour() async {
        let h = await startedHarness()
        #expect(h.session.drive?.zoneDetour == nil)
        #expect(h.archive.snapshot?.zoneDetour == nil)
    }

    @Test("No signal and a no-go zone on the saved route: it is driven as saved and the zone is named")
    func savedRouteThroughZoneOffline() async {
        let h = DriveHarness()
        h.placeFreshFix()
        h.useSavedCommute()
        h.store.zoneList = [zone(east: 5_000)]
        h.fetcher.fails = true
        let outcome = await h.session.start(outbound)
        #expect(outcome.didStart)
        #expect(h.session.drive?.plan.isSaved == true)
        #expect(h.session.zoneWarning == "Your route goes through School")
        #expect(h.spoken == ["Your route goes through School."])
    }

    @Test("Canceled while a saved route with a zone waits for a position: nothing starts")
    func cancelDuringPositionWait() async {
        let h = DriveHarness()
        h.useSavedCommute()
        h.store.zoneList = [zone(east: 5_000)]
        h.location.onWait = { [unowned h] in _ = h.session.end(.userEnded) }
        let outcome = await h.session.start(outbound)
        #expect(!outcome.didStart)
        #expect(h.session.phase == .idle)
        #expect(h.session.drive == nil)
        #expect(h.clearedAlerts.isEmpty)
        #expect(h.spoken.isEmpty)
    }

    @Test("A trip ended while the next stop's route waits for a position: nothing starts")
    func endTripDuringPositionWait() async {
        let h = await tripHarness(continuous: false)
        h.store.zoneList = [zone(east: 500)]
        h.location.onWait = { [unowned h] in _ = h.session.end(.userEnded) }
        await h.session.advanceLeg()
        #expect(h.session.phase == .idle)
        #expect(h.session.drive == nil)
        #expect(h.activity.filter { $0.hasPrefix("start") } == ["start:Stop 1"])
    }

    @Test("A no-go zone is named for a few seconds at the start, and once more just before it")
    func zoneIsNamedWhereItMatters() async throws {
        let h = DriveHarness()
        h.useSavedCommute()
        h.store.zoneList = [zone(east: 4_000)]
        h.fetcher.fails = true
        func lines() -> [String] { h.guidanceSpeech.texts.filter { $0.hasSuffix("your route goes through School") } }
        _ = await h.session.start(outbound)
        #expect(h.session.zoneWarning == "Your route goes through School")
        h.drive(from: 0, to: 300)
        #expect(h.session.zoneWarning == nil)
        #expect(lines().isEmpty)

        h.drive(from: 313, to: 2_700)
        #expect(h.session.zoneWarning == "Your route goes through School")
        #expect(h.session.zoneAhead?.name == "School")
        #expect(lines().count == 1)
        #expect(lines().first?.hasPrefix("In ") == true)

        let key = try #require(h.session.zoneAhead?.key)
        h.guidanceSpeech.onPromptLost?(key)
        h.drive(from: 2_713, to: 3_000)
        #expect(lines().count == 2)
        #expect(h.session.zoneWarning == nil)
        #expect(h.session.zoneAhead == nil)

        h.drive(from: 3_013, to: 4_400)
        #expect(lines().count == 2)
        #expect(h.spoken == ["Your route goes through School."])
    }

    @Test("The second morning the start line is shown without being spoken")
    func zoneIsSpokenOncePerCommute() async {
        let h = DriveHarness()
        h.useSavedCommute()
        h.store.zoneList = [zone(east: 5_000)]
        h.fetcher.fails = true
        _ = await h.session.start(outbound)
        h.session.end(.userEnded)
        _ = await h.session.start(outbound)
        #expect(h.session.zoneWarning == "Your route goes through School")
        #expect(h.spoken == ["Your route goes through School."])
    }

    @Test("A new route after a missed turn that still enters a zone already named does not name it again")
    func rerouteThroughZone() async {
        let h = DriveHarness()
        h.useSavedCommute()
        h.store.zoneList = [zone(east: 5_000)]
        h.fetcher.fails = true
        _ = await h.session.start(outbound)
        h.fetcher.fails = false
        await missTurn(h)
        #expect(h.wiring.rewarmed == 1)
        #expect(h.session.zoneWarning == nil)
        h.drive(from: 351, to: 455, north: 150)
        #expect(h.guidanceSpeech.texts.contains { $0.contains("Detour Road") })
        #expect(!h.guidanceSpeech.texts.contains { $0.contains("School") })
        #expect(h.spoken == ["Your route goes through School."])
    }

    @Test("A new route after a missed turn that enters a zone the old one did not names it after the turn")
    func rerouteIntoZone() async {
        let h = DriveHarness()
        h.useSavedCommute()
        h.store.zoneList = [ZoneSnapshot(
            id: UUID(), name: "School",
            geometry: .circle(center: DriveTestRoad.point(east: 700, north: 200), radiusMeters: 120), timeWindow: nil
        )]
        h.fetcher.respond = { origin, target in
            var route = DriveTestRoad.fetched(from: origin, to: target)
            route.polyline = [origin, DriveTestRoad.point(east: 800, north: 150), target]
            return [route]
        }
        _ = await h.session.start(outbound)
        #expect(h.session.zoneWarning == nil)
        await missTurn(h)
        #expect(h.session.zoneWarning == "Your route goes through School")
        h.drive(from: 351, to: 455, north: 150)
        #expect(h.spoken.isEmpty)
        let turn = h.guidanceSpeech.texts.lastIndex { $0.contains("Detour Road") }
        let zone = h.guidanceSpeech.texts.firstIndex(of: "Your route goes through School.")
        #expect(turn != nil && zone != nil && (turn ?? 0) < (zone ?? 0))
        #expect(!h.guidanceSpeech.texts.contains { $0.contains("your route goes through") })
    }

    @Test("Every road Apple offers crosses the zone: the way around leads the choices, and the marked road is not warned of again")
    func detourAroundZone() async {
        let h = DriveHarness()
        h.placeFreshFix()
        h.store.zoneList = [zone(east: 2_500)]
        let outcome = await h.session.start(
            .place(name: "Depot", coordinate: DriveTestRoad.point(east: 5_000), address: nil), preview: .always
        )
        guard case .needsPreview(let preview) = outcome else {
            Issue.record("expected the route choices, got \(outcome)")
            return
        }
        #expect(h.session.phase == .idle)
        #expect(!h.fetcher.detours.isEmpty)
        #expect(preview.routes.map(\.zoneNote?.label) == ["Avoiding School", "Goes through School"])
        #expect(preview.routes[0].polyline.count >= 3)

        h.session.begin(plan: preview.routes[1].adhocPlan, context: preview.context)
        #expect(h.session.zoneWarning == "Your route goes through School")
        #expect(h.spoken.isEmpty)
    }

    @Test("No way around in time: the choices still come, marked")
    func noDetourStillPreviews() async {
        let h = DriveHarness()
        h.placeFreshFix()
        h.store.zoneList = [zone(east: 2_500)]
        h.fetcher.detoursFail = true
        let outcome = await h.session.start(
            .place(name: "Depot", coordinate: DriveTestRoad.point(east: 5_000), address: nil), preview: .always
        )
        guard case .needsPreview(let preview) = outcome else {
            Issue.record("expected the route choices, got \(outcome)")
            return
        }
        #expect(preview.routes.map(\.zoneNote?.label) == ["Goes through School"])
    }

    @Test("Each route on the route screen says whether it goes through the zone or around it")
    func previewNamesZones() async {
        let h = DriveHarness()
        h.placeFreshFix()
        h.store.zoneList = [zone(east: 2_500)]
        h.fetcher.respond = { origin, target in
            var around = DriveTestRoad.fetched(from: origin, to: target, seconds: 900)
            around.polyline = [origin, DriveTestRoad.point(east: 2_500, north: 1_500), target]
            return [DriveTestRoad.fetched(from: origin, to: target, seconds: 400), around]
        }
        let depot = DriveStartRequest.place(name: "Depot", coordinate: DriveTestRoad.point(east: 5_000), address: nil)
        guard case .needsPreview(let preview) = await h.session.start(depot, preview: .always) else {
            Issue.record("expected the route screen")
            return
        }
        #expect(preview.labels(for: 0) == ["Avoiding School"])
        #expect(preview.labels(for: 1) == ["Goes through School"])
        #expect(preview.passesThroughZone(1))

        h.store.zoneList = []
        guard case .needsPreview(let plain) = await h.session.start(depot, preview: .always) else {
            Issue.record("expected the route screen")
            return
        }
        #expect(plain.labels(for: 0).isEmpty)
    }

    // MARK: - End and saving

    @Test("Saved data that would not open: the drive's recording is kept, and the next good launch stores it")
    func driveWithClosedSavedData() async {
        func recordings(_ h: DriveHarness) -> Int { h.traceFiles.filter { $0.hasSuffix(".jsonl") }.count }
        let first = DriveHarness(storeIsTemporary: true)
        first.useSavedCommute()
        _ = await first.session.start(outbound)
        first.drive(from: 0, to: 650)
        #expect(first.session.end(.userEnded)?.recordID == nil)
        #expect(recordings(first) == 1)

        let stillClosed = DriveHarness(relaunching: first, storeIsTemporary: true)
        stillClosed.session.resumeInterruptedDrive()
        #expect(recordings(stillClosed) == 1)

        let opened = DriveHarness(relaunching: stillClosed)
        opened.session.resumeInterruptedDrive()
        #expect(opened.records.count == 1)
        #expect(opened.records.first?.rawGPSPoints.count == 51)
        #expect(recordings(opened) == 0)
    }

    @Test("Nothing tells the driver to close the app during a drive")
    func closedSavedDataInTheCar() {
        #expect(!SavedDataWords.carDetail(isDriving: true).contains("Close"))
        #expect(SavedDataWords.carDetail(isDriving: false).contains("open it again"))
    }

    @Test("End from CarPlay or the companion mid-drive saves the drive")
    func endSavesTheDrive() async {
        let h = await startedHarness()
        h.drive(from: 0, to: 650)
        let ended = h.session.end(.userEnded)
        #expect(ended?.points.count == 51)
        #expect(ended?.completed == false)
        #expect(h.records.count == 1)
        #expect(h.records.first?.id == ended?.recordID)
        #expect(h.records.first?.rawGPSPoints.count == 51)
        #expect(h.traceFiles.isEmpty)
        #expect(h.archive.load() == nil)
        #expect(h.activity.last == "end:cancelled")
        #expect(h.session.phase == .idle)
        #expect(!h.mirror.isNavigating)
        #expect(!h.location.navigationMode)
        #expect(h.screenAwake.last == false)
        #expect(h.wiring.cancelled == 1)
    }

    @Test("Arrive, look for a space and park: map, exact position and a lit screen stay until then, and the drive ends at the door")
    func arrivalSavesOnce() async {
        let h = await startedHarness(lengthMeters: 1_000)
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        #expect(h.session.phase == .arrived)
        #expect(h.activity.last == "arrived")
        h.drive(from: 1_000, to: 1_040, speed: 4)
        h.stand(at: 1_042, seconds: 30)
        #expect(!h.session.isParked)
        #expect(h.screenAwake.last == true)
        #expect(h.location.navigationMode && !h.location.isEased)
        #expect(h.records.isEmpty)
        #expect(h.routeSavePrompts.isEmpty)

        h.stand(at: 1_042, seconds: 35)
        #expect(h.session.isParked)
        #expect(h.session.phase == .arrived)
        #expect(h.records.count == 1)
        #expect(h.records.first?.completed == true)
        #expect(h.screenAwake.last == false)
        #expect(h.location.isEased)

        h.clock.advance(65 * 60)
        h.session.ingest(DriveTestRoad.fix(east: 996, speed: 0, at: h.clock.now))
        let ended = h.session.end(.userEnded)
        #expect(h.records.count == 1)
        #expect(h.records.first?.id == ended?.recordID)
        #expect((h.records.first?.totalDurationSeconds ?? .infinity) < 120)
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
        #expect(h.records.count == 1)
        #expect(h.records.first?.id == oldID)
    }

    @Test("An arrived drive ends itself after ten minutes")
    func arrivedDriveTimesOut() async {
        let h = await startedHarness(lengthMeters: 1_000)
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        h.clock.advance(601)
        h.session.housekeep()
        #expect(h.session.phase == .idle)
        #expect(h.session.drive == nil)
    }

    @Test("Someone is dropped off: the drive closes by itself half a kilometer on, and only the reminder asks")
    func dropOff() async {
        let h = DriveHarness()
        h.useSavedCommute(lengthMeters: 1_000)
        h.store.wantsRoute = true
        _ = await h.session.start(outbound)
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        h.stand(at: 996, seconds: 12, every: 1)
        h.drive(from: 1_010, to: 1_480)
        #expect(h.session.phase == .arrived)
        h.drive(from: 1_493, to: 1_520)
        #expect(h.session.phase == .idle)
        #expect(!h.session.wasEndedByDriver)
        #expect(h.session.routeSaveOffer == nil)
        #expect(h.routeSavePrompts.count == 1)
    }

    @Test("A lap around the block without stopping keeps the map, up to half a mile")
    func lapAroundTheBlock() async {
        let h = await startedHarness(lengthMeters: 1_000)
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        h.drive(from: 1_010, to: 1_700)
        #expect(h.session.phase == .arrived)
        #expect(h.fetcher.calls.isEmpty)
        h.drive(from: 1_713, to: 1_820)
        #expect(h.session.phase == .idle)
    }

    /// Drives 1,000 m to a place and 153 m past its entrance, with a way around the block to be found.
    private func missedEntrance(stopping: Bool = false) async -> DriveHarness {
        let h = DriveHarness()
        h.placeFreshFix()
        _ = await h.session.start(.place(
            name: "Bakery", coordinate: DriveTestRoad.point(east: 1_000), address: nil
        ))
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        if stopping { h.stand(at: 1_005, seconds: 12, every: 1) }
        h.guidanceSpeech.clear()
        h.fetcher.respond = { origin, _ in
            let corners = [
                origin, DriveTestRoad.point(east: 1_500), DriveTestRoad.point(east: 1_500, north: 200),
                DriveTestRoad.point(east: 1_000, north: 200), DriveTestRoad.point(east: 1_000),
            ]
            let streets = ["", "Turn left onto North Street", "Turn left onto West Street",
                           "Turn left onto South Street", "Arrive at your destination"]
            return [FetchedRoute(
                polyline: corners,
                steps: zip(streets, corners).enumerated().map { index, step in
                    NavStep(
                        instruction: step.0, distance: index == 0 ? 0 : 250, coordinate: step.1,
                        maneuverSymbol: index == 4 ? "flag.fill" : "arrow.turn.up.left"
                    )
                },
                expectedTravelTime: 120, distance: 1_200, name: "North Street", mkRoute: nil
            )]
        }
        h.drive(from: 1_010, to: 1_160)
        await h.session.wayBackTask?.value
        return h
    }

    @Test("Past the entrance of a new place: the way back is given, and it arrives again at the door")
    func wayBack() async {
        let h = await missedEntrance()
        #expect(h.fetcher.calls.count == 2)
        #expect(h.session.phase == .active)
        #expect(h.activity.last == "start:Bakery")
        h.drive(from: 1_166, to: 1_320)
        #expect(h.guidanceSpeech.texts.first?.hasPrefix("To get back, in ") == true)
        #expect(h.guidanceSpeech.texts.first?.hasSuffix(" turn left onto North Street") == true)
        #expect(h.guidanceSpeech.texts.dropFirst().allSatisfy { !$0.contains("To get back") })

        h.stand(at: 1_060, seconds: 12, every: 1)
        #expect(h.session.phase == .arrived)
        h.drive(from: 1_070, to: 1_300)
        #expect(h.session.phase == .arrived)
        #expect(h.fetcher.calls.count == 2)
    }

    @Test("The way back is ignored: half a mile on, the drive closes as one that arrived")
    func wayBackIgnored() async {
        let h = await missedEntrance()
        h.drive(from: 1_166, to: 1_830)
        #expect(h.session.phase == .idle)
        #expect(h.records.count == 1)
        #expect(h.records.first?.completed == true)
        #expect(h.spoken.isEmpty)
    }

    @Test("Stopped at the door and driving on is a drop-off, not a missed entrance")
    func noWayBackAfterStopping() async {
        let h = await missedEntrance(stopping: true)
        #expect(h.fetcher.calls.count == 1)
        #expect(h.session.phase == .arrived)
    }

    @Test("Stopped at a light one street short: the arrival goes away when the car drives on, and comes again at the door")
    func arrivedAtALight() async {
        let h = DriveHarness()
        h.useSavedCommute(lengthMeters: 1_000)
        h.store.commute?.context.destination = DriveTestRoad.point(east: 1_200)
        _ = await h.session.start(outbound)
        h.drive(from: 0, to: 890)
        h.stand(at: 895, north: 40, seconds: 12, every: 1)
        #expect(h.session.phase == .arrived)
        h.guidanceSpeech.clear()
        h.drive(from: 900, to: 940)
        #expect(h.session.phase == .active)
        #expect(!h.engine.hasArrived)
        #expect(h.spoken.isEmpty)
        #expect(!h.guidanceSpeech.texts.contains { $0.contains("arrived") })
        h.drive(from: 953, to: 990)
        #expect(h.session.phase == .arrived)
        _ = h.session.end(.userEnded)
        #expect(h.records.count == 1)
    }

    @Test("The car's screen goes off after arriving: parked at once")
    func carLeavesAfterArriving() async {
        let h = await startedHarness(lengthMeters: 1_000)
        h.session.carConnected()
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        h.stand(at: 996, seconds: 3, every: 1)
        #expect(!h.session.isParked)
        h.session.carDisconnected()
        #expect(h.session.isParked)
        #expect(h.records.count == 1)
    }

    @Test("A new drive drops the question about the one before, and its reminder")
    func newDriveDropsTheOffer() async {
        let h = DriveHarness()
        h.useSavedCommute(lengthMeters: 1_000)
        h.store.wantsRoute = true
        _ = await h.session.start(outbound)
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        h.stand(at: 996, seconds: 70)
        #expect(h.session.routeSaveOffer != nil)
        let cancelled = h.cancelledPrompts
        _ = await h.session.start(outbound)
        #expect(h.session.routeSaveOffer == nil)
        #expect(h.cancelledPrompts == cancelled + 1)
    }

    @Test("The save page is about the tapped reminder first, then the page already open, then the offer")
    func routeSavePage() {
        let (tapped, shown, offered) = (UUID(), UUID(), UUID())
        #expect(HomeView.routeSaveDrive(tapped: tapped, offered: offered, shown: shown, phase: .idle) == tapped)
        #expect(HomeView.routeSaveDrive(tapped: nil, offered: offered, shown: shown, phase: .idle) == shown)
        #expect(HomeView.routeSaveDrive(tapped: nil, offered: offered, shown: nil, phase: .arrived) == offered)
        #expect(HomeView.routeSaveDrive(tapped: tapped, offered: nil, shown: nil, phase: .active) == nil)
    }

    @Test("Arrival is at the real destination, not only where the route line ends")
    func arrivalAtThePin() async {
        let h = DriveHarness()
        h.useSavedCommute(lengthMeters: 1_000)
        h.store.commute?.context.destination = DriveTestRoad.point(east: 990, north: 35)
        _ = await h.session.start(outbound)
        h.drive(from: 0, to: 950)
        #expect(h.session.phase == .active)
        h.clock.advance(3)
        h.session.ingest(DriveTestRoad.fix(east: 965, north: 30, speed: 3, at: h.clock.now))
        h.clock.advance(3)
        h.session.ingest(DriveTestRoad.fix(east: 975, north: 34, speed: 3, at: h.clock.now))
        #expect(h.session.phase == .arrived)
    }

    @Test("A commute with no saved route offers the trace once it reaches the destination")
    func routeSaveOffer() async {
        let h = DriveHarness()
        h.useSavedCommute(lengthMeters: 1_000)
        h.store.wantsRoute = true
        _ = await h.session.start(outbound)
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        h.stand(at: 996, seconds: 70)
        let cancelled = h.cancelledPrompts
        #expect(h.session.routeSaveOffer?.points.count == 75)
        #expect(h.session.routeSaveOffer?.recordID == h.records.first?.id)
        #expect(h.routeSavePrompts == h.records.map(\.id))
        _ = h.session.end(.userEnded)
        #expect(h.session.routeSaveOffer != nil)
        #expect(h.routeSavePrompts.count == 1)

        h.session.clearRouteSaveOffer()
        #expect(h.session.routeSaveOffer == nil)
        #expect(h.cancelledPrompts == cancelled + 1)
    }

    @Test("A drive the store does not want as a route is saved without an offer")
    func unwantedDriveIsNotOffered() async {
        let h = await startedHarness()
        h.drive(from: 0, to: 3_000)
        _ = h.session.end(.userEnded)
        #expect(h.records.count == 1)
        #expect(h.session.routeSaveOffer == nil)
        #expect(h.routeSavePrompts.isEmpty)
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
        #expect(h.records.count == 1)
        #expect(h.records.first?.routeID == nil)
        #expect(h.activity == ["start:Work", "end:cancelled"])
    }

    @Test("A camera already announced, or just reported by the driver, stays quiet after a route switch")
    func switchKeepsAlertsGiven() async {
        let h = await startedHarness()
        var fired: [String] = []
        h.engine.onSpeedCameraApproaching = { fired.append($0.alertID) }
        h.engine.speedCameraProvider = { _, _ in
            ["osm-1", "report-1"].map {
                SpeedCameraAlert(
                    alertID: $0, kind: .speedCamera,
                    coordinate: DriveTestRoad.point(east: 900), distanceMeters: 140
                )
            }
        }
        h.session.reportCamera(.mobileSpeedTrap, at: DriveTestRoad.point(east: 900), heading: 90)
        h.drive(from: 0, to: 260)
        #expect(fired == ["osm-1"])

        let other = UUID()
        h.store.savedPlans[other] = DriveTestRoad.savedPlan(routeID: other)
        #expect(h.session.switchRoute(to: other))
        h.drive(from: 273, to: 520)
        #expect(fired == ["osm-1"])
        #expect(h.reportedCameras.map(\.kind) == [.mobileSpeedTrap])
        #expect(h.reportedCameras.first?.heading == 90)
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

    private func backToRoute(_ h: DriveHarness) -> [String] {
        h.guidanceSpeech.texts.filter { $0.hasSuffix(", \(DriveSession.rejoinReason)") }
    }

    @Test("Missed turn on a saved route: the detour is applied and its turn is the first thing said")
    func rejoinIsAppliedAndSpoken() async {
        let h = await startedHarness()
        let engine = h.engine
        await missTurn(h)
        h.drive(from: 351, to: 455, north: 150)

        #expect(h.engine === engine)
        #expect(h.session.drive?.plan.isSaved == true)
        #expect(h.session.drive?.plan.polyline.count != 101)
        #expect(h.engine.steps.contains { $0.instruction == "Turn right onto Detour Road" })
        #expect(!h.guidanceSpeech.texts.contains { $0.contains("Rerouting") })
        #expect(backToRoute(h).count == 1)
        #expect(h.spoken.isEmpty)
        #expect(h.mirror.activeRouteCoords.count == h.session.drive?.plan.polyline.count)
        #expect(h.wiring.rewarmed == 1)
        #expect(h.haptics == [.rerouteSuggestion])
        #expect(h.session.guidance == .onRoute)
        #expect(h.activity == ["start:Work"])
    }

    @Test("The phone buzzes in the second the screen changes to rerouting, before any route is in")
    func buzzComesWithTheScreen() async {
        let h = await startedHarness()
        var atFetch: [HapticEvent]?
        h.fetcher.onCall = { atFetch = atFetch ?? h.haptics }
        h.drive(from: 0, to: 260)
        for east in stride(from: 273.0, through: 338, by: 13) {
            h.drive(from: east, to: east, north: 150)
            #expect(h.haptics.isEmpty == (h.session.guidance == .onRoute))
            #expect(h.session.guidance != .offRoute)
        }
        await h.session.recoveryTask?.value
        #expect(atFetch == [.rerouteSuggestion])
        #expect(h.haptics == [.rerouteSuggestion])
    }

    @Test("An answer slower than three seconds: Rerouting is said once, then the turn alone")
    func slowAnswer() async {
        let h = await startedHarness()
        h.fetcher.delay = .seconds(4)
        await missTurn(h)
        h.drive(from: 351, to: 455, north: 150)
        let said = h.guidanceSpeech.texts.filter { $0 == DriveSession.searchingLine }.count
        #expect(said == 1)
        #expect(backToRoute(h).isEmpty)
        #expect(h.guidanceSpeech.texts.contains { $0.contains("Detour Road") })
    }

    @Test("Passing up the turns of a new line too is the same detour: no second buzz and no repeated words")
    func sameDetourStaysQuiet() async {
        let h = await startedHarness()
        await missTurn(h)
        h.drive(from: 351, to: 403, north: 150)
        let first = h.session.drive?.plan.polyline.first
        h.drive(from: 416, to: 520, north: 330)
        await h.session.recoveryTask?.value
        let second = h.session.drive?.plan.polyline.first
        #expect(first?.longitude != second?.longitude)
        h.drive(from: 533, to: 600, north: 330)
        #expect(h.haptics == [.rerouteSuggestion])
        #expect(backToRoute(h).count <= 1)
        #expect(!h.guidanceSpeech.texts.contains(DriveSession.searchingLine))
    }

    @Test("The screen says rerouting while the new route is on its way")
    func reroutingShowsDuringTheFetch() async {
        let h = await startedHarness()
        var during: GuidanceState?
        h.fetcher.onCall = { during = h.session.guidance }
        await missTurn(h)
        #expect(during == .rerouting)
    }

    @Test("Closed road on a saved commute: the drive becomes a live route to the destination")
    func abandonBecomesALiveRoute() async {
        let h = await startedHarness()
        let destination = DriveTestRoad.point(east: 10_000)
        h.fetcher.respond = { origin, target in
            let direct = NavigationEngine.haversineDistance(from: target, to: destination) < 1
            return [DriveTestRoad.fetched(from: origin, to: target, seconds: direct ? 400 : 4_000)]
        }
        await missTurn(h)
        h.drive(from: 351, to: 377, north: 150)

        #expect(h.session.drive?.plan.kind == .adhoc)
        #expect(h.guidanceSpeech.texts.last == DriveSession.giveUpLine)
        #expect(h.engine.isNavigating)
        #expect(h.engine.originalExpectedTravelTime == 400)
        h.session.end(.userEnded)
        #expect(h.records.first?.routeID == nil)
    }

    @Test("GPS wanders off and back while the fetch is out: the route is left alone")
    func lateRecoveryIsNotApplied() async {
        let h = await startedHarness()
        h.fetcher.onCall = {
            h.fetcher.onCall = nil
            h.drive(from: 351, to: 390)
        }
        await missTurn(h)

        #expect(h.session.drive?.plan.polyline.count == 101)
        #expect(h.session.recovery.rejoinTimes.isEmpty)
        #expect(h.spoken.isEmpty)
        #expect(!h.guidanceSpeech.texts.contains { $0.contains("Rerouting") })
        #expect(h.session.guidance == .onRoute)
    }

    @Test("No signal: guidance holds, one line is spoken, and the retry waits its turn")
    func failedRecoveryHolds() async {
        let h = await startedHarness()
        h.fetcher.fails = true
        await missTurn(h)
        let rounds = h.fetcher.calls.count

        #expect(h.spoken == [OffRouteRecoveryController.failureLine])
        #expect(h.session.guidance == .offRoute)
        h.drive(from: 351, to: 600, north: 150)
        #expect(h.fetcher.calls.count == rounds)
        #expect(h.session.guidance == .offRoute)

        h.fetcher.fails = false
        h.drive(from: 613, to: 900, north: 150)
        await h.session.recoveryTask?.value
        #expect(h.fetcher.calls.count > rounds)
        #expect(h.session.guidance == .onRoute)
        #expect(h.spoken.count == 1)
    }

    @Test("Stopped beside the route: nothing is fetched until the car moves")
    func parkedCarWaits() async {
        let h = await startedHarness()
        h.drive(from: 0, to: 260)
        for _ in 0..<30 {
            h.clock.advance(1)
            h.session.ingest(DriveTestRoad.fix(east: 273, north: 150, speed: 0, at: h.clock.now))
        }
        #expect(h.session.recoveryTask == nil)
        h.drive(from: 286, to: 360, north: 150)
        #expect(h.session.recoveryTask != nil)
        await h.session.recoveryTask?.value
    }

    @Test("The first turn of the new route is missed too: the second miss is caught within ten seconds")
    func missRightAfterAReroute() async {
        let h = await startedHarness()
        await missTurn(h)
        let rounds = h.fetcher.calls.count
        h.drive(from: 400, to: 517, north: 900)
        await h.session.recoveryTask?.value
        #expect(h.fetcher.calls.count > rounds)
    }

    // MARK: - Pulling off

    @Test("The first route waits up to three seconds for a good position, then takes what there is")
    func waitsForGoodPosition() async {
        let h = DriveHarness()
        h.location.currentLocation = DriveTestRoad.fix(east: 0, accuracy: 60, at: h.clock.now)
        let outcome = await h.session.start(
            .place(name: "Depot", coordinate: DriveTestRoad.point(east: 5_000), address: nil)
        )
        #expect(outcome.didStart)
        #expect(h.location.waits.map(\.accuracy) == [25, 100])
        #expect(h.location.waits.map(\.seconds) == [3, 7])
    }

    @Test("Parked facing away from the route: a route that begins the car's way, without a buzz or Rerouting")
    func pullsOffTheOtherWay() async {
        let h = await startedHarness()
        h.fetcher.respond = { origin, target in
            var route = DriveTestRoad.fetched(from: origin, to: target)
            route.polyline = [
                origin, RouteGeometry.offsetCoordinate(origin, distanceMeters: 300, bearingDegrees: 270),
                RouteGeometry.offsetCoordinate(origin, distanceMeters: 500, bearingDegrees: 300), target,
            ]
            return [route]
        }
        for meters in stride(from: 400.0, through: 320, by: -10) {
            h.clock.advance(1)
            h.session.ingest(DriveTestRoad.fix(east: meters, speed: 10, course: 270, at: h.clock.now))
        }
        await h.session.recoveryTask?.value
        #expect(h.session.drive?.plan.isSaved == true)
        #expect(h.session.drive?.plan.polyline.count != 101)
        #expect(h.haptics.isEmpty)
        #expect(h.session.recovery.rejoinTimes.isEmpty)
        #expect(!h.guidanceSpeech.texts.contains { $0.contains("Rerouting") })
    }

    @Test("Once under way, turning around is a wrong turn like any other")
    func turnsAroundLater() async {
        let h = await startedHarness()
        h.drive(from: 0, to: 390)
        for meters in stride(from: 380.0, through: 300, by: -10) {
            h.clock.advance(1)
            h.session.ingest(DriveTestRoad.fix(east: meters, speed: 10, course: 270, at: h.clock.now))
        }
        await h.session.recoveryTask?.value
        #expect(h.haptics == [.rerouteSuggestion])
    }

    // MARK: - Roads the driver chose

    /// Another saved way to work that splits off at 260 m onto a street 150 m to the north.
    private func addOtherRoute(to h: DriveHarness) -> UUID {
        let id = UUID()
        var plan = DriveTestRoad.savedPlan(routeID: id)
        plan.polyline = [DriveTestRoad.point(east: 0), DriveTestRoad.point(east: 260)]
            + DriveTestRoad.line(lengthMeters: 9_700, north: 150).filter { $0.longitude > DriveTestRoad.point(east: 265).longitude }
            + [DriveTestRoad.point(east: 10_000)]
        h.store.savedPlans[id] = plan
        h.store.others = [SavedLine(
            id: id, name: "Back roads", encodedPolyline: PolylineEncoder.encode(plan.polyline, precision: 6)
        )]
        return id
    }

    @Test("Turning onto another saved route takes that route after a few seconds, with one line and no buzz")
    func otherSavedRoute() async {
        let h = await offeredHarness(offered: false)
        let other = h.store.others[0].id
        h.drive(from: 0, to: 260)
        h.drive(from: 273, to: 325, north: 150)
        #expect(h.session.recoveryTask == nil)
        #expect(h.session.drive?.plan.savedRouteID != other)
        h.drive(from: 338, to: 500, north: 150)
        #expect(h.session.drive?.plan.savedRouteID == other)
        #expect(h.fetcher.calls.isEmpty)
        #expect(h.haptics.isEmpty)
        #expect(h.guidanceSpeech.texts.contains("Taking Back roads"))
        #expect(!h.guidanceSpeech.texts.contains { $0.contains("Rerouting") })
        #expect(h.session.guidance == .onRoute)
    }

    private func offeredHarness(offered: Bool) async -> DriveHarness {
        let h = await DriveHarness.withOtherRoute(add: addOtherRoute)
        if offered {
            h.mirror.rerouteSuggestion = NavigationStateManager.RerouteSuggestionSnapshot(
                routeID: h.store.others[0].id, routeName: "Back roads", savingsMinutes: 5, savingsPercentage: 20
            )
        }
        return h
    }

    @Test("Turning onto the route the card just offered takes it at once")
    func offeredRoute() async {
        let h = await offeredHarness(offered: true)
        h.drive(from: 0, to: 260)
        h.mirror.rerouteSuggestion = nil
        var seconds = 0
        for east in stride(from: 273.0, through: 400, by: 13) where h.session.drive?.plan.savedRouteID != h.store.others[0].id {
            h.drive(from: east, to: east, north: 150)
            seconds += 1
        }
        #expect(seconds <= 6)
        #expect(h.session.drive?.plan.savedRouteID == h.store.others[0].id)
    }

    @Test("Leaving the other route right away is an ordinary wrong turn, and it is not taken again")
    func otherRouteNotMeant() async {
        let h = await offeredHarness(offered: true)
        let other = h.store.others[0].id
        h.drive(from: 0, to: 260)
        h.drive(from: 273, to: 351, north: 150)
        #expect(h.session.drive?.plan.savedRouteID == other)
        h.drive(from: 364, to: 481, north: 250)
        #expect(h.session.recoveryTask != nil)
        await h.session.recoveryTask?.value
        #expect(h.fetcher.calls.count > 0)
        #expect(h.guidanceSpeech.texts.filter { $0 == "Taking Back roads" }.count == 1)
    }

    @Test("A road given up is taken up again, without a word, after a thousand feet along it")
    func givenUpRoadIsPickedUp() async {
        let h = await startedHarness()
        let saved = h.session.drive?.plan.savedRouteID
        let destination = DriveTestRoad.point(east: 10_000)
        h.fetcher.respond = { origin, target in
            let direct = NavigationEngine.haversineDistance(from: target, to: destination) < 1
            var route = DriveTestRoad.fetched(from: origin, to: target, seconds: direct ? 400 : 4_000)
            route.polyline = [origin, DriveTestRoad.point(east: 5_000, north: 900), target]
            return [route]
        }
        await missTurn(h)
        #expect(h.session.drive?.plan.kind == .adhoc)
        h.fetcher.fails = true
        h.drive(from: 400, to: 660)
        let said = h.guidanceSpeech.texts.filter { $0 == DriveSession.giveUpLine }.count
        #expect(said == 1)
        #expect(h.session.drive?.plan.isSaved == false)
        h.drive(from: 673, to: 800)
        #expect(h.session.drive?.plan.savedRouteID == saved)
        #expect(h.session.drive?.plan.polyline.count == 101)
        #expect(h.session.guidance == .onRoute)
    }

    @Test("A minute standing still forgets the ways back passed up; half a mile on the road does too", arguments: [true, false])
    func missesAreForgotten(standing: Bool) async {
        let h = await startedHarness()
        await missTurn(h)
        #expect(h.session.recovery.rejoinTimes.count == 1)
        if standing {
            for _ in 0..<62 {
                h.clock.advance(1)
                h.session.ingest(DriveTestRoad.fix(east: 340, north: 150, speed: 0, at: h.clock.now))
            }
        } else {
            h.drive(from: 1_500, to: 2_000)
            #expect(h.session.recovery.rejoinTimes.count == 1)
            h.drive(from: 2_013, to: 2_400)
        }
        #expect(h.session.recovery.rejoinTimes.isEmpty)
    }

    @Test("A route picked over the first one is led back to after a missed turn, also after the app was killed")
    func pickedRoute() async {
        let h = DriveHarness()
        var picked = DriveTestRoad.savedPlan()
        picked.kind = .picked
        h.session.begin(plan: picked, context: .place(name: "Depot", coordinate: picked.destination))
        #expect(h.archive.snapshot?.isPickedRoute == true)
        await missTurn(h)
        #expect(h.session.drive?.plan.kind == .picked)
        h.drive(from: 351, to: 455, north: 150)
        #expect(backToRoute(h).count == 1)

        let relaunched = DriveHarness(relaunching: h)
        relaunched.clock.now = h.clock.now.addingTimeInterval(20)
        relaunched.session.resumeInterruptedDrive()
        #expect(relaunched.session.drive?.plan.kind == .picked)
    }

    @Test("The same barrier twice: the road past it counts as closed until the drive ends")
    func closedRoadIsRemembered() async {
        let h = await startedHarness()
        await missTurn(h)
        #expect(h.session.recovery.closed.isEmpty)
        let engine = h.engine
        let line = h.session.drive?.plan.polyline ?? []
        h.clock.advance(60)
        h.session.recovery.eventFired(
            OffRouteEvent(
                coordinate: DriveTestRoad.point(east: 330, north: 150), courseDegrees: 270, speedMPS: 8,
                distanceAlongRoute: 20, currentStepIndex: 0
            ), on: line
        )
        #expect(h.session.recovery.closed.count == 1)
        #expect(h.engine === engine)
        _ = h.session.end(.userEnded)
        #expect(h.session.recovery.closed.isEmpty)
    }

    // MARK: - No signal

    @Test("Without signal it says so, and looks again at once when the connection is back, even standing still")
    func looksAgainWhenSignalReturns() async {
        let h = await startedHarness()
        h.fetcher.fails = true
        h.isConnected = false
        await missTurn(h)
        #expect(h.spoken == [OffRouteRecoveryController.noSignalLine])
        for _ in 0..<32 {
            h.clock.advance(1)
            h.session.ingest(DriveTestRoad.fix(east: 340, north: 150, speed: 0, at: h.clock.now))
        }
        await h.session.recoveryTask?.value
        let rounds = h.fetcher.calls.count
        h.fetcher.fails = false
        h.isConnected = true
        h.networkReturns += 1
        h.session.housekeep()
        #expect(h.session.guidance == .rerouting)
        await h.session.recoveryTask?.value
        #expect(h.fetcher.calls.count > rounds)
        #expect(h.session.guidance == .onRoute)
    }

    @Test("Looking again waits half a minute however often the connection comes and goes")
    func looksAgainAtMostTwiceAMinute() async {
        let h = await startedHarness()
        h.fetcher.fails = true
        await missTurn(h)
        let rounds = h.fetcher.calls.count
        for _ in 0..<20 {
            h.networkReturns += 1
            h.clock.advance(1)
            h.session.housekeep()
            await h.session.recoveryTask?.value
        }
        #expect(h.fetcher.calls.count == rounds)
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

    @Test("Continuous trip, phone locked: once the car stands, the next leg is there by itself, without a word")
    func continuousTripAdvances() async {
        let h = await tripHarness(continuous: true)
        #expect(h.session.phase == .betweenLegs)
        #expect(h.session.autoAdvanceTask == nil)
        h.stand(at: 996, seconds: 12, every: 1)
        await h.session.autoAdvanceTask?.value

        #expect(h.session.phase == .active)
        #expect(h.session.drive?.context.destinationName == "Stop 2")
        #expect(h.activity == ["start:Stop 1", "hold", "start:Stop 2", "hold"])
        #expect(h.session.isAtTripStop)
        #expect(h.location.timesSwitchedOff == 0)
        #expect(h.records.isEmpty)
        #expect(h.traceFiles.isEmpty)
    }

    @Test("The next leg's route cannot be fetched: the trip waits for the driver and the Live Activity is cancelled")
    func failedAdvanceAsksTheDriver() async {
        let h = await tripHarness(continuous: true, secondLegSaved: false)
        h.stand(at: 996, seconds: 12, every: 1)
        await h.session.autoAdvanceTask?.value

        #expect(h.session.phase == .betweenLegs)
        #expect(h.session.awaitingNextLeg)
        #expect(h.session.drive == nil)
        #expect(h.session.tripArrival?.arrivedStopName == "Stop 1")
        #expect(h.activity.last == "end:cancelled")
        #expect(!h.location.navigationMode)

        _ = h.session.end(.tripPaused)
        #expect(h.store.pausedTrips == 1)
        #expect(h.session.phase == .idle)
    }

    @Test("Manual trip: the leg stands down and the driver starts the next one")
    func manualTripWaits() async {
        let h = await tripHarness(continuous: false)
        #expect(h.store.legIndex == 1)
        #expect(!h.session.awaitingNextLeg)
        #expect(h.engine.hasArrived)
        h.stand(at: 996, seconds: 12, every: 1)
        #expect(h.session.awaitingNextLeg)
        #expect(h.session.drive == nil)
        #expect(h.activity.last == "hold")

        await h.session.advanceLeg()
        #expect(h.session.phase == .active)
        #expect(h.session.drive?.context.destinationName == "Stop 2")
        #expect(!h.session.awaitingNextLeg)
    }

    @Test("Driving on past a stop: 500 feet later the question about the next leg comes up")
    func manualStopPassed() async {
        let h = await tripHarness(continuous: false)
        h.drive(from: 1_010, to: 1_140)
        #expect(!h.session.awaitingNextLeg)
        h.drive(from: 1_153, to: 1_153)
        #expect(h.session.awaitingNextLeg)
    }

    @Test("The driver stops at a trip stop and does not go on: the Live Activity closes and the trip is paused")
    func pausedTripClosesTheActivity() async {
        let h = await tripHarness(continuous: false)
        _ = h.session.end(.tripPaused)
        #expect(h.activity.last == "end:cancelled")
        #expect(h.store.pausedTrips == 1)
    }

    @Test("A trip ended within two minutes and half a mile of its start counts as not started", arguments: [
        (700.0, false), (900.0, true),
    ])
    func startedByMistake(meters: Double, counts: Bool) async {
        let h = DriveHarness()
        let trip = UUID()
        var first = leg("Stop 1", trip: trip, index: 1, continuous: true)
        first = TripLeg(
            context: first.context, address: nil, savedPlan: DriveTestRoad.savedPlan(lengthMeters: 5_000),
            preferences: first.preferences, isContinuous: true
        )
        h.store.legs = [first, leg("Stop 2", trip: trip, index: 2, continuous: true)]
        _ = await h.session.start(.trip(id: trip))
        h.drive(from: 0, to: meters)
        _ = h.session.end(.userEnded)
        #expect(h.store.undoneTrips == (counts ? 0 : 1))
        #expect(h.store.pausedTrips == (counts ? 1 : 0))
    }

    @Test("Final stop: the trip ends with the arrival message")
    func finalStopCompletes() async {
        let h = await tripHarness(continuous: false)
        await h.session.advanceLeg()
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)

        #expect(h.session.phase == .arrived)
        #expect(h.session.drive != nil)
        #expect(h.session.tripArrival?.tripCompleted == true)

        h.stand(at: 996, seconds: 70)
        #expect(h.session.isParked)
        #expect(h.activity.last == "end:arrived")
        _ = h.session.end(.userEnded)
        #expect(h.session.phase == .idle)
        #expect(h.session.activeTripID == nil)
        #expect(h.store.pausedTrips == 0)
    }

    @Test("The active trip is deleted: the drive ends and nothing is paused")
    func deletedTripEndsTheDrive() async {
        let h = DriveHarness()
        h.session.attach()
        let trip = UUID()
        h.store.legs = [leg("Stop 1", trip: trip, index: 1, continuous: true)]
        _ = await h.session.start(.trip(id: trip))

        _ = h.session.end(.tripDeleted)
        #expect(h.session.phase == .idle)
        #expect(h.session.drive == nil)
        #expect(h.store.pausedTrips == 0)
    }

    @Test("After a commute on the preferred route the road question comes without a save-route sheet", arguments: [false, true])
    func roadQuestionAfterCommute(offersSave: Bool) async {
        let h = await startedHarness(lengthMeters: 1_000)
        h.store.wantsRoute = offersSave
        let driveID = h.session.drive?.id
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        h.session.end(.userEnded)

        #expect(h.records.map(\.id) == [driveID].compactMap { $0 })
        #expect(HomeView.asksAboutRoad(
            phase: h.session.phase, saveSheetIsUp: h.session.routeSaveOffer != nil
        ) == !offersSave)
        #expect(!HomeView.asksAboutRoad(phase: .betweenLegs, saveSheetIsUp: false))
    }

    // MARK: - Resume

    @Test("App killed mid-drive and reopened: the same drive resumes with its trace")
    func killedDriveResumes() async {
        let first = await startedHarness()
        first.drive(from: 0, to: 780)
        let driveID = first.session.drive?.id

        let relaunched = DriveHarness(relaunching: first)
        relaunched.clock.now = first.clock.now.addingTimeInterval(120)
        relaunched.session.resumeInterruptedDrive()

        #expect(relaunched.session.phase == .active)
        #expect(relaunched.session.drive?.id == driveID)
        #expect(relaunched.session.drive?.plan.polyline.count == 101)
        #expect(relaunched.session.drive?.plan.steps.count == 5)
        #expect(relaunched.session.drive?.context.destinationName == "Work")
        #expect(relaunched.spoken.isEmpty && relaunched.guidanceSpeech.texts.isEmpty)

        #expect(relaunched.records.isEmpty)

        relaunched.drive(from: 793, to: 793)
        #expect(relaunched.guidanceSpeech.texts.count == 1)
        #expect(relaunched.guidanceSpeech.texts.first?.contains("Street 2") == true)
        relaunched.drive(from: 806, to: 1_040)
        let ended = relaunched.session.end(.userEnded)
        #expect(ended?.points.count == 81)
        #expect(relaunched.records.count == 1)
        #expect(relaunched.records.first?.id == driveID)
        #expect(relaunched.records.first?.rawGPSPoints.count == 81)
    }

    @Test("Picked up again while standing: near the door it ends as arrived, elsewhere it goes on, both without a word", arguments: [9_800.0, 793])
    func resumedStanding(east: Double) async {
        let first = await startedHarness()
        first.drive(from: 0, to: 780)

        let relaunched = DriveHarness(relaunching: first)
        relaunched.clock.now = first.clock.now.addingTimeInterval(900)
        relaunched.session.resumeInterruptedDrive()
        for _ in 0..<15 {
            relaunched.clock.advance(1)
            relaunched.session.ingest(DriveTestRoad.fix(east: east, speed: 0, at: relaunched.clock.now))
        }
        let isAtDoor = east > 9_000
        #expect(relaunched.session.phase == (isAtDoor ? .idle : .active))
        #expect(relaunched.activity.last == (isAtDoor ? "end:arrived" : "start:Work"))
        #expect(relaunched.records.count == (isAtDoor ? 1 : 0))
        #expect(relaunched.spoken.isEmpty && relaunched.guidanceSpeech.texts.isEmpty)
    }

    @Test("Picked up again with no position: after ten seconds the drive goes on without a word")
    func resumedWithoutPosition() async {
        let first = await startedHarness()
        first.drive(from: 0, to: 780)
        let relaunched = DriveHarness(relaunching: first)
        relaunched.clock.now = first.clock.now.addingTimeInterval(60)
        relaunched.session.resumeInterruptedDrive()
        relaunched.clock.advance(11)
        relaunched.session.housekeep()
        relaunched.drive(from: 793, to: 832)
        #expect(relaunched.session.phase == .active)
        #expect(relaunched.guidanceSpeech.texts.isEmpty)
    }

    @Test("Brought back by iOS, a drive goes on by itself twice in ten minutes, then only when the app is opened")
    func restartsAreLimited() async {
        var last = await startedHarness()
        last.drive(from: 0, to: 780)
        for attempt in 1...3 {
            let next = DriveHarness(relaunching: last)
            next.clock.now = last.clock.now.addingTimeInterval(60)
            #expect(next.session.resumeAtLaunch() == (attempt < 3))
            last = next
        }
        #expect(last.session.phase == .idle)
        last.session.resumeInterruptedDrive()
        #expect(last.session.phase == .active)
    }

    @Test("App closed with the car connected: opened within ten minutes the drive goes on, later it is over", arguments: [300.0, 660])
    func closedInTheCar(seconds: Double) async {
        let first = await startedHarness()
        first.drive(from: 0, to: 780)
        first.session.carConnected()
        first.session.appWasClosed(.now)
        #expect(first.archive.load() != nil)

        let relaunched = DriveHarness(relaunching: first)
        relaunched.clock.now = first.clock.now.addingTimeInterval(seconds)
        #expect(!relaunched.session.resumeAtLaunch())
        relaunched.session.resumeInterruptedDrive()
        #expect(relaunched.session.phase == (seconds < 600 ? .active : .idle))
        #expect(relaunched.records.count == (seconds < 600 ? 0 : 1))
    }

    @Test("The car's screen can go a moment before the app hears that it was closed")
    func closedJustAfterTheCarWent() async {
        let first = await startedHarness()
        first.drive(from: 0, to: 780)
        first.session.carConnected()
        first.session.carDisconnected()

        let relaunched = DriveHarness(relaunching: first)
        relaunched.clock.now = first.clock.now.addingTimeInterval(120)
        relaunched.session.resumeInterruptedDrive()
        relaunched.session.appWasClosed(.beforeThisLaunch)
        #expect(relaunched.session.phase == .active)
        relaunched.session.end(.userEnded)
        #expect(relaunched.archive.load() == nil)
    }

    @Test("Time spent parked after tapping Go does not count against the usual time")
    func usualCountsFromDrivingOff() async throws {
        func delta(parkedSeconds: Int) async -> Int? {
            let h = DriveHarness()
            h.useSavedCommute()
            h.placeFreshFix()
            h.store.usual = 300
            h.liveSeconds = 1_200
            _ = await h.session.start(.commute(id: nil, direction: .originToDestination))
            for _ in 0..<parkedSeconds {
                h.clock.advance(1)
                h.session.ingest(DriveTestRoad.fix(east: 0, speed: 0, at: h.clock.now))
                await h.session.timeRefreshTask?.value
            }
            await driveAnswered(h, from: 0, to: 130)
            return h.usualDelta
        }
        let first = await delta(parkedSeconds: 0)
        let second = await delta(parkedSeconds: 600)
        let atOnce = try #require(first), late = try #require(second)
        #expect(abs(late - atOnce) <= 1)
    }

    @Test("App swiped away while it runs: the drive ends and is saved")
    func swipedAwayWhileRunning() async {
        let h = await startedHarness()
        h.drive(from: 0, to: 780)
        h.session.appWasClosed(.now)

        #expect(h.session.phase == .idle)
        #expect(h.records.count == 1)
        #expect(h.archive.load() == nil)
        #expect(h.traceFiles.isEmpty)
    }

    @Test("App swiped away after iOS stopped it: the next launch does not resume the drive, and saves it", arguments: [true, false])
    func swipedAwayBeforeLaunch(heardFirst: Bool) async {
        let first = await startedHarness()
        first.drive(from: 0, to: 780)
        let driveID = first.session.drive?.id

        let relaunched = DriveHarness(relaunching: first)
        relaunched.clock.now = first.clock.now.addingTimeInterval(120)
        if heardFirst { relaunched.session.appWasClosed(.beforeThisLaunch) }
        relaunched.session.resumeInterruptedDrive()
        if !heardFirst { relaunched.session.appWasClosed(.beforeThisLaunch) }

        #expect(relaunched.session.phase == .idle)
        #expect(relaunched.records.map(\.id) == [driveID].compactMap { $0 })
        #expect(relaunched.archive.load() == nil)
        #expect(relaunched.traceFiles.isEmpty)
    }

    @Test("A drive started since the swipe goes on when iOS reports the swipe late")
    func lateSwipeLeavesNewDrive() async {
        let h = await startedHarness()
        h.drive(from: 0, to: 390)
        h.session.appWasClosed(.beforeThisLaunch)
        #expect(h.session.phase == .active)
        #expect(h.archive.load() != nil)
    }

    @Test("Only closing the last phone window counts as closing the app")
    func phoneWindows() {
        var windows = PhoneWindows(lastLaunch: "old")
        #expect(windows.closed(["unknown"]) == nil)
        #expect(windows.closed(["old"]) == .beforeThisLaunch)
        windows.connected("a")
        windows.connected("b")
        #expect(windows.closed(["a"]) == nil)
        #expect(windows.closed(["b"]) == .now)

        var never = PhoneWindows(lastLaunch: nil)
        #expect(never.closed(["old"]) == nil)

        var reopened = PhoneWindows(lastLaunch: "same")
        reopened.connected("same")
        #expect(reopened.closed(["same"]) == .now)
    }

    @Test("Motion is felt from the start of a drive, through a relaunch, until arrival, and loose fixes are kept")
    func motionRunsForTheWholeDrive() async {
        let first = DriveHarness()
        first.useSavedCommute(lengthMeters: 2_000)
        #expect(!first.motion.isRunning)
        _ = await first.session.start(outbound)
        #expect(first.motion.isRunning)
        first.drive(from: 0, to: 390)
        for east in stride(from: 403.0, through: 520, by: 13) {
            first.clock.advance(1)
            first.session.ingest(DriveTestRoad.fix(east: east, accuracy: 150, at: first.clock.now))
            first.motion.onSample?(RoadMotion(
                timestamp: first.clock.now, yawDegrees: 0, isStopped: false, isSteady: true
            ))
        }
        #expect(first.traces.current?.coarse.count == 10)
        #expect(first.motion.isRunning)

        let relaunched = DriveHarness(relaunching: first)
        relaunched.clock.now = first.clock.now.addingTimeInterval(30)
        relaunched.session.resumeInterruptedDrive()
        #expect(relaunched.motion.isRunning)
        #expect(relaunched.traces.current?.coarse.count == 10)
        #expect(relaunched.traces.current?.motion.count == 10)

        relaunched.drive(from: 910, to: 1_950)
        relaunched.arrive(lengthMeters: 2_000)
        #expect(relaunched.session.phase == .arrived)
        #expect(!relaunched.motion.isRunning)
        _ = relaunched.session.end(.userEnded)
        let kept = relaunched.traces.evidence(for: relaunched.records.first?.rawGPSPoints ?? [])
        #expect(kept?.coarse.count == 10)
        #expect(kept?.motion.count == 10)
    }

    @Test("Leaving the save offer unanswered keeps the drive, and it is not offered again on the next one")
    func unansweredOfferKeepsTheDrive() async {
        let h = DriveHarness()
        h.useSavedCommute(lengthMeters: 1_000)
        h.store.wantsRoute = true
        _ = await h.session.start(outbound)
        h.drive(from: 0, to: 507)
        #expect(h.session.routeSaveOffer == nil)
        h.drive(from: 520, to: 950)
        h.arrive(lengthMeters: 1_000)
        _ = h.session.end(.userEnded)
        let kept = h.records.map(\.id)
        #expect(kept.count == 1)

        h.session.clearRouteSaveOffer()
        h.placeFreshFix()
        _ = await h.session.start(outbound)
        h.drive(from: 0, to: 507)
        #expect(h.session.routeSaveOffer == nil)
        #expect(h.records.map(\.id) == kept)
        #expect(h.routeSavePrompts == kept)
    }

    @Test("Reopened an hour later: the drive is not resumed and its trace is kept")
    func oldDriveIsFinalized() async {
        let first = await startedHarness()
        first.drive(from: 0, to: 780)

        let relaunched = DriveHarness(relaunching: first)
        relaunched.clock.now = first.clock.now.addingTimeInterval(3_600)
        relaunched.session.resumeInterruptedDrive()

        #expect(relaunched.session.phase == .idle)
        #expect(relaunched.records.count == 1)
        #expect(relaunched.records.first?.rawGPSPoints.count == 61)
        #expect(relaunched.traceFiles.isEmpty)
        #expect(relaunched.archive.load() == nil)
    }

    @Test("Killed just after arriving: the drive is not resumed")
    func arrivedDriveIsNotResumed() async {
        let first = await startedHarness(lengthMeters: 1_000)
        first.drive(from: 0, to: 950)
        first.arrive(lengthMeters: 1_000)

        let relaunched = DriveHarness(relaunching: first)
        relaunched.clock.now = first.clock.now.addingTimeInterval(60)
        relaunched.session.resumeInterruptedDrive()
        #expect(relaunched.session.phase == .idle)
        #expect(relaunched.records.count == 1)
    }

    @Test("A drive saved by an older version still opens")
    func olderSnapshotDecodes() throws {
        let json = #"""
        {"version":1,"driveID":"6C1E4B7A-1111-4222-8333-944455556666","startedAt":800000000,"lastFixAt":800000100,
        "isSavedRoute":false,"encodedPolyline":"_p~iF~ps|U_ulLnnqC","destinationName":"Work",
        "steps":[{"instruction":"Turn left","distance":100,"latitude":40,"longitude":-100,"maneuverSymbol":"arrow.turn.up.left"}]}
        """#
        let snapshot = try JSONDecoder().decode(DriveSnapshot.self, from: Data(json.utf8))
        #expect(snapshot.destinationName == "Work")
        #expect(snapshot.steps.first?.duration == nil)
    }
}

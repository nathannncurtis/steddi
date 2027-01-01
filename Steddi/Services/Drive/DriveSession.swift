import Foundation
import CoreLocation
import Observation

/// The drive. One app-lifetime object owns start, the GPS feed, off-route
/// recovery, trip legs, arrival, saving and end. Views and CarPlay render it
/// and send it commands.
@Observable
@MainActor
final class DriveSession {

    struct Dependencies {
        var location: DriveLocationSource
        var fetcher: RouteFetching
        var store: DriveDataStore
        var wiring: DriveEngineWiring
        var archive: DriveArchiving
        var recorder: DriveRecording
        var activity: DriveActivity
        var effects: DriveEffects
        var mirror: NavigationStateManager
        var commuteStarts: PendingCommuteStartStore
        var uiRoutes: PendingUIRouteStore
        var roads: DriveRoadSource
        var phoneRoutes: PhoneRouteFinding
        var liveTime: LiveTimeAsk
        var makeEngine: () -> NavigationEngine
    }

    static let maxFixAge: TimeInterval = 10
    static let startAccuracy: CLLocationAccuracy = 100
    static let weakFixAccuracy: Double = 65
    static let snapshotSeconds: TimeInterval = 10
    static let resumeWindow: TimeInterval = 30 * 60
    static let arrivedAutoEndSeconds: TimeInterval = 10 * 60
    static let arrivedLeaveMeters: Double = 150
    static let feedSilenceSeconds: TimeInterval = 5
    static let turnLookupSeconds: TimeInterval = 10
    /// New turns are not swapped in this close to the next one.
    static let turnSwapMeters: Double = 400
    /// Before this the driver may still turn back, so it is not a departure yet.
    static let departureMeters: Double = 500

    private(set) var phase: DrivePhase = .idle
    private(set) var drive: ActiveDrive?
    private(set) var isCalculatingRoute = false
    private(set) var locationHealth: LocationHealth = .ok
    /// Names the no-go zones the current route still runs through.
    private(set) var zoneWarning: String?
    private(set) var tripArrival: TripArrivalNotice?
    private(set) var awaitingNextLeg = false
    private(set) var activeTripID: UUID?
    private(set) var routeSaveOffer: EndedDrive?
    private(set) var wayAroundOffer: WayAroundOffer?
    private(set) var failedStart: FailedStart?
    /// The time on screen has no live traffic in it: a saved one, or one from speed limits alone.
    private(set) var lacksLiveTraffic = false
    /// A start waiting for the driver to say which way; Siri and notifications have no screen of their own to ask on.
    private(set) var directionQuestion: DriveDirectionQuestion?

    var isDriving: Bool { drive != nil }
    var guidance: GuidanceState { drive?.engine.guidanceState ?? .onRoute }

    @ObservationIgnored private var zonesEndAt = 0.0
    @ObservationIgnored private let location: DriveLocationSource
    @ObservationIgnored private let fetcher: RouteFetching
    @ObservationIgnored private let startRoutes: DriveStartRoutes
    @ObservationIgnored private let store: DriveDataStore
    @ObservationIgnored private let wiring: DriveEngineWiring
    @ObservationIgnored private let archive: DriveArchiving
    @ObservationIgnored private let recorder: DriveRecording
    @ObservationIgnored private let activity: DriveActivity
    @ObservationIgnored private let effects: DriveEffects
    @ObservationIgnored private let mirror: NavigationStateManager
    @ObservationIgnored private let commuteStarts: PendingCommuteStartStore
    @ObservationIgnored private let uiRoutes: PendingUIRouteStore
    @ObservationIgnored private let askLiveTime: LiveTimeAsk
    @ObservationIgnored private let makeEngine: () -> NavigationEngine
    @ObservationIgnored let recovery: OffRouteRecoveryController
    @ObservationIgnored let roads: DriveRoads

    @ObservationIgnored private var savedDrive: EndedDrive?
    @ObservationIgnored private var lastTouchAt: Date?
    @ObservationIgnored private var liveTime = LiveTimeSchedule()
    /// The saved route this drive is on, kept when a way back leaves it; nil once the driver picked another.
    @ObservationIgnored private var ownRouteID: UUID?
    @ObservationIgnored private var waysFollowed: Set<UUID> = []
    /// Changes with every new route, so a fetch started for the old one is dropped.
    @ObservationIgnored private var routeToken = UUID()
    @ObservationIgnored private var lastFix: CLLocation?
    /// The saved route being driven as saved, while its turns did not come from its roads.
    @ObservationIgnored private var routeNeedingTurns: UUID?
    @ObservationIgnored private var nextTurnLookup = Date.distantPast
    @ObservationIgnored private var newTurns: [NavStep]?
    @ObservationIgnored private(set) var turnTask: Task<Void, Never>?
    @ObservationIgnored private var liveCheck = LiveRouteCheck()
    /// Nil when the route being driven came with live traffic, or has been checked against it.
    @ObservationIgnored private var nextLiveCheck: Date?
    @ObservationIgnored private(set) var liveCheckTask: Task<Void, Never>?
    @ObservationIgnored private var feedFloor = Date.distantPast
    @ObservationIgnored private var lastFixStamp: Date?
    @ObservationIgnored private var lastFixSeenAt: Date?
    @ObservationIgnored private var arrivedAt: Date?
    @ObservationIgnored private var arrivedCoordinate: CLLocationCoordinate2D?
    @ObservationIgnored private var hasDeparted = false
    @ObservationIgnored private var routingToken: UUID?
    @ObservationIgnored private var housekeepingTask: Task<Void, Never>?
    @ObservationIgnored private(set) var autoAdvanceTask: Task<Void, Never>?
    @ObservationIgnored private(set) var recoveryTask: Task<Void, Never>?
    @ObservationIgnored private(set) var timeRefreshTask: Task<Void, Never>?
    @ObservationIgnored private(set) var pendingStartTask: Task<Void, Never>?
    @ObservationIgnored private var didCheckResume = false
    @ObservationIgnored private var resumedDriveID: UUID?
    @ObservationIgnored private var isAttached = false

    init(_ dependencies: Dependencies) {
        location = dependencies.location
        fetcher = dependencies.fetcher
        startRoutes = DriveStartRoutes(fetcher: dependencies.fetcher, phone: dependencies.phoneRoutes)
        store = dependencies.store
        wiring = dependencies.wiring
        archive = dependencies.archive
        recorder = dependencies.recorder
        activity = dependencies.activity
        effects = dependencies.effects
        mirror = dependencies.mirror
        commuteStarts = dependencies.commuteStarts
        uiRoutes = dependencies.uiRoutes
        askLiveTime = dependencies.liveTime
        makeEngine = dependencies.makeEngine
        roads = DriveRoads(source: dependencies.roads)
        recovery = OffRouteRecoveryController(
            fetcher: dependencies.fetcher,
            speak: dependencies.effects.speak,
            haptic: dependencies.effects.haptic,
            now: dependencies.effects.now
        )
    }

    /// Connects the session to the fix stream and the queued start requests. Called once, at launch.
    func attach() {
        guard !isAttached else { return }
        isAttached = true
        location.onFix = { [weak self] fix in self?.ingest(fix) }
        watchPendingStarts()
        drainPendingStarts()
    }

    // MARK: - Start

    @discardableResult
    /// - Parameter saysStart: names the drive aloud once, for a start the driver did not touch the phone for.
    func start(
        _ request: DriveStartRequest, preview: DrivePreviewPolicy = .never, saysStart: Bool = false
    ) async -> DriveStartOutcome {
        if phase == .arrived { end(.superseded) }
        let pausedTrip = phase == .betweenLegs && drive == nil
        guard (phase == .idle || pausedTrip), !isCalculatingRoute else { return .busy }
        if pausedTrip { end(.tripPaused) }

        let token = UUID()
        routingToken = token
        phase = .routing
        isCalculatingRoute = true
        failedStart = nil
        directionQuestion = nil
        if location.wasNeverAsked { location.requestPermission() }

        let outcome = await resolveAndBegin(request, preview: preview, token: token)

        // Cancelled, so whatever became of it no longer matters.
        guard routingToken == token else { return .busy }
        routingToken = nil
        isCalculatingRoute = false
        if phase == .routing { phase = .idle }
        switch outcome {
        case .failed(let failure): failedStart = FailedStart(failure: failure, request: request, preview: preview)
        case .needsDirection(let question): directionQuestion = question
        case .started: if saysStart { sayStart() }
        case .needsPreview, .busy: break
        }
        return outcome
    }

    private func sayStart() {
        guard let drive, guidance == .onRoute, let line = StartLine.text(
            plan: drive.plan, destination: drive.context.destinationName,
            from: location.currentLocation?.coordinate, usualSeconds: drive.usualSeconds
        ) else { return }
        effects.speak(line)
    }

    func dismissDirectionQuestion() {
        directionQuestion = nil
    }

    func dismissFailedStart() {
        failedStart = nil
    }

    private func reportUnattended(_ outcome: DriveStartOutcome, request: DriveStartRequest?) {
        guard case .failed(let failure) = outcome else { return }
        failedStart = FailedStart(failure: failure, request: request, isUnattended: true)
        effects.speak(failure.message)
    }

    /// Starts a route the driver picked on the preview screen.
    func begin(plan: RoutePlan, context: DriveContext) {
        if phase == .arrived { end(.superseded) }
        guard phase == .idle, !isCalculatingRoute else { return }
        beginFresh(plan, context)
        warnOfZones(on: plan)
    }

    private func resolveAndBegin(
        _ request: DriveStartRequest,
        preview: DrivePreviewPolicy,
        token: UUID
    ) async -> DriveStartOutcome {
        switch request {
        case .commute(let id, let direction):
            let fix = direction == nil ? await freshFix(timeout: 5) : location.currentLocation
            guard routingToken == token else { return .busy }
            guard let start = store.commuteStart(
                id: id, direction: direction, location: fix, now: effects.now()
            ) else { return .failed(id == nil && store.areCommutesPaused() ? .paused : .notFound) }
            if let question = start.question { return .needsDirection(question) }
            if let plan = start.savedPlan {
                return await startSaved(
                    plan, context: start.context, preferences: start.preferences, fresh: true, token: token
                )
            }
            let wantsPreview = preview == .always || (preview == .whenCommuteAsks && !start.skipsPreview)
            return await routeAndBegin(
                context: start.context, preferences: start.preferences,
                preview: wantsPreview, fresh: true, token: token
            )

        case .place(let name, let coordinate, _):
            return await routeAndBegin(
                context: .place(name: name, coordinate: coordinate),
                preferences: store.preferences(commuteID: nil),
                preview: preview == .always, fresh: true, token: token
            )

        case .trip(let id):
            guard let leg = store.nextTripLeg(id: id) else { return .failed(.notFound) }
            activeTripID = id
            recovery.reset(keepingBudget: false)
            let outcome = await beginLeg(leg, token: token)
            if !outcome.didStart, routingToken == token { activeTripID = nil }
            return outcome
        }
    }

    private func beginLeg(_ leg: TripLeg, token: UUID) async -> DriveStartOutcome {
        recovery.reset(keepingBudget: true)
        if let plan = leg.savedPlan {
            return await startSaved(
                plan, context: leg.context, preferences: leg.preferences, fresh: false, token: token
            )
        }
        return await routeAndBegin(
            context: leg.context, preferences: leg.preferences,
            preview: false, fresh: false, token: token
        )
    }

    /// A saved route through a no-go zone gives way to a clear one. When none can be had, it is
    /// driven as saved and the zone is named.
    private func startSaved(
        _ plan: RoutePlan,
        context: DriveContext,
        preferences: RoutePreferences,
        fresh: Bool,
        token: UUID
    ) async -> DriveStartOutcome {
        let zones = store.zones(for: context, routeID: plan.savedRouteID)
        let check = zones.validate(plan.zoneCandidate)
        if !check.isValid, let fix = await freshFix(timeout: 10) {
            let answer = await startRoute(
                from: fix, context: context, preferences: preferences, zones: zones, alternates: true
            )
            guard routingToken == token else { return .busy }
            if case .route(let choice)? = answer, choice.warning == nil {
                begin(choice, context, fresh: fresh)
                return .started
            }
        }
        if let fix = await freshFix(timeout: WayIn.answerSeconds), WayIn.isNeeded(for: plan, from: fix) {
            guard routingToken == token else { return .busy }
            let found = await wayIn(to: plan, from: fix, preferences: preferences, zones: zones, token: token)
            guard routingToken == token else { return .busy }
            begin(found, insteadOf: plan, context, fresh: fresh)
            return .started
        }
        guard routingToken == token else { return .busy }
        begin(plan, context, fresh: fresh)
        warnOfZones(on: plan)
        return .started
    }

    private func wayIn(
        to plan: RoutePlan, from fix: CLLocation, preferences: RoutePreferences,
        zones: ZoneAvoidanceService, token: UUID
    ) async -> OffRouteRecoveryController.Outcome? {
        // Ways back passed up on the last drive say nothing about this one.
        recovery.reset(keepingBudget: activeTripID != nil)
        let route = GuidanceRoute(
            polyline: plan.polyline, steps: plan.steps, expectedTravelTime: plan.expectedTravelTime
        )
        let along = RouteGeometry.alongDistance(
            of: fix.coordinate, polyline: route.polyline, cumulative: route.cumulative
        )
        let speed = max(0, fix.speed)
        let course = fix.course >= 0 && speed >= NavigationEngine.courseMinimumSpeedMPS ? fix.course : nil
        let event = OffRouteEvent(
            coordinate: fix.coordinate, courseDegrees: course, speedMPS: speed,
            distanceAlongRoute: along, currentStepIndex: 0
        )
        return await recovery.wayIn(OffRouteRecoveryController.Input(
            event: event,
            plan: plan,
            steps: route.navSteps,
            expectedTravelTime: route.plan.total,
            preferences: preferences,
            zones: zones,
            position: { fix.coordinate },
            isLive: { [weak self] in self?.routingToken == token },
            isOffRoute: { true },
            wayBack: { [roads, effects] in
                await roads.wayBack(WayBackRequest(
                    coordinate: fix.coordinate, speedMPS: speed, courseDegrees: course, spot: nil,
                    route: plan.polyline, distanceAlongRoute: along, expectedTravelTime: route.plan.total,
                    context: CustomRouter.routingContext(
                        preferences: preferences, zones: zones.zones,
                        from: fix.coordinate, to: plan.polyline[plan.polyline.count - 1], departing: effects.now()
                    )
                ))
            }
        ), within: WayIn.answerSeconds)
    }

    /// With no way in, the drive begins on the saved route without showing a turn that is elsewhere.
    private func begin(
        _ found: OffRouteRecoveryController.Outcome?, insteadOf saved: RoutePlan,
        _ context: DriveContext, fresh: Bool
    ) {
        let plan: RoutePlan
        var isFromPhone = false
        switch found {
        case .spliced(let way, _), .rerouted(let way), .directToDestination(let way):
            plan = way
        case .foundOnPhone(let way, _):
            plan = way
            isFromPhone = true
        case .failed, .dropped, nil:
            begin(saved, context, fresh: fresh)
            drive?.engine.beginOffRoute()
            warnOfZones(on: saved)
            return
        }
        begin(plan, context, fresh: fresh)
        if !plan.isSaved {
            mirror.suppressRerouteAfterRecovery(abandonedRouteID: saved.savedRouteID, at: effects.now())
        }
        warnOfZones(on: plan)
        if isFromPhone { beginLiveCheck() }
    }

    private func routeAndBegin(
        context: DriveContext,
        preferences: RoutePreferences,
        preview: Bool,
        fresh: Bool,
        token: UUID
    ) async -> DriveStartOutcome {
        guard context.destination != nil else { return .failed(.notFound) }
        guard let fix = await freshFix(timeout: 10) else { return .failed(.noLocation) }
        guard routingToken == token else { return .busy }

        let zones = store.zones(for: context, routeID: nil)
        let answer = await startRoute(
            from: fix, context: context, preferences: preferences, zones: zones,
            alternates: preview || !zones.zones.isEmpty
        )
        guard routingToken == token else { return .busy }
        let choice: DriveRouteChoice.Start
        switch answer {
        case .route(let found): choice = found
        case .missing(let gap)?: return .failed(.noRoute(gap, to: context.destinationName))
        case nil: return .failed(.notFound)
        }
        var context = context
        context.preferences = preferences

        // The preview screen draws Apple's routes. A detour and a route found on the phone are not among them.
        if preview, !choice.isDetour, choice.phoneNotice == nil {
            return .needsPreview(DrivePreview(
                routes: Array(choice.routes.prefix(3)), context: context, preferences: preferences
            ))
        }
        begin(choice, context, fresh: fresh)
        return .started
    }

    private func begin(_ choice: DriveRouteChoice.Start, _ context: DriveContext, fresh: Bool) {
        let plan = choice.routes[0].adhocPlan
        begin(plan, context, fresh: fresh)
        warnOfZones(on: plan, after: choice.phoneNotice)
        if choice.phoneNotice != nil { beginLiveCheck() }
    }

    private func startRoute(
        from fix: CLLocation,
        context: DriveContext,
        preferences: RoutePreferences,
        zones: ZoneAvoidanceService,
        alternates: Bool
    ) async -> DriveStartRoutes.Answer? {
        guard let destination = context.destination else { return nil }
        return await startRoutes.find(
            from: fix, to: destination, preferences: preferences, zones: zones,
            alternates: alternates, now: effects.now()
        )
    }

    /// Shown until the last zone is behind the car, and said once for each new route.
    private func warnOfZones(on plan: RoutePlan, isNewRoute: Bool = true, after notice: String? = nil) {
        guard let drive, let first = plan.polyline.first, let last = plan.polyline.last else { return }
        let check = drive.zones.validate(
            plan.zoneCandidate,
            ends: ZoneTripEnds(origin: first, destination: drive.context.destination ?? last)
        )
        zoneWarning = check.warning
        zonesEndAt = check.violations.flatMap(\.visits).map(\.end).max() ?? 0
        let lines = [notice, check.warning].compactMap { $0 }
        if isNewRoute, !lines.isEmpty { effects.speak(lines.joined(separator: ". ") + ".") }
    }

    /// A fix young and tight enough to start from. The last one from before the app was
    /// suspended is somewhere else.
    private func freshFix(timeout: TimeInterval) async -> CLLocation? {
        await location.freshLocation(
            maxAge: Self.maxFixAge, maxAccuracy: Self.startAccuracy, timeout: timeout
        )
    }

    private func begin(_ plan: RoutePlan, _ context: DriveContext, fresh: Bool) {
        if let tripID = context.tripID { store.tripLegStarted(id: tripID, now: effects.now()) }
        if fresh {
            beginFresh(plan, context)
        } else {
            install(plan: plan, context: context, id: UUID(), startedAt: effects.now())
        }
    }

    private func beginFresh(_ plan: RoutePlan, _ context: DriveContext) {
        recovery.reset(keepingBudget: false)
        if let commuteID = context.commuteID {
            effects.clearCommuteAlerts(commuteID)
            if let direction = context.direction { store.commuteDriveBegan(commuteID: commuteID, direction: direction) }
        }
        install(plan: plan, context: context, id: UUID(), startedAt: effects.now())
    }

    private func install(plan: RoutePlan, context: DriveContext, id: UUID, startedAt: Date) {
        let engine = makeEngine()
        engine.onOffRoute = { [weak self, weak engine] event in
            guard let self, let engine else { return }
            self.offRouteFired(event, engine: engine)
        }
        savedDrive = nil
        zoneWarning = nil
        wayAroundOffer = nil
        ownRouteID = plan.savedRouteID
        waysFollowed = []
        drive = ActiveDrive(
            id: id, engine: engine, plan: plan, context: context,
            zones: store.zones(for: context, routeID: plan.savedRouteID), startedAt: startedAt
        )
        recordRoute()
        findUsualTime()
        location.startUpdating()
        location.enableNavigationMode()
        guide(engine, on: plan, isNewDrive: true)
        lookForTurns(of: plan)
        wiring.wire(engine, savedRouteID: plan.savedRouteID)
        feedFloor = effects.now().addingTimeInterval(-5)
        lastTouchAt = nil
        arrivedAt = nil
        hasDeparted = false

        observe()
        activity.start(
            context.destinationName,
            engine,
            context.leg.map {
                TripActivityContext(tripName: $0.tripName, legIndex: $0.legIndex, totalLegs: $0.totalLegs)
            }
        )
        effects.keepScreenAwake(true)

        phase = .active
        tripArrival = nil
        awaitingNextLeg = false
        updateLocationHealth()
        persistSnapshot()
        startHousekeeping()
    }

    /// Puts the engine on a route. Mid-drive the same engine carries on, so the alerts already
    /// given and the pace seen so far stay.
    private func guide(_ engine: NavigationEngine, on plan: RoutePlan, isNewDrive: Bool) {
        engine.startNavigation(
            polyline: plan.polyline,
            steps: plan.steps,
            expectedTravelTime: plan.expectedTravelTime,
            preservingAlerts: !isNewDrive,
            destination: drive?.context.destination,
            checksSavedTime: plan.isSaved
        )
        routeToken = UUID()
        timeRefreshTask?.cancel()
        timeRefreshTask = nil
        liveTime = LiveTimeSchedule()
        roads.follow(plan.polyline)
        routeNeedingTurns = nil
        newTurns = nil
        endLiveCheck()
        lacksLiveTraffic = false
    }

    /// Trips are not kept as drives.
    private func recordRoute() {
        guard let drive, drive.context.tripID == nil else { return }
        recorder.begin(
            id: drive.id, commuteID: drive.context.commuteID, direction: drive.context.direction,
            routeID: drive.plan.savedRouteID, at: drive.startedAt
        )
    }

    /// A resumed drive began where its recording does, not where the app came back.
    private func findUsualTime() {
        guard let drive, let commuteID = drive.context.commuteID, let direction = drive.context.direction,
              drive.context.tripID == nil,
              let start = recorder.points.first?.coordinate ?? location.currentLocation?.coordinate
        else {
            self.drive?.usualSeconds = nil
            return
        }
        let usual = store.usualSeconds(
            commuteID: commuteID, direction: direction, routeID: drive.plan.savedRouteID,
            startingAt: start, now: drive.startedAt
        )
        self.drive?.usualSeconds = usual
    }

    /// The usual time was measured with traffic, so only a time with traffic is held against it.
    private func usualDeltaMinutes(of drive: ActiveDrive) -> Int? {
        guard let usual = drive.usualSeconds, liveTime.hasLiveTime, drive.engine.etaSeconds > 0 else { return nil }
        let expected = effects.now().timeIntervalSince(drive.startedAt) + drive.engine.etaSeconds
        return Int(((expected - usual) / 60).rounded())
    }

    private func observe() {
        guard let drive else { return }
        let models = store.models(for: drive.context)
        mirror.startObserving(
            engine: drive.engine,
            commute: models.commute,
            direction: drive.context.direction,
            trip: models.trip,
            destinationName: drive.context.destinationName,
            routeID: drive.plan.savedRouteID
        )
    }

    // MARK: - Feed

    func ingest(_ fix: CLLocation) {
        guard let drive, fix.timestamp != lastFixStamp else { return }
        guard fix.horizontalAccuracy >= 0, fix.timestamp >= feedFloor else { return }
        lastFixStamp = fix.timestamp
        lastFixSeenAt = effects.now()
        lastFix = fix
        updateLocationHealth()
        let engine = drive.engine

        switch phase {
        case .active:
            engine.updateLocation(fix, road: roads.read(fix))
            recorder.append(fix)
            noteDeparture(at: fix)
            if engine.hasArrived {
                handleArrival(on: fix)
            } else {
                if !engine.isOffRoute, recovery.pendingEvent != nil, !recovery.isInFlight {
                    recovery.returnedToRoute()
                }
                if zoneWarning != nil, !engine.isOffRoute,
                   let along = engine.navPose?.distanceAlongRoute, along > zonesEndAt { zoneWarning = nil }
                tendRoute(engine)
                tendLiveTime(engine)
                activity.update(engine, usualDeltaMinutes(of: drive))
                touchArchive()
            }
        case .arrived:
            engine.updateLocation(fix)
            endIfLeftDestination(fix)
        case .betweenLegs:
            engine.updateLocation(fix)
        case .idle, .routing:
            break
        }
    }

    private func noteDeparture(at fix: CLLocation) {
        guard !hasDeparted, let drive, let commuteID = drive.context.commuteID, let direction = drive.context.direction,
              fix.horizontalAccuracy <= Self.weakFixAccuracy, let start = recorder.points.first?.coordinate,
              DriveGeometry.meters(start, fix.coordinate) >= Self.departureMeters else { return }
        hasDeparted = true
        store.logDeparture(commuteID: commuteID, direction: direction, startedAt: drive.startedAt)
    }

    private func touchArchive() {
        let now = effects.now()
        if let lastTouchAt, now.timeIntervalSince(lastTouchAt) < Self.snapshotSeconds { return }
        lastTouchAt = now
        archive.touch(lastFixAt: now)
    }

    private func updateLocationHealth() {
        let health = location.health(now: effects.now())
        if health != locationHealth { locationHealth = health }
    }

    // MARK: - Roads

    /// What the roads under the route add to it once they are on the phone.
    private func tendRoute(_ engine: NavigationEngine) {
        let token = routeToken
        roads.trackRoute(around: engine.navPose?.distanceAlongRoute ?? 0) { [weak self, weak engine] track in
            guard let self, let engine, self.isLive(engine, token: token) else { return }
            engine.useRoads(track)
        }
        findTurns(engine)
        swapInTurns(engine)
        checkLiveTraffic(engine)
    }

    private func lookForTurns(of plan: RoutePlan) {
        routeNeedingTurns = plan.savedRouteID.flatMap { id in
            store.needsRoadTurns(routeID: id) && isSavedLine(plan.polyline, routeID: id) ? id : nil
        }
        nextTurnLookup = .distantPast
    }

    /// False for a drive resumed on a way back to the route, and for a route redrawn since.
    private func isSavedLine(_ line: [CLLocationCoordinate2D], routeID: UUID) -> Bool {
        guard let saved = store.savedPlan(routeID: routeID)?.polyline, saved.count == line.count else { return false }
        return zip(saved, line).allSatisfy {
            abs($0.latitude - $1.latitude) < 2e-6 && abs($0.longitude - $1.longitude) < 2e-6
        }
    }

    private func findTurns(_ engine: NavigationEngine) {
        guard let routeID = routeNeedingTurns, let line = drive?.plan.polyline,
              turnTask == nil, effects.now() >= nextTurnLookup else { return }
        let token = routeToken
        nextTurnLookup = effects.now().addingTimeInterval(Self.turnLookupSeconds)
        turnTask = Task { @MainActor [weak self, roads] in
            let found = await roads.turns(along: line)
            guard let self else { return }
            self.turnTask = nil
            if case .turns(let turns) = found, self.isSavedLine(line, routeID: routeID) {
                self.store.saveRoadTurns(turns, routeID: routeID)
            }
            guard self.isLive(engine, token: token) else { return }
            switch found {
            case .notCached:
                break
            case .unclear:
                self.routeNeedingTurns = nil
            case .turns(let turns):
                self.routeNeedingTurns = nil
                self.newTurns = turns.map(\.navStep)
            }
        }
    }

    private func swapInTurns(_ engine: NavigationEngine) {
        guard let newTurns, guidance == .onRoute, !recovery.isInFlight,
              engine.stepDistanceRaw > Self.turnSwapMeters else { return }
        self.newTurns = nil
        drive?.plan.steps = newTurns
        engine.replaceSteps(newTurns)
        persistSnapshot()
    }

    // MARK: - Checking a route found on the phone against live traffic

    private func beginLiveCheck() {
        liveCheck.begin()
        mirror.holdsSuggestions = true
        nextLiveCheck = effects.now()
        lacksLiveTraffic = true
        persistSnapshot()
    }

    private func endLiveCheck() {
        nextLiveCheck = nil
        mirror.holdsSuggestions = false
    }

    private func checkLiveTraffic(_ engine: NavigationEngine) {
        guard let due = nextLiveCheck, effects.now() >= due, liveCheckTask == nil, !engine.isOffRoute,
              let drive, let position = engine.currentCoordinate, let destination = drive.plan.destination
        else { return }
        let token = routeToken
        let preferences = routePreferences(of: drive)
        let zones = drive.zones
        liveCheckTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let fetched = (try? await self.fetcher.routes(
                from: position, to: destination, preferences: preferences, alternates: true
            )) ?? []
            self.liveCheckTask = nil
            guard self.isLive(engine, token: token) else { return }
            let ends = ZoneTripEnds(origin: position, destination: destination)
            let routes = zones.leastCrossing(fetched.map(\.zoneCandidate), ends: ends).map { fetched[$0.index] }
            self.weigh(routes, from: engine.currentCoordinate ?? position, engine: engine)
        }
    }

    private func weigh(_ routes: [FetchedRoute], from position: CLLocationCoordinate2D, engine: NavigationEngine) {
        guard let drive else { return }
        let speed = max(0, lastFix?.speed ?? 0)
        let verdict = liveCheck.evaluate(
            current: LiveRouteCheck.Option(
                polyline: DirectionsService.remainingPolyline(
                    of: drive.plan.polyline, from: position, distanceAlongRoute: engine.navPose?.distanceAlongRoute
                ),
                seconds: engine.etaSeconds
            ),
            live: routes.map {
                LiveRouteCheck.Option(
                    polyline: $0.polyline, seconds: $0.expectedTravelTime, beginsWithUTurn: $0.beginsWithUTurn
                )
            },
            car: LiveRouteCheck.Car(
                coordinate: position, courseDegrees: lastFix.flatMap { $0.course >= 0 ? $0.course : nil }, speedMPS: speed
            ),
            now: effects.now()
        )
        switch verdict {
        case .checkAgain(let wait):
            nextLiveCheck = effects.now().addingTimeInterval(wait)
        case .keep:
            endLiveCheck()
            liveTime.askSoon()
        case .switchTo(let index):
            let savedRouteID = drive.plan.savedRouteID
            restart(engine, on: routes[index].adhocPlan, saying: "Rerouting")
            ownRouteID = nil
            mirror.suppressRerouteAfterRecovery(abandonedRouteID: savedRouteID, at: effects.now())
        }
    }

    // MARK: - Off-route recovery

    func offRouteFired(_ event: OffRouteEvent, engine: NavigationEngine) {
        guard let drive, drive.engine === engine, phase == .active else { return }
        if followUsualWayAround(event, engine: engine) { return }
        recovery.eventFired(event)
        if recovery.isAttemptDue {
            launchRecovery(event, engine: engine)
        } else if !recovery.isInFlight {
            engine.clearOffRouteRecovery()
        }
    }

    /// Redraws the line the way the driver went around here on an earlier day, with no word and no buzz.
    private func followUsualWayAround(_ event: OffRouteEvent, engine: NavigationEngine) -> Bool {
        guard let drive, let routeID = ownRouteID, drive.plan.savedRouteID == routeID,
              let around = store.planAround(
                  routeID: routeID, event: event, context: drive.context, now: effects.now(), except: waysFollowed
              ) else { return false }
        waysFollowed.insert(around.wayID)
        recovery.returnedToRoute()
        put(engine, on: around.plan)
        persistSnapshot()
        return true
    }

    func answerWayAround(_ takesIt: Bool) {
        guard let offer = wayAroundOffer else { return }
        wayAroundOffer = nil
        store.answerWayAround(offer, takesIt: takesIt)
    }

    private func launchRecovery(_ event: OffRouteEvent, engine: NavigationEngine) {
        guard let drive, drive.engine === engine, recovery.reserve() else { return }
        let token = routeToken
        let input = OffRouteRecoveryController.Input(
            event: event,
            plan: drive.plan,
            steps: engine.steps,
            expectedTravelTime: engine.originalExpectedTravelTime,
            preferences: routePreferences(of: drive),
            zones: drive.zones,
            position: { [weak engine] in engine?.currentCoordinate },
            isLive: { [weak self, weak engine] in
                guard let self, let engine else { return false }
                return self.isLive(engine, token: token)
            },
            isOffRoute: { [weak engine] in engine?.isOffRoute ?? false },
            wayBack: { [weak self, weak engine] in
                guard let self, let engine else { return nil }
                return await self.wayBack(from: event, engine: engine)
            }
        )
        recoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.recovery.attempt(input)
            self.apply(outcome, to: engine, token: token)
        }
    }

    private func wayBack(from event: OffRouteEvent, engine: NavigationEngine) async -> WayBack? {
        guard let drive, let end = drive.plan.destination else { return nil }
        let position = engine.currentCoordinate ?? event.coordinate
        let isMoving = lastFix.map { $0.speed >= 0 && $0.course >= 0 } ?? false
        let road = roads.position.flatMap { $0.confidence >= NavigationEngine.placementConfidence ? $0 : nil }
        return await roads.wayBack(WayBackRequest(
            coordinate: position,
            speedMPS: isMoving ? lastFix?.speed ?? event.speedMPS : event.speedMPS,
            courseDegrees: isMoving ? lastFix?.course : event.courseDegrees,
            spot: road.map { RoadSpot($0) },
            route: drive.plan.polyline,
            distanceAlongRoute: event.distanceAlongRoute,
            expectedTravelTime: engine.originalExpectedTravelTime,
            context: CustomRouter.routingContext(
                preferences: routePreferences(of: drive), zones: drive.zones.zones,
                from: position, to: end, departing: effects.now()
            )
        ))
    }

    private func routePreferences(of drive: ActiveDrive) -> RoutePreferences {
        drive.context.preferences ?? store.preferences(commuteID: drive.context.commuteID)
    }

    private func isLive(_ engine: NavigationEngine, token: UUID) -> Bool {
        guard let drive, routeToken == token, drive.engine === engine else { return false }
        return phase == .active && engine.isNavigating && !engine.hasArrived
    }

    private func apply(_ outcome: OffRouteRecoveryController.Outcome, to engine: NavigationEngine, token: UUID) {
        guard isLive(engine, token: token) else { return }
        switch outcome {
        case .spliced(let plan, let abandonedRouteID):
            restart(engine, on: plan, saying: "Rerouting to rejoin your route")
            mirror.suppressRerouteAfterRecovery(abandonedRouteID: abandonedRouteID, at: effects.now())
        case .rerouted(let plan), .directToDestination(let plan):
            restart(engine, on: plan, saying: "Rerouting")
        case .foundOnPhone(let plan, let abandonedRouteID):
            restart(engine, on: plan, saying: plan.isSaved ? "Rerouting to rejoin your route" : "Rerouting")
            mirror.suppressRerouteAfterRecovery(abandonedRouteID: abandonedRouteID, at: effects.now())
            beginLiveCheck()
        case .failed, .dropped:
            engine.clearOffRouteRecovery()
        }
    }

    private func put(_ engine: NavigationEngine, on plan: RoutePlan) {
        drive?.plan = plan
        recordRoute()
        guide(engine, on: plan, isNewDrive: false)
        mirror.activeRouteCoords = plan.polyline
        wiring.rewarm(engine)
    }

    private func restart(_ engine: NavigationEngine, on plan: RoutePlan, saying line: String) {
        put(engine, on: plan)
        effects.haptic(.rerouteSuggestion)
        engine.announceRerouting(line)
        warnOfZones(on: plan)
        persistSnapshot()
    }

    // MARK: - Live time

    private func tendLiveTime(_ engine: NavigationEngine) {
        let now = effects.now()
        if !lacksLiveTraffic, liveTime.isMissing(at: now) { lacksLiveTraffic = true }
        guard liveTime.isDue(at: now), guidance == .onRoute, locationHealth == .ok,
              let drive, let pose = engine.navPose, let position = engine.currentCoordinate else { return }
        let ahead = DirectionsService.remainingPolyline(
            of: drive.plan.polyline, from: position, distanceAlongRoute: pose.distanceAlongRoute
        )
        guard ahead.count >= 2 else { return }
        let token = routeToken
        liveTime.asked(at: now)
        timeRefreshTask = Task { @MainActor [weak self, askLiveTime] in
            let seconds = try? await askLiveTime(position, ahead)
            guard let self, self.isLive(engine, token: token) else { return }
            guard self.liveTime.answered(now), let seconds, !engine.isOffRoute,
                  engine.refreshRemainingTravelTime(seconds - self.effects.now().timeIntervalSince(now))
            else { return }
            self.liveTime.hasLiveTime = true
            self.lacksLiveTraffic = false
        }
    }

    // MARK: - Arrival

    private func handleArrival(on fix: CLLocation) {
        guard let drive else { return }
        if let tripID = drive.context.tripID {
            handleTripArrival(tripID: tripID)
            return
        }
        phase = .arrived
        arrivedAt = effects.now()
        arrivedCoordinate = fix.coordinate
        activity.update(drive.engine, nil)
        location.disableNavigationMode()
        effects.keepScreenAwake(false)
        recorder.markArrived(at: fix.timestamp)
        saveDriveIfNeeded(completed: true)
        if let commuteID = drive.context.commuteID, let direction = drive.context.direction {
            mirror.syncFromEngine(drive.engine)
            mirror.hasArrived = true
            effects.showWayBack(commuteID, direction)
        }
    }

    private func endIfLeftDestination(_ fix: CLLocation) {
        guard phase == .arrived, let arrivedCoordinate else { return }
        guard fix.horizontalAccuracy <= Self.weakFixAccuracy else { return }
        if DriveGeometry.meters(fix.coordinate, arrivedCoordinate) > Self.arrivedLeaveMeters {
            end(.arrivedAndLeft)
        }
    }

    private func handleTripArrival(tripID: UUID) {
        switch store.arriveAtTripStop(tripID: tripID, now: effects.now()) {
        case .tripMissing:
            end(.tripDeleted)
        case .completed(let name):
            tripArrival = TripArrivalNotice(
                id: UUID(), arrivedStopName: name, nextStopName: nil, tripCompleted: true
            )
            end(.tripCompleted)
        case .nextLeg(let name, let next):
            tripArrival = TripArrivalNotice(
                id: UUID(), arrivedStopName: name,
                nextStopName: next.context.destinationName, tripCompleted: false
            )
            phase = .betweenLegs
            activity.hold()
            if next.isContinuous {
                scheduleAutoAdvance()
            } else {
                pauseForNextLegChoice()
            }
        }
    }

    // MARK: - Trip legs

    private func scheduleAutoAdvance() {
        autoAdvanceTask?.cancel()
        autoAdvanceTask = Task { @MainActor [weak self] in
            await self?.effects.sleep(.seconds(3))
            guard let self, !Task.isCancelled else { return }
            self.autoAdvanceTask = nil
            await self.runAdvance()
        }
    }

    /// The driver takes over between legs: the finished leg stands down and
    /// the trip waits for a choice.
    func pauseForNextLegChoice() {
        guard phase == .betweenLegs, activeTripID != nil else { return }
        autoAdvanceTask?.cancel()
        autoAdvanceTask = nil
        stopDrive()
        awaitingNextLeg = true
    }

    /// The driver chose the next leg. The prompt closes at once; the route
    /// fetch follows.
    func continueTrip() {
        guard phase == .betweenLegs, activeTripID != nil else { return }
        awaitingNextLeg = false
        Task { @MainActor [weak self] in await self?.advanceLeg() }
    }

    func advanceLeg() async {
        autoAdvanceTask?.cancel()
        autoAdvanceTask = nil
        await runAdvance()
    }

    private func runAdvance() async {
        guard let tripID = activeTripID, phase == .betweenLegs, !isCalculatingRoute else { return }
        let notice = tripArrival
        awaitingNextLeg = false
        tripArrival = nil
        stopDrive()

        guard let leg = store.currentTripLeg(id: tripID) else {
            end(.tripDeleted)
            return
        }
        let token = UUID()
        routingToken = token
        isCalculatingRoute = true
        let outcome = await beginLeg(leg, token: token)
        guard routingToken == token else { return }
        routingToken = nil
        isCalculatingRoute = false

        if !outcome.didStart {
            activity.end(.cancelled)
            tripArrival = notice
            awaitingNextLeg = true
            reportUnattended(outcome, request: nil)
        }
    }

    func dismissTripArrival() {
        tripArrival = nil
    }

    // MARK: - Route switch

    @discardableResult
    func switchRoute(to routeID: UUID) -> Bool {
        guard let drive, phase == .active else { return false }
        guard let plan = store.savedPlan(routeID: routeID) else {
            mirror.rerouteSuggestion = nil
            return false
        }
        recovery.reset(keepingBudget: false)
        ownRouteID = nil
        self.drive?.plan = plan
        self.drive?.zones = store.zones(for: drive.context, routeID: routeID)
        guide(drive.engine, on: plan, isNewDrive: false)
        lookForTurns(of: plan)
        wiring.wire(drive.engine, savedRouteID: routeID)
        warnOfZones(on: plan)
        recordRoute()
        findUsualTime()
        observe()
        persistSnapshot()
        return true
    }

    // MARK: - Reports

    /// The driver just named this camera, so it is not announced back to them.
    func reportCamera(_ kind: CameraReportKind, at coordinate: CLLocationCoordinate2D, heading: Double?) {
        guard let alertID = effects.reportCamera(kind, coordinate, heading) else { return }
        drive?.engine.markCameraAlerted(alertID)
    }

    // MARK: - End

    /// Every way a drive ends comes through here.
    @discardableResult
    func end(_ reason: DriveEndReason) -> EndedDrive? {
        autoAdvanceTask?.cancel()
        autoAdvanceTask = nil
        routingToken = nil
        isCalculatingRoute = false

        let tripID = activeTripID ?? drive?.context.tripID
        let arrived = phase == .arrived
        let ended = saveDriveIfNeeded(completed: arrived)
        if drive != nil || phase == .betweenLegs {
            stopDrive()
            activity.end(arrived || reason == .tripCompleted ? .arrived : .cancelled)
        }
        if let tripID, reason != .tripCompleted, reason != .tripDeleted {
            store.pauseTrip(id: tripID, now: effects.now())
        }
        activeTripID = nil
        awaitingNextLeg = false
        if reason != .tripCompleted { tripArrival = nil }
        phase = .idle
        locationHealth = .ok
        return ended
    }

    private func stopDrive() {
        guard let drive else { return }
        wiring.cancel()
        drive.engine.onOffRoute = nil
        drive.engine.stopNavigation()
        mirror.stopObserving()
        location.disableNavigationMode()
        effects.keepScreenAwake(false)
        archive.clear()
        timeRefreshTask?.cancel()
        roads.stop()
        routeNeedingTurns = nil
        newTurns = nil
        endLiveCheck()
        lacksLiveTraffic = false
        self.drive = nil
        savedDrive = nil
        zoneWarning = nil
        arrivedAt = nil
    }

    /// The offer was shown, so the reminder that would repeat it is dropped.
    func clearRouteSaveOffer() {
        routeSaveOffer = nil
        effects.cancelRouteSavePrompt()
    }

    // MARK: - Saving

    @discardableResult
    private func saveDriveIfNeeded(completed: Bool) -> EndedDrive? {
        guard let drive, drive.context.tripID == nil else { return nil }
        if let savedDrive, savedDrive.id == drive.id { return savedDrive }
        // First, so a kill while saving cannot resume a finished drive.
        archive.clear()
        let points = recorder.points
        let recordID = recorder.finish()
        if let commuteID = drive.context.commuteID, let direction = drive.context.direction {
            let here = points.last?.coordinate ?? location.currentLocation?.coordinate
            store.commuteDriveEnded(CommuteDriveEnd(
                commuteID: commuteID, direction: direction, arrived: completed,
                startedAt: drive.startedAt, endedAt: effects.now(),
                start: points.first?.coordinate ?? here, end: here, destination: drive.context.destination
            ))
        }
        guard points.count >= 2 else { return nil }

        var ended = EndedDrive(
            id: drive.id,
            points: points,
            commuteID: drive.context.commuteID,
            direction: drive.context.direction,
            completed: completed,
            recordID: recordID,
            offersRouteSave: false
        )
        if let recordID, let commuteID = drive.context.commuteID, let direction = drive.context.direction,
           store.offersRouteSave(points: points, commuteID: commuteID, direction: direction) {
            ended.offersRouteSave = true
            routeSaveOffer = ended
            effects.scheduleRouteSavePrompt(drive.context.destinationName, recordID)
        }
        if completed, let ownRouteID {
            wayAroundOffer = store.noteWaysAround(
                routeID: ownRouteID, points: points, context: drive.context, now: effects.now(),
                mayAsk: !ended.offersRouteSave
            )
        }
        savedDrive = ended
        return ended
    }

    // MARK: - Housekeeping

    private func startHousekeeping() {
        guard housekeepingTask == nil else { return }
        housekeepingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.phase != .idle else { break }
                self.housekeep()
            }
            self?.housekeepingTask = nil
        }
    }

    func housekeep() {
        guard let drive else { return }
        updateLocationHealth()
        let now = effects.now()
        if let lastFixSeenAt, now.timeIntervalSince(lastFixSeenAt) > Self.feedSilenceSeconds,
           drive.engine.currentSpeedMph != 0 {
            drive.engine.currentSpeedMph = 0
        }
        switch phase {
        case .active:
            tendLiveTime(drive.engine)
        case .arrived:
            if let arrivedAt, now.timeIntervalSince(arrivedAt) >= Self.arrivedAutoEndSeconds {
                end(.arrivedAndLeft)
            }
        default:
            break
        }
    }

    // MARK: - Queued starts

    private func watchPendingStarts() {
        withObservationTracking {
            _ = commuteStarts.version
            _ = uiRoutes.version
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.drainPendingStarts()
                self?.watchPendingStarts()
            }
        }
    }

    func drainPendingStarts() {
        let now = effects.now()
        if let action = commuteStarts.consume(now: now) {
            let request: DriveStartRequest
            switch action {
            case .specific(let commuteId, let direction):
                request = .commute(id: commuteId, direction: direction)
            case .firstActive:
                request = .commute(id: nil, direction: nil)
            }
            startUnattended(request)
        }
        if let place = uiRoutes.consumeNavigation(now: now) {
            startUnattended(.place(name: place.name, coordinate: place.coordinate, address: nil))
        }
    }

    private func startUnattended(_ request: DriveStartRequest) {
        pendingStartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.reportUnattended(await self.start(request, saysStart: true), request: request)
        }
    }

    // MARK: - Resume after a kill

    private func persistSnapshot() {
        guard let drive else { return }
        archive.save(DriveSnapshot(
            driveID: drive.id,
            startedAt: drive.startedAt,
            lastFixAt: effects.now(),
            isSavedRoute: drive.plan.isSaved,
            savedRouteID: drive.plan.savedRouteID,
            encodedPolyline: PolylineEncoder.encode(drive.plan.polyline, precision: 6),
            steps: drive.plan.steps.map(SavedStep.init(_:)),
            expectedTravelTime: drive.plan.expectedTravelTime,
            commuteID: drive.context.commuteID,
            directionRaw: drive.context.direction?.rawValue,
            tripID: drive.context.tripID,
            destinationName: drive.context.destinationName,
            destinationLatitude: drive.context.destination?.latitude,
            destinationLongitude: drive.context.destination?.longitude,
            lacksLiveTraffic: nextLiveCheck != nil
        ))
    }

    enum AppClose {
        case now
        /// iOS had already stopped the app, so it only hears of the swipe at the next launch.
        case beforeThisLaunch
    }

    /// The driver swiped the app away, which ends the drive. A drive started since that swipe goes on.
    func appWasClosed(_ close: AppClose) {
        switch close {
        case .now:
            if phase != .idle { _ = end(.userEnded) }
        case .beforeThisLaunch:
            if let drive {
                if drive.id == resumedDriveID { _ = end(.userEnded) }
            } else {
                archive.clear()
            }
        }
    }

    /// Picks an interrupted drive back up. Runs once per launch, from the
    /// first scene to connect.
    func resumeInterruptedDrive() {
        guard !didCheckResume else { return }
        didCheckResume = true
        // Runs last, so the drive being resumed is already open and is not stored as a finished one.
        defer { recorder.recoverInterrupted() }
        guard phase == .idle, let snapshot = archive.load() else { return }
        let direction = snapshot.directionRaw.flatMap(CommuteDirection.init(rawValue:))
        let polyline = PolylineEncoder.decode(snapshot.encodedPolyline, precision: 6)
        let isRecent = effects.now().timeIntervalSince(snapshot.lastFixAt) <= Self.resumeWindow

        guard snapshot.version == DriveSnapshot.currentVersion, isRecent,
              polyline.count >= 2, !snapshot.steps.isEmpty else {
            archive.clear()
            return
        }

        let leg = snapshot.tripID.flatMap { store.currentTripLeg(id: $0) }
        let tripID = leg == nil ? nil : snapshot.tripID
        let routeStillSaved = snapshot.savedRouteID.map { store.savedPlan(routeID: $0) != nil } ?? false
        let plan = RoutePlan(
            kind: snapshot.isSavedRoute ? .saved(routeID: routeStillSaved ? snapshot.savedRouteID : nil) : .adhoc,
            polyline: polyline,
            steps: snapshot.steps.map(\.toNavStep),
            expectedTravelTime: snapshot.expectedTravelTime,
            mkRoute: nil
        )
        var destination: CLLocationCoordinate2D?
        if let latitude = snapshot.destinationLatitude, let longitude = snapshot.destinationLongitude {
            destination = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        }
        let context = DriveContext(
            commuteID: snapshot.commuteID, direction: direction,
            tripID: tripID, leg: leg?.context.leg,
            destinationName: snapshot.destinationName,
            destination: destination ?? polyline.last, origin: nil, preferences: nil
        )

        recorder.resume(id: snapshot.driveID)
        recovery.reset(keepingBudget: false)
        activeTripID = tripID
        resumedDriveID = snapshot.driveID
        install(plan: plan, context: context, id: snapshot.driveID, startedAt: snapshot.startedAt)
        if snapshot.lacksLiveTraffic == true { beginLiveCheck() }
        warnOfZones(on: plan, isNewRoute: false)
        effects.speak("Resuming navigation to \(snapshot.destinationName).")
    }
}

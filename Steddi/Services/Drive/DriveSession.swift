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
        var makeEngine: () -> NavigationEngine
    }

    static let maxFixAge: TimeInterval = 10
    static let startAccuracy: CLLocationAccuracy = 100
    static let snapshotSeconds: TimeInterval = 10
    static let timeRefreshSeconds: TimeInterval = 5 * 60
    static let resumeWindow: TimeInterval = 30 * 60
    static let arrivedAutoEndSeconds: TimeInterval = 10 * 60
    /// Stopped near the door and then this far away, the driver only dropped something off.
    static let arrivedLeaveMeters: Double = 500
    /// This far away the car is not looking for the entrance any more, stopped or not.
    static let arrivedLostMeters: Double = 805
    /// Past a trip stop by this much without stopping, the driver is not going to. Past a place, the
    /// driver has missed the entrance.
    static let stopPassedMeters: Double = 152
    static let wayBackSeconds: TimeInterval = 30
    static let waysBack = 2
    static let falseStartSeconds: TimeInterval = 120
    static let falseStartMeters: Double = 805
    static let nextLegLookSeconds: TimeInterval = 30
    static let nextLegRetrySeconds: TimeInterval = 2 * 60
    static let feedSilenceSeconds: TimeInterval = 5
    static let turnLookupSeconds: TimeInterval = 10
    /// New turns are not swapped in this close to the next one.
    static let turnSwapMeters: Double = 400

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
    /// At a stop of a trip that goes on by itself: the next turn is shown, and nothing is said until the car leaves.
    private(set) var isAtTripStop = false
    /// The route of the leg after this one, when it is known.
    private(set) var nextLeg: KeptLeg?
    /// The car has parked after an arrival, so the map has done its work.
    private(set) var isParked = false
    /// False when the last drive closed by itself. Nothing covers the screen then.
    private(set) var wasEndedByDriver = false
    private(set) var failedStart: FailedStart?
    /// The time on screen comes from speed limits alone, until Apple's replaces it.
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
    @ObservationIgnored private let makeEngine: () -> NavigationEngine
    @ObservationIgnored let recovery: OffRouteRecoveryController
    @ObservationIgnored let roads: DriveRoads

    @ObservationIgnored private var savedDrive: EndedDrive?
    @ObservationIgnored private var remindedCommuteID: UUID?
    /// The first route on the preview screen, when a zone put it first.
    @ObservationIgnored private var previewedDetour: ZoneDetour?
    @ObservationIgnored private var lastTouchAt: Date?
    @ObservationIgnored private var lastTimeRefreshAt = Date.distantPast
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
    @ObservationIgnored private var parking: ParkingWatch?
    @ObservationIgnored private var isCarConnected = false
    @ObservationIgnored private var hasStoppedNearDoor = false
    @ObservationIgnored private var arrivedMetersToDoor = 0.0
    @ObservationIgnored private var waysBackGiven = 0
    @ObservationIgnored private var hasLeftWayBack = false
    @ObservationIgnored private var nextWayBackAt = Date.distantPast
    @ObservationIgnored private(set) var wayBackTask: Task<Void, Never>?
    @ObservationIgnored private var tripStop: TripStopWatch?
    @ObservationIgnored private var isResting = false
    /// When the route being driven was asked for.
    @ObservationIgnored private var routeAskedAt = Date.distantPast
    @ObservationIgnored private var nextLegLookAt = Date.distantPast
    @ObservationIgnored private(set) var nextLegTask: Task<Void, Never>?
    /// The stop is counted, and the question about the next leg waits until the car stands.
    @ObservationIgnored private var holdsNextLegChoice = false
    /// The trip's last stop is counted. What is left of the drive only shows it.
    @ObservationIgnored private var isTripFinished = false
    /// Silences everything the drive says or buzzes, whoever says it.
    @ObservationIgnored private let hush: Hush
    /// Arrived without a word, and waiting to see whether the car drives on.
    @ObservationIgnored private var isWaitingParked = false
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
        let hush = Hush()
        var effects = dependencies.effects
        let speak = effects.speak
        let haptic = effects.haptic
        effects.speak = { line in if !hush.isOn { speak(line) } }
        effects.haptic = { event in if !hush.isOn { haptic(event) } }
        self.hush = hush
        self.effects = effects
        mirror = dependencies.mirror
        commuteStarts = dependencies.commuteStarts
        uiRoutes = dependencies.uiRoutes
        makeEngine = dependencies.makeEngine
        roads = DriveRoads(source: dependencies.roads)
        recovery = OffRouteRecoveryController(
            fetcher: dependencies.fetcher,
            speak: effects.speak,
            haptic: effects.haptic,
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
    func start(_ request: DriveStartRequest, preview: DrivePreviewPolicy = .never) async -> DriveStartOutcome {
        if phase == .arrived { end(.superseded) }
        endIfLeftParked()
        let pausedTrip = phase == .betweenLegs && drive == nil
        guard (phase == .idle || pausedTrip), !isCalculatingRoute else {
            return reportUnderway().map(DriveStartOutcome.failed) ?? .busy
        }
        if pausedTrip { end(.tripPaused) }

        let token = UUID()
        routingToken = token
        phase = .routing
        isCalculatingRoute = true
        failedStart = nil
        previewedDetour = nil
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
        case .started, .needsPreview, .busy: break
        }
        return outcome
    }

    /// Nil while there is no drive yet, as when the same start arrives twice.
    private func reportUnderway() -> DriveStartFailure? {
        guard let drive, !isCalculatingRoute else { return nil }
        let failure = DriveStartFailure.underway(to: drive.context.destinationName)
        failedStart = FailedStart(failure: failure)
        return failure
    }

    func dismissDirectionQuestion() {
        directionQuestion = nil
    }

    func dismissFailedStart() {
        failedStart = nil
    }

    private func reportUnattended(_ outcome: DriveStartOutcome, request: DriveStartRequest?) {
        guard case .failed(let failure) = outcome else { return }
        let isUnderway = if case .underway = failure { true } else { false }
        failedStart = FailedStart(failure: failure, request: isUnderway ? nil : request, isUnattended: true)
        effects.speak(failure.message)
    }

    /// Starts a route the driver picked on the preview screen.
    func begin(plan: RoutePlan, context: DriveContext) {
        if phase == .arrived { end(.superseded) }
        endIfLeftParked()
        guard phase == .idle, !isCalculatingRoute else {
            _ = reportUnderway()
            return
        }
        beginFresh(plan, context)
        if let previewedDetour, previewedDetour.begins(with: plan.polyline) { note(previewedDetour) }
        previewedDetour = nil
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
            ) else { return .failed(.notFound) }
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

    // MARK: - The leg after this one

    /// Two requests a leg: when it starts, and again shortly before the stop.
    private func lookAhead(_ engine: NavigationEngine) {
        let now = effects.now()
        guard let tripID = drive?.context.tripID, now >= nextLegLookAt, nextLegTask == nil else { return }
        nextLegLookAt = now.addingTimeInterval(Self.nextLegLookSeconds)
        guard let following = store.followingTripLeg(id: tripID), following.savedPlan == nil,
              let to = following.context.destination,
              let stop = drive?.context.destination ?? drive?.plan.destination else {
            nextLeg = nil
            return
        }
        let isNear = engine.etaSeconds > 0 && engine.etaSeconds <= KeptLeg.nearStopSeconds
        if let nextLeg, nextLeg.leads(to: to, with: following.preferences),
           RouteGeometry.haversineDistance(from: nextLeg.from, to: stop) <= KeptLeg.freshMeters,
           nextLeg.isNearStop || !isNear { return }
        fetchNextLeg(following, from: stop, isNearStop: isNear)
    }

    /// Asked for as soon as the stop is reached, so it is there before the driver wants to go on.
    private func fetchAtStop(_ leg: TripLeg, from position: CLLocationCoordinate2D) {
        guard leg.savedPlan == nil, let to = leg.context.destination else { return }
        if let nextLeg, nextLeg.leads(to: to, with: leg.preferences),
           nextLeg.isFresh(from: position, at: effects.now()) { return }
        nextLegTask?.cancel()
        fetchNextLeg(leg, from: position, isNearStop: true)
    }

    private func fetchNextLeg(_ leg: TripLeg, from: CLLocationCoordinate2D, isNearStop: Bool) {
        guard let to = leg.context.destination else { return }
        let zones = store.zones(for: leg.context, routeID: nil)
        nextLegTask = Task { @MainActor [weak self, fetcher, startRoutes] in
            let routes = (try? await fetcher.routes(
                from: from, to: to, preferences: leg.preferences, alternates: !zones.zones.isEmpty
            )) ?? []
            let choice = routes.isEmpty ? nil : await startRoutes.choice(
                routes, from: from, to: to, preferences: leg.preferences, zones: zones
            )
            guard let self, !Task.isCancelled else { return }
            self.nextLegTask = nil
            guard let choice else {
                self.nextLegLookAt = self.effects.now().addingTimeInterval(Self.nextLegRetrySeconds)
                return
            }
            self.nextLeg = KeptLeg(
                from: from, to: to, preferences: leg.preferences, choice: choice,
                fetchedAt: self.effects.now(), isNearStop: isNearStop
            )
        }
    }

    private func keptRoute(to destination: CLLocationCoordinate2D, with preferences: RoutePreferences) -> KeptLeg? {
        guard let nextLeg, nextLeg.leads(to: destination, with: preferences) else { return nil }
        return nextLeg
    }

    private func begin(_ kept: KeptLeg, _ context: DriveContext) {
        begin(kept.choice, context, fresh: false)
        routeAskedAt = kept.fetchedAt
        checkOldRoute()
    }

    /// Traffic may have changed since. The drive goes on meanwhile.
    private func checkOldRoute() {
        guard !isAtTripStop, effects.now().timeIntervalSince(routeAskedAt) > KeptLeg.trafficSeconds,
              let drive, nextLiveCheck == nil else { return }
        routeAskedAt = effects.now()
        if drive.plan.isSaved { refreshRemainingTime() } else { beginLiveCheck(lacksTraffic: false) }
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
            if case .route(var choice)? = answer, choice.warning == nil {
                choice.avoided = check.violatedZones
                begin(choice, context, fresh: fresh)
                return .started
            }
        }
        begin(plan, context, fresh: fresh)
        warnOfZones(on: plan)
        return .started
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

        var kept: KeptLeg?
        if context.tripID != nil, let destination = context.destination {
            if let nextLegTask, tripStop?.hasLeft != true {
                _ = await TimeLimit.value(within: OffRouteRecoveryController.liveAnswerSeconds) { () -> Bool? in
                    await nextLegTask.value
                    return true
                }
                guard routingToken == token else { return .busy }
            }
            kept = keptRoute(to: destination, with: preferences)
            let now = effects.now()
            if let found = kept {
                let isLeaving = tripStop?.hasLeft == true && found.isUsable(from: fix.coordinate, at: now)
                if isLeaving || found.isFresh(from: fix.coordinate, at: now) {
                    begin(found, context)
                    return .started
                }
                if !found.isUsable(from: fix.coordinate, at: now) { kept = nil }
            }
        }

        let zones = store.zones(for: context, routeID: nil)
        let answer = await startRoute(
            from: fix, context: context, preferences: preferences, zones: zones,
            alternates: preview || !zones.zones.isEmpty, kept: kept?.choice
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
            previewedDetour = ZoneDetour(around: choice.avoided, line: choice.routes[0].polyline)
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
        note(ZoneDetour(around: choice.avoided, line: plan.polyline))
        warnOfZones(on: plan, after: choice.phoneNotice)
        if choice.phoneNotice != nil { beginLiveCheck() }
    }

    /// Saving the way driven is not offered for a road the app chose because of a zone.
    private func note(_ detour: ZoneDetour?) {
        guard let detour, drive?.context.commuteID != nil else { return }
        drive?.zoneDetour = detour
        persistSnapshot()
    }

    private func startRoute(
        from fix: CLLocation,
        context: DriveContext,
        preferences: RoutePreferences,
        zones: ZoneAvoidanceService,
        alternates: Bool,
        kept: DriveRouteChoice.Start? = nil
    ) async -> DriveStartRoutes.Answer? {
        guard let destination = context.destination else { return nil }
        return await startRoutes.find(
            from: fix, to: destination, preferences: preferences, zones: zones,
            alternates: alternates, kept: kept, now: effects.now()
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
        let stop = tripStop
        // The finished leg stays on screen until now, and the last thing it says is heard out.
        if phase == .betweenLegs { stopDrive(keepsLocation: true, lettingSpeechEnd: true) }
        if let tripID = context.tripID {
            store.tripLegStarted(id: tripID, now: effects.now())
            nextLegLookAt = .distantPast
        }
        if fresh {
            beginFresh(plan, context)
        } else {
            install(plan: plan, context: context, id: UUID(), startedAt: effects.now())
        }
        guard let stop else { return }
        if !stop.hasLeft {
            tripStop = stop
            waitAtStop()
        } else if stop.wasPassed {
            tripStop = stop
        }
    }

    private func beginFresh(_ plan: RoutePlan, _ context: DriveContext) {
        recovery.reset(keepingBudget: false)
        if let commuteID = context.commuteID, let direction = context.direction {
            store.logCommuteStart(commuteID: commuteID, direction: direction)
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
        clearRouteSaveOffer()
        zoneWarning = nil
        drive = ActiveDrive(
            id: id, engine: engine, plan: plan, context: context,
            zones: store.zones(for: context, routeID: plan.savedRouteID), startedAt: startedAt
        )
        recordRoute()
        let usual = usualSeconds(for: context, startedAt: startedAt)
        drive?.usualSeconds = usual
        location.startUpdating()
        location.enableNavigationMode()
        guide(engine, on: plan, isNewDrive: true)
        engine.marksDestination = context.commuteID == nil
        lookForTurns(of: plan)
        wiring.wire(engine, savedRouteID: plan.savedRouteID)
        feedFloor = effects.now().addingTimeInterval(-5)
        lastTouchAt = nil
        forgetArrival()
        setQuiet(false)
        parking = ParkingWatch(
            doors: [plan.polyline.last, context.destination].compactMap { $0 }, places: store.parkingPlaces(),
            start: recorder.points.first?.coordinate, isCarConnected: isCarConnected, now: effects.now()
        )

        observe()
        showActivity()
        effects.keepScreenAwake(true)

        phase = .active
        tripArrival = nil
        awaitingNextLeg = false
        updateLocationHealth()
        persistSnapshot()
        startHousekeeping()
    }

    private func showActivity() {
        guard let drive else { return }
        activity.start(
            drive.context.destinationName,
            drive.engine,
            drive.context.leg.map {
                TripActivityContext(tripName: $0.tripName, legIndex: $0.legIndex, totalLegs: $0.totalLegs)
            }
        )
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
        routeAskedAt = effects.now()
        parking?.doors = [plan.polyline.last, drive?.context.destination].compactMap { $0 }
        lastTimeRefreshAt = effects.now()
        roads.follow(plan.polyline)
        routeNeedingTurns = nil
        newTurns = nil
        endLiveCheck()
        lacksLiveTraffic = false
    }

    /// Trips are not kept as drives.
    private func recordRoute() {
        guard let drive, drive.context.tripID == nil, savedDrive == nil else { return }
        recorder.begin(
            id: drive.id, commuteID: drive.context.commuteID, direction: drive.context.direction,
            routeID: drive.plan.savedRouteID, at: drive.startedAt
        )
        recorder.setPlace(DrivePlace(
            name: drive.context.destinationName,
            latitude: drive.context.destination?.latitude, longitude: drive.context.destination?.longitude
        ))
    }

    /// A resumed drive began where its recording does, not where the app came back.
    private func usualSeconds(for context: DriveContext, startedAt: Date) -> TimeInterval? {
        guard let commuteID = context.commuteID, let direction = context.direction, context.tripID == nil,
              let start = recorder.points.first?.coordinate ?? location.currentLocation?.coordinate
        else { return nil }
        return store.usualSeconds(commuteID: commuteID, direction: direction, startingAt: start, now: startedAt)
    }

    private func usualDeltaMinutes(of drive: ActiveDrive) -> Int? {
        guard let usual = drive.usualSeconds, drive.engine.etaSeconds > 0 else { return nil }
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
        parking?.note(fix)
        tripStop?.note(fix, lastRolledAt: parking?.lastRolledAt)
        if isAtTripStop, tripStop?.hasLeft == true || engine.hasArrived { leaveStop() }
        wakeIfDriving()

        switch phase {
        case .active:
            engine.updateLocation(fix, road: roads.read(fix))
            recorder.append(fix)
            lookAhead(engine)
            if engine.hasArrived, !isAtTripStop {
                if hush.isOn { arriveParked() } else { handleArrival(on: fix) }
            } else if isAtTripStop {
                tendWait()
            } else if hush.isOn {
                touchArchive()
            } else {
                if !engine.isOffRoute, recovery.pendingEvent != nil, !recovery.isInFlight {
                    recovery.returnedToRoute()
                }
                if zoneWarning != nil, !engine.isOffRoute,
                   let along = engine.navPose?.distanceAlongRoute, along > zonesEndAt { zoneWarning = nil }
                tendRoute(engine)
                activity.update(engine, usualDeltaMinutes(of: drive))
                touchArchive()
                tendWayBack()
                comeBackToStop()
            }
        case .arrived:
            engine.updateLocation(fix)
            tendArrival()
        case .betweenLegs:
            engine.updateLocation(fix)
            tendStop()
        case .idle, .routing:
            break
        }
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

    private func beginLiveCheck(lacksTraffic: Bool = true) {
        liveCheck.begin()
        mirror.holdsSuggestions = true
        nextLiveCheck = effects.now()
        lacksLiveTraffic = lacksTraffic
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
            refreshRemainingTime()
        case .switchTo(let index):
            let savedRouteID = drive.plan.savedRouteID
            self.drive?.zoneDetour?.add(routes[index].polyline)
            restart(engine, on: routes[index].adhocPlan, saying: "Rerouting")
            mirror.suppressRerouteAfterRecovery(abandonedRouteID: savedRouteID, at: effects.now())
        }
    }

    // MARK: - Off-route recovery

    func offRouteFired(_ event: OffRouteEvent, engine: NavigationEngine) {
        guard let drive, drive.engine === engine, phase == .active else { return }
        guard !hush.isOn else {
            engine.clearOffRouteRecovery()
            return
        }
        guard waysBackGiven == 0 else {
            engine.clearOffRouteRecovery()
            hasLeftWayBack = true
            return
        }
        recovery.eventFired(event)
        if recovery.isAttemptDue {
            launchRecovery(event, engine: engine)
        } else if !recovery.isInFlight {
            engine.clearOffRouteRecovery()
        }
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
        return phase == .active && engine.isNavigating && !engine.hasArrived && !hush.isOn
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

    private func restart(_ engine: NavigationEngine, on plan: RoutePlan, saying line: String) {
        drive?.plan = plan
        recordRoute()
        guide(engine, on: plan, isNewDrive: false)
        mirror.activeRouteCoords = plan.polyline
        wiring.rewarm(engine)
        effects.haptic(.rerouteSuggestion)
        engine.announceRerouting(line)
        warnOfZones(on: plan)
        persistSnapshot()
    }

    // MARK: - Live time

    /// Apple's traffic-aware time replaces the plan's, but only from a route that follows the
    /// one being driven.
    private func refreshRemainingTime() {
        guard let drive, phase == .active, let position = drive.engine.currentCoordinate else { return }
        let engine = drive.engine
        let token = routeToken
        let ahead = DirectionsService.remainingPolyline(
            of: drive.plan.polyline, from: position, distanceAlongRoute: engine.navPose?.distanceAlongRoute
        )
        guard let end = ahead.last else { return }
        let preferences = routePreferences(of: drive)
        let asked = effects.now()
        timeRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let routes = (try? await self.fetcher.routes(
                from: position, to: end, preferences: preferences, alternates: true
            )) ?? []
            guard self.isLive(engine, token: token), !engine.isOffRoute,
                  let same = routes.first(where: { DriveRouteChoice.follows($0.polyline, ahead) }) else { return }
            engine.refreshRemainingTravelTime(
                same.expectedTravelTime - self.effects.now().timeIntervalSince(asked)
            )
            self.lacksLiveTraffic = false
        }
    }

    // MARK: - Arrival

    private func handleArrival(on fix: CLLocation) {
        guard let drive else { return }
        arrivedAt = arrivedAt ?? effects.now()
        arrivedCoordinate = fix.coordinate
        arrivedMetersToDoor = parking?.metersToDoor ?? 0
        hasStoppedNearDoor = drive.engine.hasArrivedByStopping
        parking?.forgetDriving()
        if let tripID = drive.context.tripID {
            handleTripArrival(tripID: tripID)
        } else {
            recorder.markArrived(at: fix.timestamp)
            trimToLastRoll()
            showArrived()
        }
    }

    /// The map, exact positions and a lit screen stay until the car has parked.
    private func showArrived() {
        guard let drive else { return }
        phase = .arrived
        // A kill from here on is the end of a finished drive, not one to carry on with.
        archive.clear()
        activity.holdArrived(drive.engine)
    }

    private func tendArrival() {
        guard phase == .arrived, !isWaitingParked, let parking else { return }
        let still = parking.standingSeconds(at: effects.now())
        let toDoor = parking.metersToDoor ?? 0
        let nearDoor = isPlace ? ParkingWatch.atDoorMeters : ParkingWatch.stoppedMeters
        if still >= ParkingWatch.stoppedSeconds, toDoor <= nearDoor { hasStoppedNearDoor = true }
        if still >= ParkingWatch.parkedSeconds { park() }
        if drive?.engine.hasArrivedByStopping == true, parking.lastDroveAt != nil, toDoor < arrivedMetersToDoor {
            driveOn()
            return
        }
        guard let position = parking.position, let arrivedCoordinate else { return }
        let limit = hasStoppedNearDoor ? Self.arrivedLeaveMeters : Self.arrivedLostMeters
        if DriveGeometry.meters(position, arrivedCoordinate) > limit {
            end(.arrivedAndLeft)
        } else if toDoor > Self.stopPassedMeters {
            findWayBack()
        }
    }

    // MARK: - Missed entrance

    /// A single place, which the driver may not know. A commute's end needs no directions.
    private var isPlace: Bool {
        drive.map { $0.context.commuteID == nil && $0.context.tripID == nil } ?? false
    }

    private var isLookingForDoor: Bool {
        guard isPlace, !hasStoppedNearDoor, !isParked, !hush.isOn else { return false }
        return phase == .arrived || (phase == .active && waysBackGiven > 0)
    }

    private func findWayBack() {
        guard let drive, isLookingForDoor, wayBackTask == nil, let fix = lastFix else { return }
        guard waysBackGiven < Self.waysBack else {
            end(.arrivedAndLeft)
            return
        }
        guard effects.now() >= nextWayBackAt else { return }
        nextWayBackAt = effects.now().addingTimeInterval(Self.wayBackSeconds)
        let engine = drive.engine
        let id = drive.id
        let isStillLooking: () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.drive?.id == id && self.isLookingForDoor
        }
        let input = OffRouteRecoveryController.Input(
            event: OffRouteEvent(
                coordinate: fix.coordinate, courseDegrees: fix.course >= 0 ? fix.course : nil,
                speedMPS: max(0, fix.speed), distanceAlongRoute: engine.totalRouteDistance, currentStepIndex: 0
            ),
            plan: drive.plan,
            steps: engine.steps,
            expectedTravelTime: engine.originalExpectedTravelTime,
            preferences: routePreferences(of: drive),
            zones: drive.zones,
            position: { [weak self] in self?.lastFix?.coordinate },
            isLive: isStillLooking,
            isOffRoute: { true },
            wayBack: { nil }
        )
        wayBackTask = Task { @MainActor [weak self, recovery] in
            let plan = await recovery.wayToDoor(input)
            guard let self else { return }
            self.wayBackTask = nil
            if let plan, isStillLooking() { self.follow(wayBack: plan) }
        }
    }

    private func follow(wayBack plan: RoutePlan) {
        guard let engine = drive?.engine else { return }
        waysBackGiven += 1
        hasLeftWayBack = false
        nextWayBackAt = effects.now().addingTimeInterval(Self.wayBackSeconds)
        drive?.plan = plan
        phase = .active
        recorder.reopen()
        guide(engine, on: plan, isNewDrive: false)
        engine.leadNextPrompt(with: "To get back")
        wiring.rewarm(engine)
        observe()
        mirror.activeRouteCoords = plan.polyline
        showActivity()
        persistSnapshot()
    }

    private func tendWayBack() {
        guard phase == .active, waysBackGiven > 0, !hush.isOn, let engine = drive?.engine, let parking, let lastFix else { return }
        let toDoor = parking.metersToDoor ?? 0
        let now = effects.now()
        if parking.standingSeconds(at: now) >= ParkingWatch.stoppedSeconds, toDoor <= ParkingWatch.atDoorMeters {
            engine.arriveHere()
            handleArrival(on: lastFix)
            hasStoppedNearDoor = true
        } else if toDoor > Self.arrivedLostMeters
                    || now.timeIntervalSince(arrivedAt ?? now) >= Self.arrivedAutoEndSeconds {
            end(.arrivedAndLeft)
        } else if hasLeftWayBack {
            hasLeftWayBack = false
            findWayBack()
        }
    }

    /// A trip stop the driver goes on from by hand. Nothing covers the map while the car still rolls.
    private func tendStop() {
        tendContinuousStop()
        guard phase == .betweenLegs, holdsNextLegChoice, let parking, let arrivedAt else { return }
        let now = effects.now()
        let toDoor = parking.metersToDoor ?? 0
        let hasStopped = parking.standingSeconds(at: now) >= ParkingWatch.stoppedSeconds
            && toDoor <= ParkingWatch.stoppedMeters
        if hasStopped || hasStoppedNearDoor || toDoor > Self.stopPassedMeters
            || now.timeIntervalSince(arrivedAt) >= Self.arrivedAutoEndSeconds {
            pauseForNextLegChoice()
        }
    }

    // MARK: - A stop on a trip that goes on by itself

    /// The arrival stays up until the car stands, leaves, or has rolled around for a while.
    private func tendContinuousStop() {
        guard phase == .betweenLegs, let tripStop, autoAdvanceTask == nil, !isCalculatingRoute else { return }
        let now = effects.now()
        let hasStopped = (parking?.standingSeconds(at: now) ?? 0) >= ParkingWatch.stoppedSeconds
        guard tripStop.hasLeft || hasStopped || hush.isOn
                || now.timeIntervalSince(tripStop.since) >= TripStopWatch.arrivalSeconds else { return }
        autoAdvanceTask = Task { @MainActor [weak self] in
            await self?.runAdvance()
            self?.autoAdvanceTask = nil
        }
    }

    private func waitAtStop() {
        guard let drive, let tripStop else { return }
        isAtTripStop = true
        isResting = false
        setQuiet(true, lettingSpeechEnd: true)
        tripArrival = tripStop.notice
        // The stop is counted, so the app closed here resumes from Home and not as a drive.
        archive.clear()
        activity.hold(drive.context.destinationName)
    }

    private func tendWait() {
        guard isAtTripStop, let tripStop else { return }
        let resting = tripStop.restingSeconds(at: effects.now())
        if resting >= TripStopWatch.pauseSeconds {
            end(.tripPaused)
        } else if resting >= TripStopWatch.restSeconds, !isResting {
            isResting = true
            location.easeNavigationMode()
            effects.keepScreenAwake(false)
        } else if resting < TripStopWatch.restSeconds, isResting {
            wakeScreen()
        }
    }

    private func wakeScreen() {
        isResting = false
        location.enableNavigationMode()
        effects.keepScreenAwake(true)
    }

    private func leaveStop() {
        guard isAtTripStop else { return }
        let wasPassed = tripStop?.wasPassed == true
        isAtTripStop = false
        if !wasPassed { tripStop = nil }
        tripArrival = nil
        setQuiet(false)
        parking?.forgetDriving()
        if isResting { wakeScreen() }
        let lines = [lacksLiveTraffic ? "No live traffic" : nil, zoneWarning].compactMap { $0 }
        if !lines.isEmpty { effects.speak(lines.joined(separator: ". ") + ".") }
        showActivity()
        checkOldRoute()
        persistSnapshot()
    }

    /// A stop passed at speed, and then the car stands near it. A minute outlasts most red lights.
    private func comeBackToStop() {
        guard phase == .active, !isAtTripStop, let stop = tripStop, let parking else { return }
        if stop.meters > TripStopWatch.forgetMeters {
            tripStop = nil
        } else if stop.meters <= TripStopWatch.leaveMeters,
                  parking.standingSeconds(at: effects.now()) >= ParkingWatch.parkedSeconds {
            tripStop?.comeBack(at: effects.now())
            waitAtStop()
        }
    }

    private func park() {
        guard phase == .arrived, !isParked else { return }
        isParked = true
        drive?.engine.marksDestination = false
        saveDriveIfNeeded(completed: true)
        location.easeNavigationMode()
        effects.keepScreenAwake(false)
        activity.end(.arrived)
    }

    private func handleTripArrival(tripID: UUID) {
        if isTripFinished, let drive {
            showTripComplete(at: drive.context.destinationName)
            return
        }
        switch store.arriveAtTripStop(tripID: tripID, now: effects.now()) {
        case .tripMissing:
            end(.tripDeleted)
        case .completed(let name):
            isTripFinished = true
            showTripComplete(at: name)
        case .nextLeg(let name, let next):
            let notice = TripArrivalNotice(
                id: UUID(), arrivedStopName: name,
                nextStopName: next.context.destinationName, tripCompleted: false
            )
            tripArrival = notice
            phase = .betweenLegs
            // The stop is counted, so a kill from here on must not bring this leg back.
            archive.clear()
            tripStop = nil
            guard let drive, let position = lastFix?.coordinate else { return }
            fetchAtStop(next, from: position)
            if next.isContinuous {
                // Parked without an arrival being seen, the car may stand well away from the stop.
                tripStop = TripStopWatch(
                    place: isWaitingParked ? position : drive.context.destination ?? position,
                    position: position, notice: notice,
                    speed: isWaitingParked ? 0 : max(0, lastFix?.speed ?? 0), now: effects.now()
                )
                activity.hold(next.context.destinationName)
                tendContinuousStop()
            } else if isWaitingParked {
                pauseForNextLegChoice()
            } else {
                holdsNextLegChoice = true
                activity.holdArrived(drive.engine)
                tendStop()
            }
        }
    }

    private func showTripComplete(at name: String) {
        tripArrival = TripArrivalNotice(id: UUID(), arrivedStopName: name, nextStopName: nil, tripCompleted: true)
        showArrived()
    }

    // MARK: - Parked

    func carConnected() {
        isCarConnected = true
        parking?.carCame()
        wake()
    }

    func carDisconnected() {
        isCarConnected = false
        guard !isAtTripStop, parking?.carLeft(at: effects.now()) == true else { return }
        switch phase {
        case .active: setQuiet(true)
        case .arrived: park()
        case .betweenLegs where holdsNextLegChoice: pauseForNextLegChoice()
        default: break
        }
    }

    private func setQuiet(_ quiet: Bool, lettingSpeechEnd: Bool = false) {
        hush.isOn = quiet
        if let engine = drive?.engine {
            engine.setQuiet(quiet, lettingSpeechEnd: lettingSpeechEnd)
            if quiet, engine.isOffRouteLatched { engine.clearOffRouteRecovery() }
        }
        mirror.holdsSuggestions = quiet || nextLiveCheck != nil
    }

    private func checkParking(at now: Date) {
        let verdict = parking?.verdict(
            at: now, isPhoneLocked: effects.isPhoneLocked(), isInTunnel: effects.isInTunnel()
        )
        switch verdict {
        case .arrived: arriveParked()
        case .notFinished: endLeftParked()
        case .driving, nil: break
        }
    }

    /// The car is parked at the destination and nobody heard an arrival. The drive falls silent, and
    /// closes unless the car drives on within ten minutes.
    private func arriveParked() {
        guard let drive, phase == .active else { return }
        setQuiet(true)
        drive.engine.arriveQuietly()
        drive.engine.marksDestination = false
        parking?.forgetDriving()
        isWaitingParked = true
        isParked = true
        arrivedAt = effects.now()
        location.easeNavigationMode()
        effects.keepScreenAwake(false)
        recorder.markArrived(at: effects.now())
        trimToLastRoll()
        // A kill from here on is the end of a finished drive, not one to carry on with.
        archive.clear()
        if let tripID = drive.context.tripID, drive.context.leg.map({ $0.legIndex < $0.totalLegs }) ?? true {
            handleTripArrival(tripID: tripID)
        } else {
            phase = .arrived
            arrivedCoordinate = lastFix?.coordinate
            activity.holdArrived(drive.engine)
        }
    }

    private func wakeIfDriving() {
        guard parking?.lastDroveAt != nil else { return }
        wake()
    }

    /// The car is driving, or someone is in it again: the drive goes on with its voice.
    private func wake() {
        guard drive != nil, hush.isOn, !isAtTripStop else { return }
        setQuiet(false)
        parking?.forgetDriving()
        guard isWaitingParked else { return }
        isWaitingParked = false
        if phase == .arrived { driveOn() }
    }

    /// The arrival came too early, so guidance goes on without a word about it.
    private func driveOn() {
        guard let drive else { return }
        phase = .active
        forgetArrival()
        tripArrival = nil
        parking?.forgetDriving()
        drive.engine.resumeAfterArrival()
        drive.engine.marksDestination = drive.context.commuteID == nil
        location.enableNavigationMode()
        effects.keepScreenAwake(true)
        observe()
        showActivity()
        // A drive that is already stored ends where it was parked.
        guard savedDrive == nil else { return }
        recorder.reopen()
        persistSnapshot()
    }

    private func forgetArrival() {
        arrivedAt = nil
        arrivedCoordinate = nil
        waysBackGiven = 0
        hasLeftWayBack = false
        nextWayBackAt = .distantPast
        wayBackTask?.cancel()
        wayBackTask = nil
        isWaitingParked = false
        isParked = false
        hasStoppedNearDoor = false
        holdsNextLegChoice = false
        tripStop = nil
        isAtTripStop = false
        isResting = false
    }

    /// A drive forgotten elsewhere must not keep the next one from starting.
    private func endIfLeftParked() {
        guard phase == .active, let parking,
              parking.parkedSeconds(at: effects.now()) >= ParkingWatch.parkedNearbySeconds else { return }
        endLeftParked()
    }

    private func endLeftParked() {
        trimToLastRoll()
        end(.leftParked)
    }

    /// Time spent parked is not part of the drive.
    private func trimToLastRoll() {
        guard let rolled = parking?.lastRolledAt,
              effects.now().timeIntervalSince(rolled) >= NavigationEngine.arrivalNewsSeconds else { return }
        recorder.trim(to: rolled)
    }

    // MARK: - Trip legs

    /// The driver takes over between legs: the finished leg stands down and
    /// the trip waits for a choice.
    func pauseForNextLegChoice() {
        guard phase == .betweenLegs || isAtTripStop, activeTripID != nil else { return }
        autoAdvanceTask?.cancel()
        autoAdvanceTask = nil
        routingToken = nil
        isCalculatingRoute = false
        phase = .betweenLegs
        activity.hold(activeTripID.flatMap { store.currentTripLeg(id: $0) }?.context.destinationName)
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
        if drive == nil { tripArrival = nil }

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
            // Said before the drive stands down, so that nobody hears it at an empty car.
            reportUnattended(outcome, request: nil)
            stopDrive(lettingSpeechEnd: true)
            location.disableNavigationMode()
            activity.end(.cancelled)
            tripArrival = notice
            awaitingNextLeg = true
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
        self.drive?.plan = plan
        self.drive?.zones = store.zones(for: drive.context, routeID: routeID)
        guide(drive.engine, on: plan, isNewDrive: false)
        lookForTurns(of: plan)
        wiring.wire(drive.engine, savedRouteID: routeID)
        warnOfZones(on: plan)
        recordRoute()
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
        let reachedDoor = arrived || waysBackGiven > 0
        if reachedDoor, !arrived { recorder.markArrived(at: effects.now()) }
        var isTripOver = isTripFinished || reason == .tripDeleted
        // The last stop of a trip, reached without a word.
        if arrived, !isTripOver, let tripID, drive?.context.tripID != nil {
            switch store.arriveAtTripStop(tripID: tripID, now: effects.now()) {
            case .completed, .tripMissing: isTripOver = true
            case .nextLeg: break
            }
        }
        let isFalseStart = drive.map(hasOnlyJustBegun) ?? false
        let wasWaiting = isWaitingParked
        let ended = saveDriveIfNeeded(completed: reachedDoor)
        wasEndedByDriver = reason == .userEnded
        // A drive that closes by itself leaves the question to the reminder.
        if !wasEndedByDriver { routeSaveOffer = nil }
        if drive != nil || phase == .betweenLegs {
            stopDrive()
            location.disableNavigationMode()
            activity.end(arrived && !wasWaiting ? .arrived : .cancelled)
        }
        if let tripID, !isTripOver {
            if isFalseStart { store.undoTripStart(id: tripID) } else { store.pauseTrip(id: tripID, now: effects.now()) }
        }
        activeTripID = nil
        nextLegTask?.cancel()
        nextLegTask = nil
        nextLeg = nil
        nextLegLookAt = .distantPast
        awaitingNextLeg = false
        tripArrival = nil
        phase = .idle
        locationHealth = .ok
        return ended
    }

    /// A trip ended before it got anywhere was started by mistake.
    private func hasOnlyJustBegun(_ drive: ActiveDrive) -> Bool {
        guard phase == .active, drive.context.leg?.legIndex == 1, let start = drive.plan.polyline.first,
              effects.now().timeIntervalSince(drive.startedAt) <= Self.falseStartSeconds else { return false }
        return lastFix.map { DriveGeometry.meters($0.coordinate, start) <= Self.falseStartMeters } ?? true
    }

    private func stopDrive(keepsLocation: Bool = false, lettingSpeechEnd: Bool = false) {
        guard let drive else { return }
        wiring.cancel()
        drive.engine.onOffRoute = nil
        drive.engine.stopNavigation(lettingSpeechEnd: lettingSpeechEnd)
        mirror.stopObserving()
        if !keepsLocation { location.disableNavigationMode() }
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
        forgetArrival()
        isTripFinished = false
        parking = nil
        setQuiet(false)
    }

    /// The offer is shown or out of date, so the reminder that would repeat it is dropped.
    func clearRouteSaveOffer() {
        routeSaveOffer = nil
        remindedCommuteID = nil
        effects.cancelRouteSavePrompt()
    }

    /// A deleted commute takes its question along, also when only the reminder still carries it.
    func commuteWasDeleted(id: UUID) {
        if remindedCommuteID == id { clearRouteSaveOffer() }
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
           store.offersRouteSave(
               points: points, recordID: recordID, commuteID: commuteID, direction: direction,
               detour: drive.zoneDetour, now: effects.now()
           ) {
            ended.offersRouteSave = true
            routeSaveOffer = ended
            remindedCommuteID = commuteID
            effects.scheduleRouteSavePrompt(
                store.commuteName(id: commuteID) ?? "commute", drive.context.destinationName, recordID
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
        case .active where isAtTripStop:
            tendWait()
        case .active:
            if now.timeIntervalSince(lastTimeRefreshAt) >= Self.timeRefreshSeconds,
               guidance == .onRoute, locationHealth == .ok {
                lastTimeRefreshAt = now
                refreshRemainingTime()
            }
            checkParking(at: now)
            tendWayBack()
            comeBackToStop()
        case .arrived:
            if let arrivedAt, now.timeIntervalSince(arrivedAt) >= Self.arrivedAutoEndSeconds {
                end(.arrivedAndLeft)
            } else {
                tendArrival()
            }
        case .betweenLegs:
            tendStop()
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
            self.reportUnattended(await self.start(request), request: request)
        }
    }

    // MARK: - Resume after a kill

    private func persistSnapshot() {
        guard let drive, !isAtTripStop else { return }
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
            lacksLiveTraffic: lacksLiveTraffic,
            zoneDetour: drive.zoneDetour
        ))
    }

    private final class Hush {
        var isOn = false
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
        note(snapshot.zoneDetour)
        if snapshot.lacksLiveTraffic == true { beginLiveCheck() }
        warnOfZones(on: plan, isNewRoute: false)
        effects.speak("Resuming navigation to \(snapshot.destinationName).")
    }
}

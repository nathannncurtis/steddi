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
        var activity: DriveActivity
        var effects: DriveEffects
        var mirror: NavigationStateManager
        var commuteStarts: PendingCommuteStartStore
        var uiRoutes: PendingUIRouteStore
    }

    static let corridorMeters: Double = 80
    static let maxFixAge: TimeInterval = 10
    static let weakFixAccuracy: Double = 65
    static let traceAccuracy: Double = 20
    static let traceFlushSeconds: TimeInterval = 10
    static let resumeWindow: TimeInterval = 30 * 60
    static let arrivedAutoEndSeconds: TimeInterval = 10 * 60
    static let arrivedLeaveMeters: Double = 150
    static let restartWatchFixes = 10
    static let restartOffRouteFixes = 3
    static let feedSilenceSeconds: TimeInterval = 5

    private(set) var phase: DrivePhase = .idle
    private(set) var drive: ActiveDrive?
    private(set) var isCalculatingRoute = false
    private(set) var guidance: GuidanceStatus = .onRoute
    private(set) var tripArrival: TripArrivalNotice?
    private(set) var awaitingNextLeg = false
    private(set) var activeTripID: UUID?
    private(set) var routeSaveOffer: EndedDrive?
    private(set) var lastStartFailure: DriveStartFailure?

    var isDriving: Bool { drive != nil }

    @ObservationIgnored private let location: DriveLocationSource
    @ObservationIgnored private let fetcher: RouteFetching
    @ObservationIgnored private let store: DriveDataStore
    @ObservationIgnored private let wiring: DriveEngineWiring
    @ObservationIgnored private let archive: DriveArchiving
    @ObservationIgnored private let activity: DriveActivity
    @ObservationIgnored private let effects: DriveEffects
    @ObservationIgnored private let mirror: NavigationStateManager
    @ObservationIgnored private let commuteStarts: PendingCommuteStartStore
    @ObservationIgnored private let uiRoutes: PendingUIRouteStore
    @ObservationIgnored let recovery: OffRouteRecoveryController

    @ObservationIgnored private var trace: [GPSPoint] = []
    @ObservationIgnored private var flushedCount = 0
    @ObservationIgnored private var lastFlushAt: Date?
    @ObservationIgnored private var movingSeconds: TimeInterval = 0
    @ObservationIgnored private var savedDrive: EndedDrive?
    @ObservationIgnored private var feedFloor = Date.distantPast
    @ObservationIgnored private var lastFixStamp: Date?
    @ObservationIgnored private var lastFixSeenAt: Date?
    @ObservationIgnored private var offCorridor = false
    @ObservationIgnored private var restartWatch = 0
    @ObservationIgnored private var restartOffCount = 0
    @ObservationIgnored private var arrivedAt: Date?
    @ObservationIgnored private var routingToken: UUID?
    @ObservationIgnored private var housekeepingTask: Task<Void, Never>?
    @ObservationIgnored private(set) var autoAdvanceTask: Task<Void, Never>?
    @ObservationIgnored private(set) var recoveryTask: Task<Void, Never>?
    @ObservationIgnored private(set) var pendingStartTask: Task<Void, Never>?
    @ObservationIgnored private var didCheckResume = false
    @ObservationIgnored private var isAttached = false

    init(_ dependencies: Dependencies) {
        location = dependencies.location
        fetcher = dependencies.fetcher
        store = dependencies.store
        wiring = dependencies.wiring
        archive = dependencies.archive
        activity = dependencies.activity
        effects = dependencies.effects
        mirror = dependencies.mirror
        commuteStarts = dependencies.commuteStarts
        uiRoutes = dependencies.uiRoutes
        recovery = OffRouteRecoveryController(
            fetcher: dependencies.fetcher,
            speak: dependencies.effects.speak,
            haptic: dependencies.effects.haptic,
            now: dependencies.effects.now
        )
    }

    /// Connects the session to the fix stream, the queued start requests and
    /// the manager's external end. Called once, at launch.
    func attach() {
        guard !isAttached else { return }
        isAttached = true
        location.observeFixes { [weak self] fix in self?.ingest(fix) }
        mirror.sessionEnder = { [weak self] in _ = self?.end(.tripDeleted) }
        watchPendingStarts()
        drainPendingStarts()
    }

    // MARK: - Start

    @discardableResult
    func start(_ request: DriveStartRequest, preview: DrivePreviewPolicy = .never) async -> DriveStartOutcome {
        if phase == .arrived { end(.superseded) }
        let pausedTrip = phase == .betweenLegs && drive == nil
        guard (phase == .idle || pausedTrip), !isCalculatingRoute else { return .busy }
        if pausedTrip { end(.tripPaused) }

        let token = UUID()
        routingToken = token
        phase = .routing
        isCalculatingRoute = true
        lastStartFailure = nil

        let outcome = await resolveAndBegin(request, preview: preview, token: token)

        if routingToken == token {
            routingToken = nil
            isCalculatingRoute = false
            if phase == .routing { phase = .idle }
        }
        if case .failed(let failure) = outcome { lastStartFailure = failure }
        return outcome
    }

    /// Starts a route the driver picked on the preview screen.
    func begin(plan: RoutePlan, context: DriveContext) {
        if phase == .arrived { end(.superseded) }
        guard phase == .idle, !isCalculatingRoute else { return }
        beginFresh(plan, context)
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
            if let plan = start.savedPlan {
                beginFresh(plan, start.context)
                return .started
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
            guard let leg = store.beginTrip(id: id, now: effects.now()) else { return .failed(.notFound) }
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
            resetTrace()
            install(plan: plan, context: leg.context, id: UUID(), startedAt: effects.now())
            return .started
        }
        return await routeAndBegin(
            context: leg.context, preferences: leg.preferences,
            preview: false, fresh: false, token: token
        )
    }

    private func routeAndBegin(
        context: DriveContext,
        preferences: RoutePreferences,
        preview: Bool,
        fresh: Bool,
        token: UUID
    ) async -> DriveStartOutcome {
        guard let destination = context.destination else { return .failed(.notFound) }
        guard let fix = await freshFix(timeout: 10) else { return .failed(.noLocation) }
        guard routingToken == token else { return .busy }

        let routes = (try? await fetcher.routes(
            from: fix.coordinate, to: destination, preferences: preferences, alternates: preview
        )) ?? []
        guard routingToken == token else { return .busy }
        guard let first = DriveRouteChoice.forStart(routes) else { return .failed(.noRoute) }
        var context = context
        context.preferences = preferences

        if preview {
            return .needsPreview(DrivePreview(
                routes: Array(routes.prefix(3)), context: context, preferences: preferences
            ))
        }
        if fresh {
            beginFresh(first.adhocPlan, context)
        } else {
            resetTrace()
            install(plan: first.adhocPlan, context: context, id: UUID(), startedAt: effects.now())
        }
        return .started
    }

    /// A fix young enough to start from. The last one from before the app was
    /// suspended is somewhere else.
    private func freshFix(timeout: TimeInterval) async -> CLLocation? {
        location.requestPermission()
        location.startUpdating()
        let deadline = effects.now().addingTimeInterval(timeout)
        while true {
            if let fix = location.currentLocation,
               fix.horizontalAccuracy >= 0,
               effects.now().timeIntervalSince(fix.timestamp) <= Self.maxFixAge {
                return fix
            }
            if effects.now() >= deadline { return nil }
            await effects.sleep(.milliseconds(250))
        }
    }

    private func beginFresh(_ plan: RoutePlan, _ context: DriveContext) {
        resetTrace()
        recovery.reset(keepingBudget: false)
        if let commuteID = context.commuteID, let direction = context.direction {
            store.logCommuteStart(commuteID: commuteID, direction: direction)
        }
        install(plan: plan, context: context, id: UUID(), startedAt: effects.now())
    }

    private func install(plan: RoutePlan, context: DriveContext, id: UUID, startedAt: Date) {
        let engine = NavigationEngine()
        engine.startNavigation(
            polyline: plan.polyline, steps: plan.steps, expectedTravelTime: plan.expectedTravelTime
        )
        engine.onOffRoute = { [weak self, weak engine] event in
            Task { @MainActor [weak self, weak engine] in
                guard let self, let engine else { return }
                self.offRouteFired(event, engine: engine)
            }
        }

        location.startUpdating()
        location.enableNavigationMode()
        wiring.wire(engine, savedRouteID: plan.savedRouteID)

        drive = ActiveDrive(id: id, engine: engine, plan: plan, context: context, startedAt: startedAt)
        feedFloor = effects.now().addingTimeInterval(-5)
        offCorridor = false
        restartWatch = 0
        restartOffCount = 0
        arrivedAt = nil

        let models = store.models(for: context)
        mirror.startObserving(
            engine: engine,
            commute: models.commute,
            direction: context.direction,
            trip: models.trip,
            destinationName: context.destinationName,
            routeID: plan.savedRouteID
        )
        activity.start(
            context.destinationName,
            engine,
            context.leg.map {
                TripActivityContext(tripName: $0.tripName, legIndex: $0.legIndex, totalLegs: $0.totalLegs)
            }
        )
        effects.keepScreenAwake(true)

        phase = .active
        guidance = .onRoute
        tripArrival = nil
        awaitingNextLeg = false
        persistSnapshot()
        startHousekeeping()
    }

    // MARK: - Feed

    func ingest(_ fix: CLLocation) {
        guard let drive, fix.timestamp != lastFixStamp else { return }
        guard fix.horizontalAccuracy >= 0, fix.timestamp >= feedFloor else { return }
        lastFixStamp = fix.timestamp
        lastFixSeenAt = effects.now()
        let engine = drive.engine

        switch phase {
        case .active:
            engine.updateLocation(fix)
            record(fix)
            if engine.hasArrived {
                handleArrival()
            } else {
                trackCorridor(fix, engine: engine)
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

    private func record(_ fix: CLLocation) {
        guard fix.horizontalAccuracy <= Self.traceAccuracy else { return }
        if let last = trace.last, fix.speed > 1 {
            let gap = fix.timestamp.timeIntervalSince(last.timestamp)
            if gap > 0, gap <= 30 { movingSeconds += gap }
        }
        trace.append(GPSPoint(from: fix))

        let due = lastFlushAt.map { fix.timestamp.timeIntervalSince($0) >= Self.traceFlushSeconds } ?? true
        if due {
            lastFlushAt = fix.timestamp
            archive.appendTrace(Array(trace[flushedCount...]), lastFixAt: effects.now())
            flushedCount = trace.count
        }
    }

    private func trackCorridor(_ fix: CLLocation, engine: NavigationEngine) {
        let speed = max(0, fix.speed)
        let isTrusted = fix.horizontalAccuracy <= Self.weakFixAccuracy
        let distance = engine.snappedCoordinate.map { DriveGeometry.meters(fix.coordinate, $0) } ?? 0

        if distance <= Self.corridorMeters {
            offCorridor = false
            restartOffCount = 0
            if recovery.pendingEvent != nil, !recovery.isInFlight { recovery.returnedToRoute() }
        } else if isTrusted {
            offCorridor = true
            if restartWatch > 0, speed >= OffRouteRecoveryController.minimumMovingSpeedMPS {
                restartOffCount += 1
                if restartOffCount >= Self.restartOffRouteFixes, recovery.pendingEvent == nil {
                    recovery.eventFired(Self.event(from: fix, engine: engine))
                }
            }
        }
        if restartWatch > 0 { restartWatch -= 1 }

        if recovery.isAttemptDue(speedMPS: speed) {
            launchRecovery(Self.event(from: fix, engine: engine), engine: engine)
        }
        guidance = recovery.status
    }

    private static func event(from fix: CLLocation, engine: NavigationEngine) -> OffRouteEvent {
        OffRouteEvent(
            coordinate: fix.coordinate,
            courseDegrees: fix.course >= 0 && fix.courseAccuracy >= 0 ? fix.course : nil,
            speedMPS: max(0, fix.speed),
            distanceAlongRoute: engine.navPose?.distanceAlongRoute ?? 0,
            currentStepIndex: engine.currentStepIndex
        )
    }

    // MARK: - Off-route recovery

    func offRouteFired(_ event: OffRouteEvent, engine: NavigationEngine) {
        guard let drive, drive.engine === engine, phase == .active else { return }
        offCorridor = true
        recovery.eventFired(event)
        if recovery.isAttemptDue(speedMPS: event.speedMPS) {
            launchRecovery(event, engine: engine)
        }
        guidance = recovery.status
    }

    private func launchRecovery(_ event: OffRouteEvent, engine: NavigationEngine) {
        guard let drive, drive.engine === engine, recovery.reserve() else { return }
        let driveID = drive.id
        let input = OffRouteRecoveryController.Input(
            event: event,
            plan: drive.plan,
            steps: engine.steps,
            expectedTravelTime: engine.originalExpectedTravelTime,
            preferences: drive.context.preferences ?? store.preferences(commuteID: drive.context.commuteID),
            position: { [weak engine] in engine?.currentCoordinate },
            isLive: { [weak self, weak engine] in
                guard let self, let engine else { return false }
                return self.isLive(engine, driveID: driveID)
            },
            isOffCorridor: { [weak self] in self?.offCorridor ?? false }
        )
        recoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.recovery.attempt(input)
            self.apply(outcome, to: engine, driveID: driveID)
        }
    }

    private func isLive(_ engine: NavigationEngine, driveID: UUID) -> Bool {
        guard let drive, drive.id == driveID, drive.engine === engine else { return false }
        return phase == .active && engine.isNavigating && !engine.hasArrived
    }

    private func apply(_ outcome: OffRouteRecoveryController.Outcome, to engine: NavigationEngine, driveID: UUID) {
        defer { guidance = drive == nil ? .onRoute : recovery.status }
        guard isLive(engine, driveID: driveID) else { return }
        switch outcome {
        case .spliced(let plan, let abandonedRouteID):
            restart(engine, on: plan, lead: "Rerouting to rejoin your route.")
            mirror.suppressRerouteAfterRecovery(abandonedRouteID: abandonedRouteID, at: effects.now())
        case .rerouted(let plan), .directToDestination(let plan):
            restart(engine, on: plan, lead: "Rerouting.")
        case .failed, .dropped:
            break
        }
    }

    /// Restarts the same engine on new geometry. The engine is never stopped
    /// first, so its off-route closure and alert history carry over.
    private func restart(_ engine: NavigationEngine, on plan: RoutePlan, lead: String) {
        engine.startNavigation(
            polyline: plan.polyline,
            steps: plan.steps,
            expectedTravelTime: plan.expectedTravelTime,
            preservingAlerts: true
        )
        drive?.plan = plan
        mirror.activeRouteCoords = plan.polyline
        wiring.rewarm(engine)
        offCorridor = false
        restartWatch = Self.restartWatchFixes
        restartOffCount = 0

        effects.haptic(.rerouteSuggestion)
        let first = engine.instruction
        if first.isEmpty {
            effects.speak(lead)
        } else {
            let distance = VoiceGuidanceService.distancePhrase(meters: engine.stepDistanceRaw)
            effects.speak("\(lead) \(distance), \(first)")
        }
        persistSnapshot()
    }

    // MARK: - Arrival

    private func handleArrival() {
        guard let drive else { return }
        if let tripID = drive.context.tripID {
            handleTripArrival(tripID: tripID)
            return
        }
        phase = .arrived
        arrivedAt = effects.now()
        guidance = .onRoute
        activity.update(drive.engine, false)
        location.disableNavigationMode()
        effects.keepScreenAwake(false)
        saveDriveIfNeeded(completed: true)
        archive.clear()
    }

    private func endIfLeftDestination(_ fix: CLLocation) {
        guard phase == .arrived, let destination = drive?.plan.destination else { return }
        guard fix.horizontalAccuracy <= Self.weakFixAccuracy else { return }
        if DriveGeometry.meters(fix.coordinate, destination) > Self.arrivedLeaveMeters {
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
            guidance = .onRoute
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
        if drive != nil { stopDrive(.arrived, keepingTrace: false) }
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
        if drive != nil { stopDrive(.legHandoff, keepingTrace: false) }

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
        stopDrive(.legHandoff, keepingTrace: true)
        recovery.reset(keepingBudget: false)
        install(plan: plan, context: drive.context, id: drive.id, startedAt: drive.startedAt)
        return true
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
        var ended: EndedDrive?
        if drive != nil {
            let arrived = phase == .arrived
            ended = saveDriveIfNeeded(completed: arrived)
            stopDrive(arrived || reason == .tripCompleted ? .arrived : .cancelled, keepingTrace: false)
        }
        if let tripID, reason != .tripCompleted, reason != .tripDeleted {
            store.pauseTrip(id: tripID, now: effects.now())
        }
        activeTripID = nil
        awaitingNextLeg = false
        if reason != .tripCompleted { tripArrival = nil }
        phase = .idle
        guidance = .onRoute
        return ended
    }

    private func stopDrive(_ activityEnd: DriveActivityEnd, keepingTrace: Bool) {
        guard let drive else { return }
        wiring.cancel()
        drive.engine.stopNavigation()
        mirror.stopObserving()
        location.disableNavigationMode()
        effects.keepScreenAwake(false)
        activity.end(activityEnd)
        archive.clear()
        self.drive = nil
        offCorridor = false
        arrivedAt = nil
        if keepingTrace {
            flushedCount = 0
            lastFlushAt = nil
        } else {
            resetTrace()
        }
    }

    private func resetTrace() {
        trace = []
        flushedCount = 0
        lastFlushAt = nil
        movingSeconds = 0
        savedDrive = nil
    }

    func clearRouteSaveOffer() {
        routeSaveOffer = nil
    }

    // MARK: - Saving

    @discardableResult
    private func saveDriveIfNeeded(completed: Bool) -> EndedDrive? {
        guard let drive, drive.context.tripID == nil else { return nil }
        if let savedDrive, savedDrive.id == drive.id { return savedDrive }
        guard trace.count >= 2, let first = trace.first, let last = trace.last else { return nil }

        var ended = EndedDrive(
            id: drive.id,
            points: trace,
            commuteID: drive.context.commuteID,
            direction: drive.context.direction,
            routeID: drive.plan.savedRouteID,
            completed: completed,
            startedAt: first.timestamp,
            endedAt: last.timestamp,
            movingDurationSeconds: movingSeconds,
            endCoordinate: last.coordinate,
            recordID: nil,
            offersRouteSave: false
        )
        ended.recordID = store.saveDrive(ended)

        if let commuteID = drive.context.commuteID,
           let direction = drive.context.direction,
           !store.hasPreferredRoute(commuteID: commuteID, direction: direction),
           Self.shouldOfferRouteSave(
               points: trace, target: drive.context.destination,
               origin: drive.context.origin, hasArrived: completed
           ) {
            ended.offersRouteSave = true
            routeSaveOffer = ended
            effects.scheduleRouteSavePrompt(
                store.commuteName(id: commuteID) ?? "commute", drive.context.destinationName
            )
        }
        savedDrive = ended
        return ended
    }

    /// A trace is worth saving as the commute's route only when it runs from
    /// one end of the commute to the other.
    nonisolated static func shouldOfferRouteSave(
        points: [GPSPoint],
        target: CLLocationCoordinate2D?,
        origin: CLLocationCoordinate2D?,
        hasArrived: Bool
    ) -> Bool {
        guard points.count >= 2, let first = points.first, let last = points.last else { return false }
        let reachedEnd = hasArrived
            || (target.map { DriveGeometry.meters(last.coordinate, $0) <= 250 } ?? false)
        let startedAtStart = origin.map { DriveGeometry.meters(first.coordinate, $0) <= 500 } ?? true
        return reachedEnd && startedAtStart
    }

    // MARK: - Housekeeping

    private func startHousekeeping() {
        guard housekeepingTask == nil else { return }
        housekeepingTask = Task { @MainActor [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.phase != .idle else { break }
                ticks += 1
                self.housekeep(tick: ticks)
            }
            self?.housekeepingTask = nil
        }
    }

    func housekeep(tick: Int) {
        guard let drive else { return }
        let now = effects.now()
        if let lastFixSeenAt, now.timeIntervalSince(lastFixSeenAt) > Self.feedSilenceSeconds,
           drive.engine.currentSpeedMph != 0 {
            drive.engine.currentSpeedMph = 0
        }
        switch phase {
        case .active:
            if tick % 3 == 0 { activity.update(drive.engine, guidance != .onRoute) }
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
            pendingStartTask = Task { @MainActor [weak self] in _ = await self?.start(request) }
        }
        if let place = uiRoutes.consumeNavigation(now: now) {
            pendingStartTask = Task { @MainActor [weak self] in
                _ = await self?.start(.place(name: place.name, coordinate: place.coordinate, address: nil))
            }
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
            steps: drive.plan.steps.map {
                SavedStep(
                    instruction: $0.instruction, distance: $0.distance,
                    coordinate: $0.coordinate, maneuverSymbol: $0.maneuverSymbol
                )
            },
            expectedTravelTime: drive.plan.expectedTravelTime,
            commuteID: drive.context.commuteID,
            directionRaw: drive.context.direction?.rawValue,
            tripID: drive.context.tripID,
            destinationName: drive.context.destinationName,
            destinationLatitude: drive.context.destination?.latitude,
            destinationLongitude: drive.context.destination?.longitude
        ))
    }

    /// Picks an interrupted drive back up. Runs once per launch, from the
    /// first scene to connect.
    func resumeInterruptedDrive() {
        guard !didCheckResume else { return }
        didCheckResume = true
        guard phase == .idle, let saved = archive.load() else { return }
        let snapshot = saved.snapshot
        let direction = snapshot.directionRaw.flatMap(CommuteDirection.init(rawValue:))
        let polyline = PolylineEncoder.decode(snapshot.encodedPolyline, precision: 6)
        let isRecent = effects.now().timeIntervalSince(snapshot.lastFixAt) <= Self.resumeWindow

        guard snapshot.version == DriveSnapshot.currentVersion, isRecent,
              polyline.count >= 2, !snapshot.steps.isEmpty else {
            if snapshot.tripID == nil, saved.trace.count >= 2,
               let first = saved.trace.first, let last = saved.trace.last {
                _ = store.saveDrive(EndedDrive(
                    id: snapshot.driveID, points: saved.trace,
                    commuteID: snapshot.commuteID, direction: direction,
                    routeID: snapshot.savedRouteID, completed: false,
                    startedAt: first.timestamp, endedAt: last.timestamp,
                    movingDurationSeconds: 0, endCoordinate: last.coordinate,
                    recordID: nil, offersRouteSave: false
                ))
            }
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

        resetTrace()
        recovery.reset(keepingBudget: false)
        trace = saved.trace
        flushedCount = trace.count
        activeTripID = tripID
        install(plan: plan, context: context, id: snapshot.driveID, startedAt: snapshot.startedAt)
        effects.speak("Resuming navigation to \(snapshot.destinationName).")
    }
}

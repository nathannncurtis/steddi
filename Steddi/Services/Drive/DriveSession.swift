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
    /// How long a start waits for the driver to turn location on in Settings.
    static let settingsReturnSeconds: TimeInterval = 5 * 60
    /// How long an open route choice waits for newer routes.
    static let lookAgainSeconds: TimeInterval = 3
    /// 11 mph: faster than anyone leaves a parking space.
    static let underWayMPS = 4.9
    static let weakFixAccuracy: Double = 65
    static let snapshotSeconds: TimeInterval = 10
    static let timeRefreshSeconds: TimeInterval = 5 * 60
    static let resumeWindow: TimeInterval = 30 * 60
    static let arrivedAutoEndSeconds: TimeInterval = 10 * 60
    static let arrivedLeaveMeters: Double = 150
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
    private(set) var failedStart: FailedStart?
    private(set) var waitingStart: WaitingStart?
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
    @ObservationIgnored private var routingToken: UUID?
    /// The start the driver went to Settings for, and when.
    @ObservationIgnored private var leftForSettings: (start: FailedStart, at: Date)?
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

    /// With `waits`, a start without a position or a signal is kept until there is one.
    @discardableResult
    func start(
        _ request: DriveStartRequest, preview: DrivePreviewPolicy = .never, waits: Bool = false
    ) async -> DriveStartOutcome {
        if phase == .arrived { end(.superseded) }
        let pausedTrip = phase == .betweenLegs && drive == nil
        guard (phase == .idle || pausedTrip), !isCalculatingRoute else { return .busy }
        if pausedTrip { end(.tripPaused) }

        let token = UUID()
        stopWaiting()
        routingToken = token
        failedStart = nil
        leftForSettings = nil
        directionQuestion = nil
        if location.wasNeverAsked { location.requestPermission() }

        guard var outcome = await look(for: request, preview: preview, token: token) else { return .busy }
        if waits, waitCause(outcome) != nil {
            guard let later = await wait(after: outcome, for: request, preview: preview, token: token) else {
                return .busy
            }
            outcome = later
        }
        routingToken = nil
        switch outcome {
        case .failed(let failure): failedStart = FailedStart(failure: failure, request: request, preview: preview)
        case .needsDirection(let question): directionQuestion = question
        case .started, .needsPreview, .busy: break
        }
        return outcome
    }

    /// Nil when it was called off meanwhile, so whatever became of it no longer matters.
    private func look(
        for request: DriveStartRequest, preview: DrivePreviewPolicy, token: UUID
    ) async -> DriveStartOutcome? {
        phase = .routing
        isCalculatingRoute = true
        let outcome = await resolveAndBegin(request, preview: preview, token: token)
        guard routingToken == token else { return nil }
        isCalculatingRoute = false
        if phase == .routing { phase = .idle }
        return outcome
    }

    // MARK: - Waiting to start

    private func waitCause(_ outcome: DriveStartOutcome) -> WaitingStart.Cause? {
        switch outcome {
        case .failed(.noLocation) where location.accessProblem == nil: return .position
        case .failed(.noRoute(_, .offline, _)): return .signal
        default: return nil
        }
    }

    private func placeName(of request: DriveStartRequest) -> String {
        switch request {
        case .place(let name, _, _): return name
        case .trip(let id): return store.nextTripLeg(id: id)?.context.destinationName ?? "your next stop"
        case .commute(let id, let direction):
            return store.commuteStart(
                id: id, direction: direction, location: location.currentLocation, now: effects.now()
            )?.context.destinationName ?? "your destination"
        }
    }

    /// Nil when it was called off, or ran out with a route nobody asked to see.
    private func wait(
        after outcome: DriveStartOutcome, for request: DriveStartRequest, preview: DrivePreviewPolicy, token: UUID
    ) async -> DriveStartOutcome? {
        guard let cause = waitCause(outcome) else { return outcome }
        var last = outcome
        var found: DrivePreview?
        var triedAt = effects.now()
        var onlineSince: Date?
        let name = placeName(of: request)
        let since = effects.now()
        waitingStart = WaitingStart(name: name, cause: cause)
        effects.keepScreenAwake(true)

        while effects.now().timeIntervalSince(since) < WaitingStart.longestSeconds {
            await effects.sleep(.seconds(1))
            guard routingToken == token else { return nil }
            // Positions stop in the background, and nothing may start behind a locked phone.
            guard effects.isOnScreen() else { continue }
            if location.accessProblem != nil {
                endWait()
                return .failed(.noLocation)
            }
            let now = effects.now()
            onlineSince = effects.isOnline() ? onlineSince ?? now : nil
            let fix = preciseFix

            if let ready = found {
                let hasStopped = fix.map { $0.speed <= WaitingStart.openingSpeedMPS } ?? false
                guard hasStopped || waitingStart?.isWanted == true else { continue }
                let hasLeftStart = fix.flatMap { fix in
                    ready.routes.first?.polyline.first.map { DriveGeometry.meters(fix.coordinate, $0) }
                }.map { $0 > DrivePreview.leftStartMeters } ?? false
                guard hasLeftStart else {
                    endWait()
                    return .needsPreview(ready)
                }
            } else if waitingStart?.cause == .position {
                guard fix != nil else { continue }
            } else {
                guard let onlineSince, now.timeIntervalSince(onlineSince) >= WaitingStart.steadySignalSeconds,
                      now.timeIntervalSince(triedAt) >= WaitingStart.retrySeconds else { continue }
            }

            triedAt = now
            guard let next = await look(for: request, preview: preview, token: token) else { return nil }
            if let cause = waitCause(next) {
                last = next
                found = nil
                waitingStart?.cause = cause
                waitingStart?.isReady = false
                continue
            }
            if case .needsPreview(let newer) = next, waitingStart?.isWanted != true,
               let speed = preciseFix?.speed, speed > WaitingStart.openingSpeedMPS {
                found = newer
                waitingStart?.isReady = true
                continue
            }
            endWait()
            if next.didStart { effects.speak("Directions to \(name).") }
            return next
        }
        endWait()
        guard found == nil else {
            routingToken = nil
            return nil
        }
        return last
    }

    private var preciseFix: CLLocation? {
        location.currentLocation.flatMap {
            effects.now().timeIntervalSince($0.timestamp) <= Self.maxFixAge && $0.horizontalAccuracy >= 0
                && $0.horizontalAccuracy <= Self.startAccuracy ? $0 : nil
        }
    }

    private func endWait() {
        guard waitingStart != nil else { return }
        waitingStart = nil
        if drive == nil { effects.keepScreenAwake(false) }
    }

    private func stopWaiting() {
        guard waitingStart != nil else { return }
        routingToken = nil
        endWait()
    }

    /// The driver asked to see the route that was found while the car was moving.
    func showWaitingRoute() {
        waitingStart?.isWanted = true
    }

    /// Calls off a start that is waiting, or still looking for its route. A running drive is left alone.
    func cancelStart() {
        if waitingStart != nil, phase == .idle { return stopWaiting() }
        guard phase == .routing else { return }
        end(.superseded)
    }

    func dismissDirectionQuestion() {
        directionQuestion = nil
    }

    func dismissFailedStart() {
        failedStart = nil
    }

    func leaveForSettings(_ failed: FailedStart) {
        leftForSettings = (failed, effects.now())
    }

    /// The start to carry on with, once, if location was turned on soon enough.
    func startAfterSettings() -> FailedStart? {
        guard let left = leftForSettings else { return nil }
        guard phase == .idle, effects.now().timeIntervalSince(left.at) <= Self.settingsReturnSeconds else {
            leftForSettings = nil
            return nil
        }
        guard location.accessProblem == nil else { return nil }
        leftForSettings = nil
        return left.start
    }

    private func reportUnattended(_ outcome: DriveStartOutcome, request: DriveStartRequest?) {
        guard case .failed(let failure) = outcome else { return }
        failedStart = FailedStart(failure: failure, request: request, isUnattended: true)
        effects.speak(failure.message)
    }

    /// Starts a route the driver picked on the preview screen.
    func begin(plan: RoutePlan, context: DriveContext, foundAt: Date? = nil) {
        if phase == .arrived { end(.superseded) }
        guard phase == .idle, !isCalculatingRoute else { return }
        stopWaiting()
        let now = effects.now()
        let fix = preciseFix
        beginFresh(plan, context, offRouteGrace: Self.isUnderWayElsewhere(fix, plan: plan) ? 0 : nil)
        announce(plan)
        guard let foundAt else { return }
        let hasLeftStart = fix.flatMap { fix in
            plan.polyline.first.map { DriveGeometry.meters(fix.coordinate, $0) > DrivePreview.leftStartMeters }
        } ?? false
        if now.timeIntervalSince(foundAt) >= DrivePreview.oldSeconds || hasLeftStart {
            lastTimeRefreshAt = .distantPast
        }
    }

    /// Already driving and clearly off the line, so there is nothing to wait for before finding a new one.
    private static func isUnderWayElsewhere(_ fix: CLLocation?, plan: RoutePlan) -> Bool {
        guard let fix, fix.speed > underWayMPS else { return false }
        return NavigationEngine.isOutsideCorridor(
            offLineMeters: CommuteRouteCheck.distance(from: fix.coordinate, to: plan.polyline),
            accuracy: fix.horizontalAccuracy
        )
    }

    /// Newer routes for a choice that has been open a while. Nil when they do not come soon.
    func newerPreview(than old: DrivePreview) async -> DrivePreview? {
        guard phase == .idle else { return nil }
        let newer = await TimeLimit.value(within: Self.lookAgainSeconds) { [weak self] () -> DrivePreview? in
            guard let self, let fix = await self.freshFix(timeout: Self.lookAgainSeconds) else { return nil }
            let zones = self.store.zones(for: old.context, routeID: nil)
            guard case .route(let choice)? = await self.startRoute(
                from: fix, context: old.context, preferences: old.preferences, zones: zones, alternates: true
            ) else { return nil }
            return self.makePreview(
                choice, context: old.context, preferences: old.preferences, zones: zones, address: old.address
            )
        }
        return phase == .idle ? newer : nil
    }

    private func makePreview(
        _ choice: DriveRouteChoice.Start, context: DriveContext, preferences: RoutePreferences,
        zones: ZoneAvoidanceService, address: String?
    ) -> DrivePreview {
        let routes = Array(choice.routes.prefix(3))
        return DrivePreview(
            routes: routes, context: context, preferences: preferences,
            zoneEffects: DrivePreview.zoneEffects(on: routes, zones: zones, dodged: choice.dodged),
            address: address, foundAt: effects.now()
        )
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
                preview: wantsPreview, fresh: true, token: token, address: start.address
            )

        case .place(let name, let coordinate, let address):
            return await routeAndBegin(
                context: .place(name: name, coordinate: coordinate),
                preferences: store.preferences(commuteID: nil),
                preview: preview == .always, fresh: true, token: token, address: address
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
        guard await canFollowCar() else { return .failed(.noLocation) }
        guard routingToken == token else { return .busy }
        let zones = store.zones(for: context, routeID: plan.savedRouteID)
        let check = zones.validate(plan.zoneCandidate)
        let fix = check.isValid ? nil : await freshFix(timeout: 10)
        guard routingToken == token else { return .busy }
        if let fix {
            let answer = await startRoute(
                from: fix, context: context, preferences: preferences, zones: zones, alternates: true
            )
            guard routingToken == token else { return .busy }
            if case .route(let choice)? = answer, choice.warning == nil {
                begin(choice, context, fresh: fresh)
                return .started
            }
        }
        begin(plan, context, fresh: fresh)
        warnOfZones(on: plan)
        return .started
    }

    /// Without a precise position the driving screen opens and never moves or speaks.
    private func canFollowCar() async -> Bool {
        // Asks iOS for the precise position for this drive.
        if location.accessProblem == .approximate { _ = await freshFix(timeout: 0) }
        switch location.accessProblem {
        case nil, .notAsked, .waiting: return true
        case .off, .restricted, .approximate: return false
        }
    }

    private func routeAndBegin(
        context: DriveContext,
        preferences: RoutePreferences,
        preview: Bool,
        fresh: Bool,
        token: UUID,
        address: String? = nil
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
        case .missing(let gap, let trouble)?:
            return .failed(.noRoute(gap, trouble, to: context.destinationName))
        case nil: return .failed(.notFound)
        }
        var context = context
        context.preferences = preferences

        if preview {
            return .needsPreview(makePreview(
                choice, context: context, preferences: preferences, zones: zones, address: address
            ))
        }
        begin(choice, context, fresh: fresh)
        return .started
    }

    private func begin(_ choice: DriveRouteChoice.Start, _ context: DriveContext, fresh: Bool) {
        let plan = choice.routes[0].adhocPlan
        begin(plan, context, fresh: fresh)
        announce(plan)
    }

    private func announce(_ plan: RoutePlan) {
        warnOfZones(on: plan, after: plan.phoneNotice)
        if plan.phoneNotice != nil { beginLiveCheck() }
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

    private func beginFresh(_ plan: RoutePlan, _ context: DriveContext, offRouteGrace: TimeInterval? = nil) {
        recovery.reset(keepingBudget: false)
        if let commuteID = context.commuteID, let direction = context.direction {
            store.logCommuteStart(commuteID: commuteID, direction: direction)
        }
        install(plan: plan, context: context, id: UUID(), startedAt: effects.now(), offRouteGrace: offRouteGrace)
    }

    private func install(
        plan: RoutePlan, context: DriveContext, id: UUID, startedAt: Date, offRouteGrace: TimeInterval? = nil
    ) {
        let engine = makeEngine()
        engine.onOffRoute = { [weak self, weak engine] event in
            guard let self, let engine else { return }
            self.offRouteFired(event, engine: engine)
        }
        savedDrive = nil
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
        guide(engine, on: plan, isNewDrive: true, offRouteGrace: offRouteGrace)
        lookForTurns(of: plan)
        wiring.wire(engine, savedRouteID: plan.savedRouteID)
        feedFloor = effects.now().addingTimeInterval(-5)
        lastTouchAt = nil
        arrivedAt = nil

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
    private func guide(
        _ engine: NavigationEngine, on plan: RoutePlan, isNewDrive: Bool, offRouteGrace: TimeInterval? = nil
    ) {
        engine.startNavigation(
            polyline: plan.polyline,
            steps: plan.steps,
            expectedTravelTime: plan.expectedTravelTime,
            preservingAlerts: !isNewDrive,
            destination: drive?.context.destination,
            offRouteGrace: offRouteGrace,
            checksSavedTime: plan.isSaved
        )
        routeToken = UUID()
        lastTimeRefreshAt = effects.now()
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

        switch phase {
        case .active:
            engine.updateLocation(fix, road: roads.read(fix))
            recorder.append(fix)
            if engine.hasArrived {
                handleArrival(on: fix)
            } else {
                if !engine.isOffRoute, recovery.pendingEvent != nil, !recovery.isInFlight {
                    recovery.returnedToRoute()
                }
                if zoneWarning != nil, !engine.isOffRoute,
                   let along = engine.navPose?.distanceAlongRoute, along > zonesEndAt { zoneWarning = nil }
                tendRoute(engine)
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
            refreshRemainingTime()
        case .switchTo(let index):
            let savedRouteID = drive.plan.savedRouteID
            restart(engine, on: routes[index].adhocPlan, saying: "Rerouting")
            mirror.suppressRerouteAfterRecovery(abandonedRouteID: savedRouteID, at: effects.now())
        }
    }

    // MARK: - Off-route recovery

    func offRouteFired(_ event: OffRouteEvent, engine: NavigationEngine) {
        guard let drive, drive.engine === engine, phase == .active else { return }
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
        endWait()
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
        case .active:
            if now.timeIntervalSince(lastTimeRefreshAt) >= Self.timeRefreshSeconds,
               guidance == .onRoute, locationHealth == .ok {
                lastTimeRefreshAt = now
                refreshRemainingTime()
            }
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
            self.reportUnattended(await self.start(request), request: request)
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
            lacksLiveTraffic: lacksLiveTraffic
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

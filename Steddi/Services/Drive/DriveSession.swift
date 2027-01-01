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
        var network = DriveNetwork()
    }

    static let maxFixAge: TimeInterval = 10
    static let startAccuracy: CLLocationAccuracy = 100
    static let goodStartAccuracy: CLLocationAccuracy = 25
    static let goodStartSeconds: TimeInterval = 3
    static let weakFixAccuracy: Double = 65
    static let snapshotSeconds: TimeInterval = 10
    static let resumeWindow: TimeInterval = 30 * 60
    static let arrivedAutoEndSeconds: TimeInterval = 10 * 60
    static let arrivedLeaveMeters: Double = 150
    static let turnLookupSeconds: TimeInterval = 10
    /// New turns are not swapped in this close to the next one.
    static let turnSwapMeters: Double = 400
    /// Before this the driver may still turn back, so it is not a departure yet.
    static let departureMeters: Double = 500
    static let tollLine = "This route has a toll"
    static let rejoinLine = "Rerouting to rejoin your route"
    static let rejoinReason = "to get back to your route"
    static let searchingLine = "Rerouting"
    static let betterWayLine = "Found a better way"
    static let giveUpLine = "Taking the direct way instead of your route"
    /// Closer to the end than this, the direct way is no different from the route.
    static let giveUpLineMeters: Double = 1_000
    /// Standing this long, or driving this far along the own road, makes the next miss a new one.
    static let standingSeconds: TimeInterval = 60
    static let backOnRoadMeters: Double = 805
    /// A road that was given up is taken up again after this far along it.
    static let pickUpMeters: Double = 305
    private static let longestTrialSeconds: TimeInterval = 12

    private(set) var phase: DrivePhase = .idle
    private(set) var drive: ActiveDrive?
    private(set) var isCalculatingRoute = false
    private(set) var locationHealth: LocationHealth = .ok
    /// Names the no-go zones the route runs through, for a few seconds at the start and before each one.
    private(set) var zoneWarning: String?
    /// The zone coming up, while its line is showing.
    private(set) var zoneAhead: ZoneLines.Ahead?
    private(set) var tripArrival: TripArrivalNotice?
    private(set) var awaitingNextLeg = false
    private(set) var activeTripID: UUID?
    private(set) var routeSaveOffer: EndedDrive?
    private(set) var wayAroundOffer: WayAroundOffer?
    private(set) var failedStart: FailedStart?
    private(set) var openPreview: OpenPreview?
    /// The time on screen has no live traffic in it: a saved one, or one from speed limits alone.
    private(set) var lacksLiveTraffic = false
    /// A start waiting for the driver to say which way; Siri and notifications have no screen of their own to ask on.
    private(set) var directionQuestion: DriveDirectionQuestion?

    var isDriving: Bool { drive != nil }
    var guidance: GuidanceState { drive?.engine.guidanceState ?? .onRoute }

    @ObservationIgnored private var zoneLines = ZoneLines()
    @ObservationIgnored private var wayAroundSearch: WayAroundSearch?
    @ObservationIgnored private(set) var wayAroundTask: Task<Void, Never>?
    /// The toll on the route being driven has been said, or there is none.
    @ObservationIgnored private var saidToll = false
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

    /// The road the driver chose, kept when the drive gives it up.
    @ObservationIgnored private var ownRoad: (plan: RoutePlan, follower: LineFollower)?
    @ObservationIgnored private var others: [SavedLine] = []
    /// Saved routes the car may be taking since it left its own, and when that began.
    @ObservationIgnored private var trial: (roads: [OtherRoad], event: OffRouteEvent, since: Date, offered: UUID?)?
    @ObservationIgnored private var lastOffer: (routeID: UUID, at: Date)?
    /// The route taken up without a tap, and where; routes left again right after are not.
    @ObservationIgnored private var tookUp: (routeID: UUID, at: Double)?
    @ObservationIgnored private var notMeant: Set<UUID> = []
    @ObservationIgnored private var drivenMeters = 0.0
    /// One time off the route, until the car is back on one.
    private struct Departure {
        let isSameDetour: Bool
        var hasBuzzed = false
        var saidSearching = false
    }
    @ObservationIgnored private var departure: Departure?
    @ObservationIgnored private var detour: Detour?
    @ObservationIgnored private var pullOff: StartDirection?
    /// A miss reported while a route in the car's own starting direction is being looked for.
    @ObservationIgnored private var startMiss: OffRouteEvent?
    @ObservationIgnored private(set) var searchingLineTask: Task<Void, Never>?
    @ObservationIgnored private var standingSince: Date?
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
    @ObservationIgnored private var rest = DriveRest()
    /// Where the driver left for Apple Maps, while this drive's voice is quiet.
    @ObservationIgnored private var leftForMaps: (routeToken: UUID, along: Double)?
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
            now: dependencies.effects.now,
            network: dependencies.network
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

    /// Calls off a start that is still looking for its route. A running drive is left alone.
    func cancelStart() {
        guard phase == .routing else { return }
        end(.superseded)
    }

    func dismissDirectionQuestion() {
        directionQuestion = nil
    }

    func dismissFailedStart() {
        failedStart = nil
    }

    // MARK: - Route choice

    func showPreview(_ preview: DrivePreview) {
        openPreview = OpenPreview(preview: preview, openedAt: effects.now())
    }

    func selectPreviewed(_ index: Int) {
        guard openPreview?.preview.routes.indices.contains(index) == true else { return }
        openPreview?.selectedIndex = index
    }

    func closePreview() {
        openPreview = nil
    }

    /// The phone's open route choice, when it still fits where the car is.
    var previewForCar: OpenPreview? {
        guard drive == nil, phase == .idle, let openPreview,
              effects.now().timeIntervalSince(openPreview.openedAt) <= OpenPreview.maxAge else { return nil }
        if let here = location.currentLocation?.coordinate,
           let start = openPreview.preview.routes.first?.polyline.first,
           RouteGeometry.haversineDistance(from: here, to: start) > OpenPreview.maxMetersFromStart { return nil }
        return openPreview
    }

    private func reportUnattended(_ outcome: DriveStartOutcome, request: DriveStartRequest?) {
        if case .busy = outcome, phase == .active, let drive {
            effects.speak("You're already driving to \(drive.context.destinationName).")
        }
        guard case .failed(let failure) = outcome else { return }
        failedStart = FailedStart(failure: failure, request: request, isUnattended: true)
        effects.speak(failure.message)
    }

    /// Starts a route the driver picked on the preview screen.
    func begin(plan: RoutePlan, context: DriveContext) {
        if phase == .arrived { end(.superseded) }
        guard phase == .idle, !isCalculatingRoute else { return }
        begin(plan, context, fresh: true)
        // A route marked on the preview was picked knowing it.
        nameZones(on: plan, isSpoken: plan.zoneNote == nil)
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
        guard !check.isValid else {
            if let outcome = await startAway(
                from: plan, context: context, preferences: preferences, zones: zones, fresh: fresh, token: token
            ) { return outcome }
            begin(plan, context, fresh: fresh)
            return .started
        }
        let search = wayAround(plan, context: context, preferences: preferences, zones: zones)
        let along = location.currentLocation.map {
            RouteGeometry.alongDistance(
                of: $0.coordinate, polyline: plan.polyline,
                cumulative: RouteGeometry.cumulativeDistances(plan.polyline)
            )
        } ?? 0
        let zoneStart = check.violations.flatMap(\.visits).map(\.start).filter { $0 > along }.min() ?? 0
        let settled = zoneStart - along < WayAroundSearch.nearMeters
            ? await search.value
            : await TimeLimit.value(within: WayAroundSearch.startSeconds) { await search.value }
        guard routingToken == token else {
            search.cancel()
            return .busy
        }
        if let choice = settled?.choice {
            begin(choice, context, fresh: fresh)
            return .started
        }
        if let outcome = await startAway(
            from: plan, context: context, preferences: preferences, zones: zones, fresh: fresh, token: token
        ) {
            search.cancel()
            return outcome
        }
        begin(plan, context, fresh: fresh)
        if settled == nil {
            keepLooking(WayAroundSearch(
                answer: search, startedAt: location.currentLocation?.coordinate,
                decideBy: zoneStart - WayAroundSearch.nearMeters
            ))
        } else {
            nameZones(on: plan)
        }
        return .started
    }

    /// Starts toward a saved route the car is not on. Nil when the car is on it, or nobody knows where it is.
    private func startAway(
        from plan: RoutePlan,
        context: DriveContext,
        preferences: RoutePreferences,
        zones: ZoneAvoidanceService,
        fresh: Bool,
        token: UUID
    ) async -> DriveStartOutcome? {
        let fix = await freshFix(timeout: WayIn.answerSeconds)
        guard routingToken == token else { return .busy }
        guard let fix, WayIn.isNeeded(for: plan, from: fix) else { return nil }
        let found = await wayIn(to: plan, from: fix, preferences: preferences, zones: zones, token: token)
        guard routingToken == token else { return .busy }
        begin(found, insteadOf: plan, context, fresh: fresh)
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
            departure = Departure(isSameDetour: false, hasBuzzed: true)
            nameZones(on: saved)
            return
        }
        begin(plan, context, fresh: fresh)
        if !plan.isSaved {
            mirror.suppressRerouteAfterRecovery(abandonedRouteID: saved.savedRouteID, at: effects.now())
        }
        nameZones(on: plan)
        if isFromPhone { beginLiveCheck() }
    }

    private func wayAround(
        _ plan: RoutePlan,
        context: DriveContext,
        preferences: RoutePreferences,
        zones: ZoneAvoidanceService
    ) -> Task<WayAroundSearch.Answer, Never> {
        Task { @MainActor [weak self] in
            guard let self, let fix = await self.startFix(),
                  case .route(let choice)? = await self.startRoute(
                      from: fix, context: context, preferences: preferences, zones: zones,
                      alternates: true, insteadOf: plan.polyline
                  ), choice.warning == nil else { return WayAroundSearch.Answer(choice: nil) }
            return WayAroundSearch.Answer(choice: choice)
        }
    }

    private func keepLooking(_ search: WayAroundSearch) {
        guard let engine = drive?.engine else { return }
        let token = routeToken
        wayAroundSearch = search
        wayAroundTask = Task { @MainActor [weak self] in
            let found = await search.answer.value
            guard let self, self.isLive(engine, token: token), self.wayAroundSearch != nil else { return }
            self.settleWayAround(found.choice)
        }
    }

    /// Takes the clear road if the driver still has room for it. Otherwise the saved route stands and its zone is named.
    private func settleWayAround(_ choice: DriveRouteChoice.Start?) {
        guard let drive, let search = wayAroundSearch else { return }
        stopLooking()
        let engine = drive.engine
        let fix = lastFix.flatMap { $0.timestamp >= feedFloor ? $0 : nil } ?? location.currentLocation
        guard let choice, let route = choice.routes.first, let fix, !engine.isOffRoute, !recovery.isInFlight,
              search.canTake(
                  route.polyline, insteadOf: drive.plan.polyline, at: fix.coordinate,
                  along: engine.navPose?.distanceAlongRoute ?? 0, speed: max(0, fix.speed)
              )
        else {
            nameZones(on: drive.plan)
            return
        }
        if let note = route.zoneNote, let id = drive.context.commuteID, let direction = drive.context.direction {
            _ = store.zoneLines.saysAround(note, commuteID: id, direction: direction)
        }
        let plan = route.adhocPlan
        // The own road is given up for its zone, so driving the part both share must not take it up again.
        chose(plan)
        if pullOff != nil { pullOff = StartDirection(DriveLine(plan.polyline)) }
        effects.haptic(.rerouteSuggestion)
        restart(engine, on: plan, saying: RerouteNotice())
        engine.announceRerouting(route.zoneNote.map { "Going around \($0.names)" } ?? Self.searchingLine)
        if choice.phoneNotice != nil { beginLiveCheck() }
    }

    private func stopLooking() {
        wayAroundSearch?.answer.cancel()
        wayAroundSearch = nil
        wayAroundTask = nil
    }

    private func routeAndBegin(
        context: DriveContext,
        preferences: RoutePreferences,
        preview: Bool,
        fresh: Bool,
        token: UUID
    ) async -> DriveStartOutcome {
        guard context.destination != nil else { return .failed(.notFound) }
        guard let fix = await startFix() else { return .failed(.noLocation) }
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

        // A route found on the phone is the only one there is, so there is nothing to choose.
        if preview, choice.phoneNotice == nil {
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
        nameZones(on: plan, isStart: true, after: choice.phoneNotice)
        if choice.phoneNotice != nil { beginLiveCheck() }
    }

    private func startRoute(
        from fix: CLLocation,
        context: DriveContext,
        preferences: RoutePreferences,
        zones: ZoneAvoidanceService,
        alternates: Bool,
        insteadOf usual: [CLLocationCoordinate2D]? = nil
    ) async -> DriveStartRoutes.Answer? {
        guard let destination = context.destination else { return nil }
        return await startRoutes.find(
            from: fix, to: destination, preferences: preferences, zones: zones,
            alternates: alternates, insteadOf: usual, now: effects.now()
        )
    }

    /// Shows the zones a new route crosses and says what is new about its zones and tolls.
    private func nameZones(
        on plan: RoutePlan, isSpoken: Bool = true, isStart: Bool = false, after notice: String? = nil
    ) {
        if let line = noteZones(on: plan, isSpoken: isSpoken, isStart: isStart, after: notice) { effects.speak(line) }
    }

    /// Returns what to say, leaving out the zones this drive has named. Aloud, a commute hears of the
    /// same zone once, and of the same way around once.
    private func noteZones(
        on plan: RoutePlan, isSpoken: Bool = true, isStart: Bool = false, after notice: String? = nil
    ) -> String? {
        guard let drive else { return nil }
        let crossed = drive.zones.validate(plan.zoneCandidate, timing: .departing([effects.now()])).violatedZones
        let named = zoneLines.name(crossed, now: effects.now())
        showZoneLine()
        let hasToll = plan.lastTollMeters != nil
        let toll = hasToll && !saidToll && routePreferences(of: drive).avoidsTolls ? Self.tollLine : nil
        saidToll = hasToll
        guard isSpoken else { return nil }
        var lines = [notice, toll].compactMap { $0 }
        let commute = drive.context.commuteID.flatMap { id in drive.context.direction.map { (id: id, direction: $0) } }
        if isStart, let commute, let note = plan.zoneNote, note.isAvoided,
           store.zoneLines.saysAround(note, commuteID: commute.id, direction: commute.direction) {
            lines.append(note.spoken)
        }
        let isNews = commute.map {
            store.zoneLines.saysThrough(named.map(\.id), commuteID: $0.id, direction: $0.direction)
        } ?? true
        if !named.isEmpty, isNews {
            lines.append("Passes through \(RouteValidationResult.names(named))")
            zoneLines.startWasSpoken(at: drive.engine.navPose?.distanceAlongRoute ?? 0)
        }
        return lines.isEmpty ? nil : lines.joined(separator: ". ") + "."
    }

    private func showZoneLine() {
        if zoneWarning != zoneLines.text { zoneWarning = zoneLines.text }
        if zoneAhead != zoneLines.ahead { zoneAhead = zoneLines.ahead }
    }

    private func tendZones(_ engine: NavigationEngine, _ fix: CLLocation) {
        let along = engine.isOffRoute ? nil : engine.navPose?.distanceAlongRoute
        if let along {
            if let search = wayAroundSearch, along >= search.decideBy { settleWayAround(nil) }
            if wayAroundSearch == nil,
               let zone = zoneLines.approach(along: along, speed: max(0, fix.speed), now: effects.now()) {
                engine.announceAhead("your route goes through \(zone.name)", at: zone.start, key: zone.key)
            }
        }
        zoneLines.expire(along: along, now: effects.now())
        showZoneLine()
    }

    /// A route from the wrong side of the street begins wrong, so a good fix is worth a short wait.
    private func startFix() async -> CLLocation? {
        if let good = await location.freshLocation(
            maxAge: Self.maxFixAge, maxAccuracy: Self.goodStartAccuracy, timeout: Self.goodStartSeconds
        ) { return good }
        return await freshFix(timeout: 10 - Self.goodStartSeconds)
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
        pullOff = StartDirection(DriveLine(plan.polyline))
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
        zoneLines = ZoneLines()
        saidToll = false
        openPreview = nil
        wayAroundOffer = nil
        ownRouteID = plan.savedRouteID
        waysFollowed = []
        drive = ActiveDrive(
            id: id, engine: engine, plan: plan, context: context,
            zones: store.zones(for: context, routeID: plan.savedRouteID), startedAt: startedAt
        )
        recordRoute()
        findUsualTime()
        chose(plan)
        others = store.otherRoutes(for: context, than: plan.savedRouteID)
        location.startUpdating()
        location.enableNavigationMode()
        guide(engine, on: plan, isNewDrive: true)
        lookForTurns(of: plan)
        wiring.wire(engine, savedRouteID: plan.savedRouteID)
        engine.roadNameProvider = { [weak self] in self?.roads.name(of: $0) }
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
        rest = DriveRest()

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
        stopLooking()
        if let drive { zoneLines.follow(plan.zoneCandidate, zones: drive.zones) }
        showZoneLine()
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
        let previous = lastFix
        lastFix = fix
        updateLocationHealth()
        rest.note(fix)
        tendRest()
        let engine = drive.engine

        switch phase {
        case .active:
            engine.updateLocation(fix, road: roads.read(fix))
            recorder.append(fix)
            noteLeaving(at: fix)
            if engine.hasArrived {
                handleArrival(on: fix)
            } else {
                if !engine.isOffRoute, recovery.pendingEvent != nil, !recovery.isInFlight {
                    recovery.returnedToRoute()
                }
                endHushOnceFollowingRoute(engine)
                noteMovement(from: previous, to: fix)
                noteDeparture(engine)
                watchStart(fix, engine: engine)
                followRoads(fix, engine: engine)
                lookAgain(engine)
                tendZones(engine, fix)
                if let tollsEndAt = self.drive?.plan.lastTollMeters, !engine.isOffRoute,
                   let along = engine.navPose?.distanceAlongRoute, along > tollsEndAt {
                    self.drive?.plan.lastTollMeters = nil
                }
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

    private func noteLeaving(at fix: CLLocation) {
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

    // MARK: - Standing still

    /// A car broken down for an hour must not use up the battery the phone is needed for.
    private func tendRest() {
        guard phase == .active else { return }
        let wasResting = rest.isResting
        rest.update(
            now: effects.now(), lastFixSeenAt: lastFixSeenAt,
            isCharging: effects.isCharging(), emergencyIsOpen: effects.emergencyIsOpen()
        )
        guard rest.isResting != wasResting else { return }
        if rest.isResting { location.easeNavigationMode() } else { location.enableNavigationMode() }
        effects.keepScreenAwake(!rest.isResting)
    }

    // MARK: - Apple Maps open over the drive

    static let hushedMeters = 1_609.0

    func hushForMaps() {
        guard let drive, phase == .active else { return }
        leftForMaps = (routeToken, drive.engine.navPose?.distanceAlongRoute ?? 0)
        effects.hush(true)
    }

    func endHush() {
        guard leftForMaps != nil else { return }
        leftForMaps = nil
        effects.hush(false)
    }

    /// Still on the planned route a mile later: the driver only looked.
    private func endHushOnceFollowingRoute(_ engine: NavigationEngine) {
        guard let leftForMaps, leftForMaps.routeToken == routeToken, !engine.isOffRoute,
              let along = engine.navPose?.distanceAlongRoute,
              along - leftForMaps.along >= Self.hushedMeters else { return }
        endHush()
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
            let routes = zones.leastCrossing(fetched.map(\.zoneCandidate)).map { fetched[$0.index] }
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
        case .switchTo where drive.plan.isOwn:
            endLiveCheck()
            liveTime.askSoon()
        case .switchTo(let index):
            effects.haptic(.rerouteSuggestion)
            restart(engine, on: routes[index].adhocPlan, saying: RerouteNotice())
            ownRouteID = nil
            engine.announceRerouting(Self.betterWayLine)
        }
    }

    // MARK: - Off-route recovery

    func offRouteFired(_ event: OffRouteEvent, engine: NavigationEngine) {
        guard let drive, drive.engine === engine, phase == .active else { return }
        if pullOff?.isSearching == true {
            startMiss = event
            return
        }
        if followUsualWayAround(event, engine: engine) { return }
        recovery.eventFired(event, on: drive.plan.polyline)
        if isTakingOtherRoad(event) { return }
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
        chose(around.plan)
        persistSnapshot()
        return true
    }

    func answerWayAround(_ takesIt: Bool) {
        guard let offer = wayAroundOffer else { return }
        wayAroundOffer = nil
        store.answerWayAround(offer, takesIt: takesIt)
    }

    /// The screen changes to "Rerouting" and the phone buzzes in the same second.
    private func noteDeparture(_ engine: NavigationEngine) {
        guard engine.isOffRoute else {
            if !recovery.isInFlight { departure = nil }
            detour?.update(target: engine.currentStepIndex, isOnRoute: true, now: effects.now())
            return
        }
        detour?.update(target: engine.currentStepIndex, isOnRoute: false, now: effects.now())
        guard trial == nil, pullOff?.isSearching != true, departure?.hasBuzzed != true, !mayTakeOtherRoad else { return }
        noteSearch()
    }

    private func noteSearch() {
        var now = departure ?? Departure(isSameDetour: detour?.isSame(at: effects.now()) ?? false)
        if !now.hasBuzzed, !now.isSameDetour { effects.haptic(.rerouteSuggestion) }
        now.hasBuzzed = true
        departure = now
    }

    private var mayTakeOtherRoad: Bool {
        guard let drive, let lastFix else { return false }
        return others.contains {
            !notMeant.contains($0.id) && OtherRoad($0, fix: lastFix, leaving: drive.plan.polyline) != nil
        }
    }

    /// Nothing is said while an answer comes quickly; the first turn says it all.
    private func saySearching(_ engine: NavigationEngine, token: UUID) {
        searchingLineTask?.cancel()
        searchingLineTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(OffRouteRecoveryController.liveAnswerSeconds))
            guard !Task.isCancelled, let self, self.isLive(engine, token: token), self.recovery.isInFlight,
                  engine.isOffRoute, let departure = self.departure,
                  !departure.isSameDetour, !departure.saidSearching else { return }
            self.departure?.saidSearching = true
            engine.announceRerouting(Self.searchingLine)
        }
    }

    // MARK: - Pulling off

    private func watchStart(_ fix: CLLocation, engine: NavigationEngine) {
        guard var pullOff else { return }
        let wantsRoute = pullOff.update(fix, now: effects.now())
        self.pullOff = pullOff.isOver ? nil : pullOff
        if wantsRoute { findStart(fix, engine: engine) }
        if pullOff.isOver, let missed = startMiss {
            startMiss = nil
            if engine.isOffRoute { offRouteFired(here(missed), engine: engine) }
        }
    }

    private func findStart(_ fix: CLLocation, engine: NavigationEngine) {
        let event = OffRouteEvent(
            coordinate: fix.coordinate, courseDegrees: fix.course, speedMPS: fix.speed,
            distanceAlongRoute: engine.navPose?.distanceAlongRoute ?? 0, currentStepIndex: engine.currentStepIndex
        )
        guard let input = recoveryInput(event, engine: engine, isStart: true), recovery.reserve() else {
            pullOff = nil
            return
        }
        let token = routeToken
        recoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.recovery.attempt(input)
            guard self.isLive(engine, token: token) else { return }
            guard self.pullOff?.isSearching == true else {
                if engine.isOffRoute, let missed = self.recovery.pendingEvent {
                    self.launchRecovery(self.here(missed), engine: engine)
                }
                return
            }
            if let plan = outcome.plan, plan.isOwn || self.drive?.plan.isOwn == false,
               !plan.turnsBack(from: self.lastFix.flatMap { $0.course >= 0 ? $0.course : nil } ?? fix.course) {
                self.pullOff = nil
                self.startMiss = nil
                self.restart(engine, on: plan, saying: RerouteNotice())
                if case .foundOnPhone = outcome { self.beginLiveCheck() }
            } else {
                self.pullOff = nil
                if let missed = self.startMiss {
                    self.startMiss = nil
                    if engine.isOffRoute { self.offRouteFired(self.here(missed), engine: engine) }
                }
            }
        }
    }

    /// Looks for a way back before its turn when the signal, the distance or a stop makes it worthwhile.
    private func lookAgain(_ engine: NavigationEngine) {
        guard trial == nil, engine.isOffRoute, let missed = recovery.pendingEvent, recovery.isExtraTryDue(
            drivenMeters: drivenMeters,
            standingSeconds: standingSince.map { effects.now().timeIntervalSince($0) } ?? 0
        ) else { return }
        engine.beginOffRouteRecovery()
        launchRecovery(here(missed), engine: engine)
    }

    /// The same miss, from where the car is now.
    private func here(_ event: OffRouteEvent) -> OffRouteEvent {
        guard let fix = lastFix else { return event }
        return OffRouteEvent(
            coordinate: fix.coordinate, courseDegrees: fix.course >= 0 ? fix.course : nil,
            speedMPS: max(0, fix.speed), distanceAlongRoute: event.distanceAlongRoute,
            currentStepIndex: event.currentStepIndex
        )
    }

    // MARK: - Roads the driver knows

    private func chose(_ plan: RoutePlan) {
        ownRoad = plan.isOwn ? (plan: plan, follower: LineFollower(DriveLine(plan.polyline))) : nil
    }

    private func noteMovement(from previous: CLLocation?, to fix: CLLocation) {
        if fix.speed >= GPSSignal.movingSpeedMPS {
            standingSince = nil
            if let previous { drivenMeters += DriveGeometry.meters(previous.coordinate, fix.coordinate) }
        } else if fix.speed >= 0 {
            let since = standingSince ?? effects.now()
            standingSince = since
            if effects.now().timeIntervalSince(since) >= Self.standingSeconds { recovery.forgetMisses() }
        }
        recovery.carMoved(to: fix.coordinate)
    }

    private func followRoads(_ fix: CLLocation, engine: NavigationEngine) {
        if let offer = mirror.rerouteSuggestion { lastOffer = (offer.routeID, effects.now()) }
        if var trying = trial {
            for index in trying.roads.indices { trying.roads[index].update(fix) }
            trying.roads.removeAll { !$0.follower.isOn }
            trial = trying
            settleTrial(engine)
        }
        followOwnRoad(fix)
    }

    /// Half a mile back on the own road clears the count of misses. A road that was given up and is
    /// driven all the same becomes the route again, without a word.
    private func followOwnRoad(_ fix: CLLocation) {
        guard let plan = drive?.plan, var own = ownRoad else { return }
        guard !plan.isOwn || !recovery.rejoinTimes.isEmpty else {
            ownRoad?.follower.leave()
            return
        }
        own.follower.update(fix)
        ownRoad = own
        if plan.isOwn {
            if own.follower.meters >= Self.backOnRoadMeters { recovery.forgetMisses() }
        } else if own.follower.meters >= Self.pickUpMeters,
                  own.follower.metersAhead >= RouteRecoveryEngine.rejoinEndWindow,
                  !recovery.closed.contains(where: { $0.isUsed(by: own.plan.polyline) }) {
            take(own.plan, keepingBudget: true)
            nameZones(on: own.plan, isSpoken: false)
        }
    }

    /// True while the car may be on another saved route on purpose, or has just been given it.
    private func isTakingOtherRoad(_ event: OffRouteEvent) -> Bool {
        guard trial == nil, let drive, let fix = lastFix else { return trial != nil }
        if let tookUp, tookUp.routeID == drive.plan.savedRouteID,
           drivenMeters - tookUp.at < OtherRoad.meantMeters {
            notMeant.insert(tookUp.routeID)
            self.tookUp = nil
            return false
        }
        let roads = others.filter { !notMeant.contains($0.id) }.compactMap {
            OtherRoad($0, fix: fix, leaving: drive.plan.polyline)
        }
        guard !roads.isEmpty else { return false }
        let offer = lastOffer.flatMap {
            effects.now().timeIntervalSince($0.at) <= OtherRoad.offeredSeconds ? $0.routeID : nil
        }
        trial = (roads, event, effects.now(), offer)
        return true
    }

    private func settleTrial(_ engine: NavigationEngine) {
        guard let trial else { return }
        let seconds = effects.now().timeIntervalSince(trial.since)
        if !engine.isOffRoute {
            self.trial = nil
        } else if let road = trial.roads.first(where: {
            $0.route.id == trial.offered || $0.follower.meters >= OtherRoad.confirmMeters || seconds >= OtherRoad.confirmSeconds
        }), engine.signal == .good {
            self.trial = nil
            if !takeUp(road.route) { launchRecovery(here(trial.event), engine: engine) }
        } else if trial.roads.isEmpty || seconds >= Self.longestTrialSeconds {
            self.trial = nil
            launchRecovery(here(trial.event), engine: engine)
        }
    }

    private func takeUp(_ route: SavedLine) -> Bool {
        guard switchRoute(to: route.id, saying: "Taking \(route.name ?? "your other route")") else { return false }
        tookUp = (route.id, drivenMeters)
        return true
    }

    private func launchRecovery(_ event: OffRouteEvent, engine: NavigationEngine) {
        guard let input = recoveryInput(event, engine: engine), recovery.reserve() else { return }
        let token = routeToken
        noteSearch()
        saySearching(engine, token: token)
        recoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.recovery.attempt(input)
            self.apply(outcome, to: engine, token: token)
        }
    }

    private func recoveryInput(
        _ event: OffRouteEvent, engine: NavigationEngine, isStart: Bool = false
    ) -> OffRouteRecoveryController.Input? {
        guard let drive, drive.engine === engine else { return nil }
        let token = routeToken
        return OffRouteRecoveryController.Input(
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
            isOffRoute: { [weak engine] in isStart || engine?.isOffRoute ?? false },
            prefersStraight: detour?.isSame(at: effects.now()) ?? false,
            isStart: isStart,
            wayBack: { [weak self, weak engine] in
                guard let self, let engine else { return nil }
                return await self.wayBack(from: event, engine: engine)
            }
        )
    }

    private func wayBack(from event: OffRouteEvent, engine: NavigationEngine) async -> WayBack? {
        guard let drive, let end = drive.plan.destination else { return nil }
        let position = engine.currentCoordinate ?? event.coordinate
        let isMoving = lastFix.map { $0.speed >= 0 && $0.course >= 0 } ?? false
        let road = roads.position.flatMap { $0.confidence >= NavigationEngine.placementConfidence ? $0 : nil }
        let line = drive.plan.polyline
        let closedUntil = recovery.closed.isEmpty ? nil : recovery.closedUntil(
            on: line, cumulative: RouteGeometry.cumulativeDistances(line), after: event.distanceAlongRoute
        )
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
            ),
            closed: recovery.closed.compactMap(\.zone),
            notBefore: closedUntil.map { $0 + ClosedStretch.aimPastMeters[0] } ?? 0,
            goesDirect: drive.plan.isOwn && recovery.hasGivenUp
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
        if let plan = outcome.plan {
            restart(engine, on: plan, saying: notice(for: plan))
            detour = Detour(
                firstTurn: engine.upcomingManeuvers.first { ![.depart, .continueOn, .arrive].contains($0.kind) }?.id,
                at: effects.now()
            )
        }
        switch outcome {
        case .spliced(_, let abandonedRouteID):
            mirror.suppressRerouteAfterRecovery(abandonedRouteID: abandonedRouteID, at: effects.now())
        case .rerouted, .directToDestination:
            break
        case .foundOnPhone(_, let abandonedRouteID):
            mirror.suppressRerouteAfterRecovery(abandonedRouteID: abandonedRouteID, at: effects.now())
            beginLiveCheck()
        case .failed, .dropped:
            engine.clearOffRouteRecovery()
        }
    }

    /// What to say with the first turn of a new route, asked before that route replaces the old one.
    private func notice(for plan: RoutePlan) -> RerouteNotice {
        if !plan.isOwn, givesUpOwnRoad { return RerouteNotice(line: Self.giveUpLine, after: [Self.giveUpLine]) }
        guard let departure, !departure.isSameDetour, !departure.saidSearching else { return RerouteNotice() }
        return plan.isOwn
            ? RerouteNotice(line: Self.rejoinLine, reason: Self.rejoinReason) : RerouteNotice(line: Self.searchingLine)
    }

    private var givesUpOwnRoad: Bool {
        guard let plan = drive?.plan, plan.isOwn else { return false }
        let length = RouteGeometry.cumulativeDistances(plan.polyline).last ?? 0
        return length - (recovery.leftAt ?? 0) > Self.giveUpLineMeters
    }

    private func put(_ engine: NavigationEngine, on plan: RoutePlan) {
        drive?.plan = plan
        recordRoute()
        guide(engine, on: plan, isNewDrive: false)
        mirror.activeRouteCoords = plan.polyline
        wiring.rewarm(engine)
    }

    private func restart(_ engine: NavigationEngine, on plan: RoutePlan, saying notice: RerouteNotice) {
        var notice = notice
        var plan = plan
        if plan.zoneNote == nil, let drive, let note = drive.plan.zoneNote, note.isAvoided,
           drive.zones.validate(plan.zoneCandidate).isValid { plan.zoneNote = note }
        put(engine, on: plan)
        if let zones = noteZones(on: plan) { notice.after.append(zones) }
        engine.introduceRoute(with: notice)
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
        endHush()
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

    /// - Parameter line: said when the route was taken up without a tap.
    @discardableResult
    func switchRoute(to routeID: UUID, saying line: String? = nil) -> Bool {
        guard phase == .active, let engine = drive?.engine else { return false }
        guard let plan = store.savedPlan(routeID: routeID) else {
            mirror.rerouteSuggestion = nil
            return false
        }
        tookUp = nil
        ownRouteID = nil
        chose(plan)
        take(plan, keepingBudget: false)
        if let line { engine.announceRerouting(line) }
        nameZones(on: plan)
        return true
    }

    /// Puts the drive on a road of the driver's own, from wherever the car is along it.
    private func take(_ plan: RoutePlan, keepingBudget: Bool) {
        guard let drive else { return }
        recovery.reset(keepingBudget: keepingBudget)
        trial = nil
        detour = nil
        pullOff = nil
        startMiss = nil
        others = store.otherRoutes(for: drive.context, than: plan.savedRouteID)
        self.drive?.plan = plan
        self.drive?.zones = store.zones(for: drive.context, routeID: plan.savedRouteID)
        guide(drive.engine, on: plan, isNewDrive: false)
        lookForTurns(of: plan)
        wiring.wire(drive.engine, savedRouteID: plan.savedRouteID)
        recordRoute()
        findUsualTime()
        observe()
        persistSnapshot()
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
        endHush()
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
        recovery.forgetPlaces()
        ownRoad = nil
        others = []
        trial = nil
        lastOffer = nil
        tookUp = nil
        notMeant = []
        standingSince = nil
        departure = nil
        detour = nil
        pullOff = nil
        startMiss = nil
        searchingLineTask?.cancel()
        searchingLineTask = nil
        self.drive = nil
        savedDrive = nil
        stopLooking()
        zoneLines = ZoneLines()
        showZoneLine()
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
        drive.engine.updateSignal(now: now)
        switch phase {
        case .active:
            tendRest()
            zoneLines.expire(along: nil, now: now)
            showZoneLine()
            settleTrial(drive.engine)
            lookAgain(drive.engine)
            // Fixes update the Lock Screen; without them nothing else would say so there.
            if drive.engine.signal == .lost || drive.engine.signal == .waiting {
                activity.update(drive.engine, usualDeltaMinutes(of: drive))
            }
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
            lacksLiveTraffic: nextLiveCheck != nil,
            zoneNote: drive.plan.zoneNote,
            lastTollMeters: drive.plan.lastTollMeters,
            isPickedRoute: drive.plan.kind == .picked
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
            kind: snapshot.isSavedRoute ? .saved(routeID: routeStillSaved ? snapshot.savedRouteID : nil)
                : snapshot.isPickedRoute == true ? .picked : .adhoc,
            polyline: polyline,
            steps: snapshot.steps.map(\.toNavStep),
            expectedTravelTime: snapshot.expectedTravelTime,
            mkRoute: nil,
            zoneNote: snapshot.zoneNote,
            lastTollMeters: snapshot.lastTollMeters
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
        nameZones(on: plan, isSpoken: false)
        effects.speak("Resuming navigation to \(snapshot.destinationName).")
    }
}

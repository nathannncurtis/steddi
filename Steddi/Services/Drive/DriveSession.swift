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
    /// How long a start waits for the driver to turn location on in Settings.
    static let settingsReturnSeconds: TimeInterval = 5 * 60
    /// How long an open route choice waits for newer routes.
    static let lookAgainSeconds: TimeInterval = 3
    /// 11 mph: faster than anyone leaves a parking space.
    static let underWayMPS = 4.9
    static let goodStartAccuracy: CLLocationAccuracy = 25
    static let goodStartSeconds: TimeInterval = 3
    static let weakFixAccuracy: Double = 65
    static let snapshotSeconds: TimeInterval = 10
    static let resumeWindow: TimeInterval = 30 * 60
    /// How long a drive can be picked up again after the app was closed with the car connected.
    static let closedWindow: TimeInterval = 10 * 60
    static let restartWindow: TimeInterval = 10 * 60
    static let maxRestarts = 2
    /// How long a drive picked up again waits for a position before it goes on without a word.
    static let resumeLookSeconds: TimeInterval = 10
    /// 800 feet.
    static let resumeDoorMeters: Double = 244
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
    /// "3 min over usual" stays until the drive is this far from it, so it does not flip back and forth.
    static let usualDeltaChangeSeconds: TimeInterval = 45
    static let turnLookupSeconds: TimeInterval = 10
    /// The way over to a route the driver switched to is waited for this long.
    static let switchLookupSeconds = 5.0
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
    /// At a stop of a trip that goes on by itself: the next turn is shown, and nothing is said until the car leaves.
    private(set) var isAtTripStop = false
    /// The route of the leg after this one, when it is known.
    private(set) var nextLeg: KeptLeg?
    /// The car has parked after an arrival, so the map has done its work.
    private(set) var isParked = false
    /// False when the last drive closed by itself. Nothing covers the screen then.
    private(set) var wasEndedByDriver = false
    private(set) var failedStart: FailedStart?
    private(set) var waitingStart: WaitingStart?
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
    @ObservationIgnored private let network: DriveNetwork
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
    @ObservationIgnored private var remindedCommuteID: UUID?
    /// The first route on the preview screen, when a zone put it first.
    @ObservationIgnored private var previewedDetour: ZoneDetour?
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
    @ObservationIgnored private var wasUnderWay = false
    @ObservationIgnored private var shownUsualDelta: Int?
    @ObservationIgnored private var arrivedAt: Date?
    @ObservationIgnored private var arrivedCoordinate: CLLocationCoordinate2D?
    @ObservationIgnored private var hasDeparted = false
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
    @ObservationIgnored private var rest = DriveRest()
    /// Where the driver left for Apple Maps, while this drive's voice is quiet.
    @ObservationIgnored private var leftForMaps: (routeToken: UUID, along: Double)?
    @ObservationIgnored private var routingToken: UUID?
    /// The start the driver went to Settings for, and when.
    @ObservationIgnored private var leftForSettings: (start: FailedStart, at: Date)?
    @ObservationIgnored private var housekeepingTask: Task<Void, Never>?
    @ObservationIgnored private(set) var autoAdvanceTask: Task<Void, Never>?
    @ObservationIgnored private(set) var recoveryTask: Task<Void, Never>?
    /// The route the last search for a way back was started on. Its answer is dropped on any other.
    @ObservationIgnored private var recoveryToken: UUID?
    @ObservationIgnored private(set) var timeRefreshTask: Task<Void, Never>?
    @ObservationIgnored private(set) var switchTask: Task<Void, Never>?
    @ObservationIgnored var switchLookupSeconds = DriveSession.switchLookupSeconds
    @ObservationIgnored private(set) var pendingStartTask: Task<Void, Never>?
    @ObservationIgnored private var didCheckResume = false
    @ObservationIgnored private var resumedDriveID: UUID?
    /// A drive picked up again after the app was closed in the car, which closing it does not end.
    @ObservationIgnored private var outlivesClosing = false
    @ObservationIgnored private var resumeLookUntil: Date?
    @ObservationIgnored private var restarts: [Date] = []
    @ObservationIgnored private var carLeftAt: Date?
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
        network = dependencies.network
        mirror = dependencies.mirror
        commuteStarts = dependencies.commuteStarts
        uiRoutes = dependencies.uiRoutes
        askLiveTime = dependencies.liveTime
        makeEngine = dependencies.makeEngine
        roads = DriveRoads(source: dependencies.roads)
        recovery = OffRouteRecoveryController(
            fetcher: dependencies.fetcher,
            speak: effects.speak,
            haptic: effects.haptic,
            now: dependencies.effects.now,
            network: dependencies.network
        )
        mirror.clock = dependencies.effects.now
        mirror.onFirstOffer = { [weak self] in self?.announceOffer($0) }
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
    /// - Parameter saysStart: names the drive aloud once, for a start the driver did not touch the phone for.
    @discardableResult
    func start(
        _ request: DriveStartRequest, preview: DrivePreviewPolicy = .never, waits: Bool = false, saysStart: Bool = false
    ) async -> DriveStartOutcome {
        if phase == .arrived { end(.superseded) }
        endIfLeftParked()
        let pausedTrip = phase == .betweenLegs && drive == nil
        guard (phase == .idle || pausedTrip), !isCalculatingRoute else {
            return reportUnderway().map(DriveStartOutcome.failed) ?? .busy
        }
        if pausedTrip { end(.tripPaused) }

        let token = UUID()
        stopWaiting()
        routingToken = token
        failedStart = nil
        previewedDetour = nil
        leftForSettings = nil
        directionQuestion = nil
        if location.wasNeverAsked { location.requestPermission() }

        guard var outcome = await look(for: request, preview: preview, token: token) else { return .busy }
        let hasWaited = waits && waitCause(outcome) != nil
        if hasWaited {
            guard let later = await wait(after: outcome, for: request, preview: preview, token: token) else {
                return .busy
            }
            outcome = later
        }
        routingToken = nil
        switch outcome {
        case .failed(let failure): failedStart = FailedStart(failure: failure, request: request, preview: preview)
        case .needsDirection(let question): directionQuestion = question
        case .started: if saysStart, !hasWaited { sayStart() }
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

    /// Nil while there is no drive yet, as when the same start arrives twice.
    private func reportUnderway() -> DriveStartFailure? {
        guard let drive, !isCalculatingRoute else { return nil }
        let failure = DriveStartFailure.underway(to: drive.context.destinationName)
        failedStart = FailedStart(failure: failure)
        return failure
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
            onlineSince = network.isConnected() ? onlineSince ?? now : nil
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
        stopWaiting()
        let fix = preciseFix
        begin(plan, context, fresh: true, offRouteGrace: Self.isUnderWayElsewhere(fix, plan: plan) ? 0 : nil)
        if let previewedDetour, previewedDetour.begins(with: plan.polyline) { note(previewedDetour) }
        previewedDetour = nil
        // A route marked on the preview was picked knowing it.
        nameZones(on: plan, isSpoken: plan.zoneNote == nil, after: plan.phoneNotice)
        if let notice = plan.phoneNotice {
            if plan.zoneNote != nil { effects.speak(notice + ".") }
            beginLiveCheck()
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
        let newer = await TimeLimit.value(within: Self.lookAgainSeconds) { [weak self] () -> DriveRouteChoice.Start? in
            guard let self, let fix = await self.freshFix(timeout: Self.lookAgainSeconds) else { return nil }
            let zones = self.store.zones(for: old.context, routeID: nil)
            guard case .route(let choice)? = await self.startRoute(
                from: fix, context: old.context, preferences: old.preferences, zones: zones, alternates: true
            ) else { return nil }
            return choice
        }
        guard phase == .idle, let newer else { return nil }
        previewedDetour = ZoneDetour(around: newer.avoided, line: newer.routes[0].polyline)
        return makePreview(newer, context: old.context, preferences: old.preferences, address: old.address)
    }

    private func makePreview(
        _ choice: DriveRouteChoice.Start, context: DriveContext, preferences: RoutePreferences,
        address: String?
    ) -> DrivePreview {
        DrivePreview(
            routes: Array(choice.routes.prefix(3)), context: context, preferences: preferences,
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
                routes, insteadOf: nil, from: from, to: to, preferences: leg.preferences, zones: zones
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
        if drive.plan.isSaved { liveTime.askSoon() } else { beginLiveCheck(lacksTraffic: false) }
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

    /// Without a precise position the driving screen opens and never moves or speaks.
    private func canFollowCar() async -> Bool {
        // Waits for the answer to the question iOS shows, and asks for the precise position for this drive.
        if [.approximate, .notAsked].contains(location.accessProblem) { _ = await freshFix(timeout: 0) }
        switch location.accessProblem {
        case nil, .notAsked, .waiting: return true
        case .off, .restricted, .approximate: return false
        }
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
            guard let self, self.wayAroundSearch != nil,
                  self.isLive(engine, token: token) || (self.isAtTripStop && self.routeToken == token) else { return }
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
        if plan.phoneNotice != nil { beginLiveCheck() }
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
        token: UUID,
        address: String? = nil
    ) async -> DriveStartOutcome {
        guard context.destination != nil else { return .failed(.notFound) }
        guard let fix = await startFix() else { return .failed(.noLocation) }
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
        case .missing(let gap, let trouble)?:
            return .failed(.noRoute(gap, trouble, to: context.destinationName))
        case nil: return .failed(.notFound)
        }
        var context = context
        context.preferences = preferences

        if preview {
            previewedDetour = ZoneDetour(around: choice.avoided, line: choice.routes[0].polyline)
            return .needsPreview(makePreview(
                choice, context: context, preferences: preferences, address: address
            ))
        }
        begin(choice, context, fresh: fresh)
        return .started
    }

    private func begin(_ choice: DriveRouteChoice.Start, _ context: DriveContext, fresh: Bool) {
        let plan = choice.routes[0].adhocPlan
        begin(plan, context, fresh: fresh)
        note(ZoneDetour(around: choice.avoided, line: plan.polyline))
        nameZones(on: plan, isStart: true, after: plan.phoneNotice)
        if plan.phoneNotice != nil { beginLiveCheck() }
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
        kept: DriveRouteChoice.Start? = nil,
        insteadOf usual: [CLLocationCoordinate2D]? = nil
    ) async -> DriveStartRoutes.Answer? {
        guard let destination = context.destination else { return nil }
        return await startRoutes.find(
            from: fix, to: destination, preferences: preferences, zones: zones,
            alternates: alternates, insteadOf: usual, kept: kept, now: effects.now()
        )
    }

    /// Shows the zones a new route crosses and says what is new about its zones and tolls.
    private func nameZones(
        on plan: RoutePlan, isSpoken: Bool = true, isStart: Bool = false, after notice: String? = nil
    ) {
        // At a trip stop they are named on leaving.
        guard !isAtTripStop else { return }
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
            lines.append("Your route goes through \(RouteValidationResult.names(named))")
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

    private func begin(
        _ plan: RoutePlan, _ context: DriveContext, fresh: Bool, offRouteGrace: TimeInterval? = nil
    ) {
        let stop = tripStop
        // The finished leg stays on screen until now, and the last thing it says is heard out.
        if phase == .betweenLegs { stopDrive(keepsLocation: true, finishingSentence: true) }
        if let tripID = context.tripID {
            store.tripLegStarted(id: tripID, now: effects.now())
            nextLegLookAt = .distantPast
        }
        if fresh {
            beginFresh(plan, context, offRouteGrace: offRouteGrace)
        } else {
            install(plan: plan, context: context, id: UUID(), startedAt: effects.now())
        }
        pullOff = StartDirection(DriveLine(plan.polyline))
        guard let stop else { return }
        if !stop.hasLeft {
            tripStop = stop
            waitAtStop()
        } else if stop.wasPassed {
            tripStop = stop
        }
    }

    private func beginFresh(_ plan: RoutePlan, _ context: DriveContext, offRouteGrace: TimeInterval?) {
        recovery.reset(keepingBudget: false)
        if let commuteID = context.commuteID {
            effects.clearCommuteAlerts(commuteID)
            if let direction = context.direction { store.commuteDriveBegan(commuteID: commuteID, direction: direction) }
        }
        install(plan: plan, context: context, id: UUID(), startedAt: effects.now(), offRouteGrace: offRouteGrace)
        drive?.remindsVoiceIsOff = effects.remindsVoiceIsOff(context.commuteID != nil)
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
        clearRouteSaveOffer()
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
        guide(engine, on: plan, isNewDrive: true, offRouteGrace: offRouteGrace)
        engine.marksDestination = context.commuteID == nil
        lookForTurns(of: plan)
        wiring.wire(engine, savedRouteID: plan.savedRouteID)
        engine.roadNameProvider = { [weak self] in self?.roads.name(of: $0) }
        feedFloor = effects.now().addingTimeInterval(-5)
        lastFix = nil
        lastTouchAt = nil
        forgetArrival()
        hasDeparted = false
        wasUnderWay = false
        shownUsualDelta = nil
        setQuiet(false)
        parking = ParkingWatch(
            doors: [plan.polyline.last, context.destination].compactMap { $0 }, places: store.parkingPlaces(),
            start: recorder.points.first?.coordinate, isCarConnected: isCarConnected, now: effects.now()
        )

        observe()
        showActivity()
        effects.keepScreenAwake(true)
        rest = DriveRest()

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
    /// - Parameters:
    ///   - along: where on the plan the car is, nil when it has yet to be matched.
    ///   - liveSeconds: the time left from there, when it is known with traffic.
    private func guide(
        _ engine: NavigationEngine, on plan: RoutePlan, isNewDrive: Bool, offRouteGrace: TimeInterval? = nil,
        startingAlong along: Double? = nil, liveSeconds: TimeInterval? = nil
    ) {
        engine.startNavigation(
            polyline: plan.polyline,
            steps: plan.steps,
            expectedTravelTime: plan.expectedTravelTime,
            preservingAlerts: !isNewDrive,
            destination: drive?.context.destination,
            offRouteGrace: offRouteGrace,
            checksSavedTime: plan.isSaved && liveSeconds == nil,
            startingAlong: along
        )
        if let liveSeconds { engine.refreshRemainingTravelTime(liveSeconds) }
        routeToken = UUID()
        routeAskedAt = effects.now()
        parking?.doors = [plan.polyline.last, drive?.context.destination].compactMap { $0 }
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
        let driven = drive.underWayAt.map { effects.now().timeIntervalSince($0) } ?? 0
        let over = driven + drive.engine.etaSeconds - usual
        shownUsualDelta = Self.usualDelta(seconds: over, shown: shownUsualDelta)
        return shownUsualDelta
    }

    static func usualDelta(seconds: TimeInterval, shown: Int?) -> Int {
        if let shown, abs(seconds - Double(shown) * 60) < usualDeltaChangeSeconds { return shown }
        return Int((seconds / 60).rounded())
    }

    private func observe(continuesDrive: Bool = false) {
        guard let drive else { return }
        let models = store.models(for: drive.context)
        mirror.startObserving(
            engine: drive.engine,
            commute: models.commute,
            direction: drive.context.direction,
            trip: models.trip,
            destinationName: drive.context.destinationName,
            routeID: drive.plan.savedRouteID,
            continuesDrive: continuesDrive
        )
    }

    // MARK: - Feed

    func ingest(_ fix: CLLocation) {
        guard let drive, fix.timestamp != lastFixStamp else { return }
        noteClock(effects.now())
        guard fix.horizontalAccuracy >= 0, fix.timestamp >= feedFloor else { return }
        lastFixStamp = fix.timestamp
        lastFixSeenAt = effects.now()
        let previous = lastFix
        lastFix = fix
        updateLocationHealth()
        rest.note(fix)
        tendRest()
        let engine = drive.engine
        parking?.note(fix)
        tripStop?.note(fix, lastRolledAt: parking?.lastRolledAt)
        if isAtTripStop, tripStop?.hasLeft == true || engine.hasArrived { leaveStop() }
        wakeIfDriving()

        switch phase {
        case .active:
            let found = placeOfResumedDrive(fix)
            if found == .atDoor {
                endAtDoor(fix)
                return
            }
            engine.updateLocation(fix, road: roads.read(fix))
            if let found { goOnAfterResume(found) }
            noteUnderWay(engine)
            recorder.append(fix)
            noteLeaving(at: fix)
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
                mirror.tendOffer()
                tendLiveTime(engine)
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

    /// After the phone's clock is set back, the times kept so far would hold everything up until it catches up.
    private func noteClock(_ now: Date) {
        guard now < max(feedFloor, lastFixSeenAt ?? .distantPast) else { return }
        feedFloor = now.addingTimeInterval(-5)
        lastTouchAt = nil
        liveTime.askSoon()
        if nextLiveCheck != nil { nextLiveCheck = now }
        nextTurnLookup = .distantPast
        nextLegLookAt = .distantPast
        nextWayBackAt = .distantPast
        guard let lastFixSeenAt, now < lastFixSeenAt else { return }
        let change = now.timeIntervalSince(lastFixSeenAt)
        arrivedAt = arrivedAt?.addingTimeInterval(change)
        standingSince = standingSince?.addingTimeInterval(change)
        drive?.underWayAt = drive?.underWayAt?.addingTimeInterval(change)
    }

    private func noteUnderWay(_ engine: NavigationEngine) {
        guard engine.isUnderWay, !wasUnderWay else { return }
        wasUnderWay = true
        mirror.droveOff()
        guard drive?.underWayAt == nil else { return }
        drive?.underWayAt = effects.now()
        persistSnapshot()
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
        guard phase == .active, !isAtTripStop else { return }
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
            self.drive?.zoneDetour?.add(routes[index].polyline)
            effects.haptic(.rerouteSuggestion)
            restart(engine, on: routes[index].adhocPlan, saying: RerouteNotice())
            ownRouteID = nil
            engine.announceRerouting(Self.betterWayLine)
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
        // The way over to the other route is already being looked up.
        guard mirror.switchingRouteID == nil else {
            engine.clearOffRouteRecovery()
            return
        }
        mirror.withdrawOffer()
        if pullOff?.isSearching == true {
            startMiss = event
            return
        }
        if followUsualWayAround(event, engine: engine) { return }
        recovery.eventFired(event, on: drive.plan.polyline)
        if isTakingOtherRoad(event) { return }
        if recovery.isAttemptDue {
            launchRecovery(event, engine: engine)
        } else if !isRecovering {
            engine.clearOffRouteRecovery()
        }
    }

    private var isRecovering: Bool { recovery.isInFlight && recoveryToken == routeToken }

    /// Redraws the line the way the driver went around here on an earlier day, with no word and no buzz.
    private func followUsualWayAround(_ event: OffRouteEvent, engine: NavigationEngine) -> Bool {
        guard let around = usualWayAround(event) else { return false }
        waysFollowed.insert(around.wayID)
        recovery.returnedToRoute()
        put(engine, on: around.plan)
        chose(around.plan)
        persistSnapshot()
        return true
    }

    private func usualWayAround(_ event: OffRouteEvent) -> (plan: RoutePlan, wayID: UUID)? {
        guard let drive, let routeID = ownRouteID, drive.plan.savedRouteID == routeID else { return nil }
        return store.planAround(
            routeID: routeID, event: event, context: drive.context, now: effects.now(), except: waysFollowed
        )
    }

    /// The screen turns to "Rerouting" a few seconds before the line is redrawn along the usual way around.
    private func mayFollowUsualWayAround(_ engine: NavigationEngine) -> Bool {
        guard waysBackGiven == 0, let fix = lastFix else { return false }
        return usualWayAround(OffRouteEvent(
            coordinate: fix.coordinate, courseDegrees: fix.course >= 0 ? fix.course : nil,
            speedMPS: max(0, fix.speed), distanceAlongRoute: engine.navPose?.distanceAlongRoute ?? 0,
            currentStepIndex: engine.currentStepIndex
        )) != nil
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
        guard trial == nil, mirror.switchingRouteID == nil, pullOff?.isSearching != true,
              departure?.hasBuzzed != true, !mayTakeOtherRoad, !mayFollowUsualWayAround(engine) else { return }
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
        recoveryToken = token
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
        guard !hush.isOn, trial == nil, mirror.switchingRouteID == nil, engine.isOffRoute, let missed = recovery.pendingEvent, recovery.isExtraTryDue(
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
        // A way onto the road the driver asked for is being looked up.
        guard !hush.isOn, let trial, mirror.switchingRouteID == nil else { return }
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
        guard let input = recoveryInput(event, engine: engine), recovery.reserve() else {
            if !isRecovering { engine.clearOffRouteRecovery() }
            return
        }
        let token = routeToken
        recoveryToken = token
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
        return phase == .active && engine.isNavigating && !engine.hasArrived && !hush.isOn
    }

    private func apply(_ outcome: OffRouteRecoveryController.Outcome, to engine: NavigationEngine, token: UUID) {
        guard isLive(engine, token: token) else { return }
        if let plan = outcome.plan {
            pullOff = nil
            startMiss = nil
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
        // At a trip stop they are named on leaving.
        if !isAtTripStop, let zones = noteZones(on: plan) { notice.after.append(zones) }
        engine.introduceRoute(with: notice)
        persistSnapshot()
    }

    // MARK: - Live time

    private func tendLiveTime(_ engine: NavigationEngine) {
        let now = effects.now()
        if !lacksLiveTraffic, liveTime.isMissing(at: now) { lacksLiveTraffic = true }
        guard liveTime.isDue(at: now), !hush.isOn, guidance == .onRoute, locationHealth == .ok,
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
        endHush()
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
            showWayBack()
        }
    }

    private func showWayBack() {
        guard let drive, let commuteID = drive.context.commuteID, let direction = drive.context.direction else { return }
        mirror.syncFromEngine(drive.engine)
        mirror.hasArrived = true
        effects.showWayBack(commuteID, direction)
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
        chose(plan)
        others = []
        trial = nil
        pullOff = nil
        startMiss = nil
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
        if !isCarConnected, parking?.isCarConnected == true { _ = parking?.carLeft(at: effects.now()) }
        parking?.forgetDriving()
        if isResting { wakeScreen() }
        if let drive {
            let isFromPhone = nextLiveCheck != nil && lacksLiveTraffic
            nameZones(on: drive.plan, isStart: true, after: isFromPhone ? "No live traffic" : nil)
        }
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
        carLeftAt = nil
        parking?.carCame()
        wake()
        drive?.engine.carConnected()
        noteCarInSnapshot()
    }

    func carDisconnected() {
        isCarConnected = false
        carLeftAt = effects.now()
        if !isAtTripStop, parking?.carLeft(at: effects.now()) == true {
            switch phase {
            case .active: setQuiet(true)
            case .arrived: park()
            case .betweenLegs where holdsNextLegChoice: pauseForNextLegChoice()
            default: break
            }
        }
        noteCarInSnapshot()
    }

    private func noteCarInSnapshot() {
        if phase == .active, savedDrive == nil { persistSnapshot() }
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
            if drive.context.tripID == nil { showWayBack() }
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
        if drive.engine.isOffRouteLatched { drive.engine.clearOffRouteRecovery() }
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
        stopDrive(finishingSentence: true)
        awaitingNextLeg = true
    }

    /// The driver chose the next leg. The prompt closes at once; the route
    /// fetch follows.
    func continueTrip() {
        guard phase == .betweenLegs, activeTripID != nil else { return }
        failedStart = nil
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
            stopDrive(finishingSentence: true)
            location.disableNavigationMode()
            activity.end(.cancelled)
            tripArrival = notice
            awaitingNextLeg = true
        }
    }

    func dismissTripArrival() {
        tripArrival = nil
    }

    // MARK: - Faster route

    private func announceOffer(_ offer: NavigationStateManager.RerouteSuggestionSnapshot) {
        guard let engine = drive?.engine else { return }
        effects.haptic(.rerouteSuggestion)
        let minutes = max(1, Int(offer.savingsMinutes.rounded()))
        let saving = minutes == 1 ? "1 minute" : "\(minutes) minutes"
        engine.mention(offer.roadName.map { "\($0) is \(saving) faster" } ?? "A faster route saves \(saving)")
    }

    /// The other road is taken at once while the car can still drive onto it. Past that, guidance
    /// goes on unchanged until the way over is known.
    /// - Parameter line: said when the route was taken up without a tap.
    /// - Returns: false when there is no such route to take.
    @discardableResult
    func switchRoute(to routeID: UUID, saying line: String? = nil) -> Bool {
        guard phase == .active, let drive else { return false }
        guard let plan = store.savedPlan(routeID: routeID) else {
            mirror.withdrawOffer()
            return false
        }
        guard mirror.switchingRouteID == nil else { return true }
        if let line {
            switchOver(to: plan, of: plan, saying: line)
            return true
        }
        let offer = mirror.rerouteSuggestion.flatMap { $0.routeID == routeID ? $0 : nil }
        let spoken = Self.switchLine(to: offer?.roadName)
        guard let car = carNow(on: drive.engine) else {
            switchOver(to: plan, of: plan, saying: spoken)
            return true
        }
        let isOnOtherRoad = drive.engine.isOffRoute
            || LiveRouteCheck.isDrivable(plan.polyline, insteadOf: drive.plan.polyline, car: car)
        if isOnOtherRoad, let along = LiveRouteCheck.place(of: car, on: plan.polyline) {
            switchOver(
                to: plan, of: plan, saying: spoken, startingAlong: along,
                liveSeconds: offer?.live.map { $0.offered - effects.now().timeIntervalSince($0.measuredAt) }
            )
        } else {
            findWayOver(to: plan, routeID: routeID, offer: offer, car: car, drive: drive)
        }
        return true
    }

    private static func switchLine(to road: String?) -> String { "Switching to \(road ?? "the faster route")." }

    private func carNow(on engine: NavigationEngine) -> LiveRouteCheck.Car? {
        engine.currentCoordinate.map {
            LiveRouteCheck.Car(
                coordinate: $0, courseDegrees: lastFix.flatMap { $0.course >= 0 ? $0.course : nil },
                speedMPS: max(0, lastFix?.speed ?? 0)
            )
        }
    }

    /// - Parameter road: the whole saved route, which `plan` may only lead onto.
    private func switchOver(
        to plan: RoutePlan, of road: RoutePlan, saying line: String,
        startingAlong along: Double? = nil, liveSeconds: TimeInterval? = nil
    ) {
        tookUp = nil
        ownRouteID = nil
        chose(road)
        take(plan, keepingBudget: false, startingAlong: along, liveSeconds: liveSeconds)
        drive?.engine.announceRerouting(line)
        nameZones(on: plan)
    }

    /// Puts the drive on a road of the driver's own, from wherever the car is along it.
    private func take(
        _ plan: RoutePlan, keepingBudget: Bool, startingAlong along: Double? = nil, liveSeconds: TimeInterval? = nil
    ) {
        guard let drive else { return }
        recovery.reset(keepingBudget: keepingBudget)
        trial = nil
        detour = nil
        pullOff = nil
        startMiss = nil
        others = store.otherRoutes(for: drive.context, than: plan.savedRouteID)
        self.drive?.plan = plan
        self.drive?.zones = store.zones(for: drive.context, routeID: plan.savedRouteID)
        guide(
            drive.engine, on: plan, isNewDrive: false,
            startingAlong: along, liveSeconds: liveSeconds.flatMap { $0 > 0 ? $0 : nil }
        )
        lookForTurns(of: plan)
        wiring.wire(drive.engine, savedRouteID: plan.savedRouteID)
        recordRoute()
        findUsualTime()
        observe(continuesDrive: true)
        persistSnapshot()
    }

    private func findWayOver(
        to plan: RoutePlan, routeID: UUID, offer: NavigationStateManager.RerouteSuggestionSnapshot?,
        car: LiveRouteCheck.Car, drive: ActiveDrive
    ) {
        let engine = drive.engine
        let token = routeToken
        let cumulative = RouteGeometry.cumulativeDistances(plan.polyline)
        let total = cumulative.last ?? 0
        let along = RouteGeometry.alongDistance(of: car.coordinate, polyline: plan.polyline, cumulative: cumulative)
        let asked = effects.now()
        let current = offer?.live.map { $0.current - asked.timeIntervalSince($0.measuredAt) } ?? engine.etaSeconds
        let offered = offer?.live.map { $0.offered - asked.timeIntervalSince($0.measuredAt) }
        // The live time is for the road still ahead; the way over is timed against the whole route.
        let wholeRoute = offered.flatMap { total > along ? $0 * total / (total - along) : nil }
            ?? plan.expectedTravelTime ?? GuidanceRoute(
                polyline: plan.polyline, steps: plan.steps, expectedTravelTime: nil
            ).plan.total
        let isLive: () -> Bool = { [weak self] in
            self.map { $0.isLive(engine, token: token) && $0.mirror.switchingRouteID == routeID } ?? false
        }
        let input = OffRouteRecoveryController.Input(
            event: OffRouteEvent(
                coordinate: car.coordinate, courseDegrees: car.courseDegrees, speedMPS: car.speedMPS,
                distanceAlongRoute: along, currentStepIndex: 0
            ),
            plan: plan,
            steps: plan.steps,
            expectedTravelTime: wholeRoute,
            preferences: routePreferences(of: drive),
            zones: store.zones(for: drive.context, routeID: routeID),
            position: { [weak engine] in engine?.currentCoordinate },
            isLive: isLive,
            isOffRoute: { true },
            isAskedFor: true,
            wayBack: { nil }
        )
        mirror.beginSwitching(to: routeID)
        switchTask = Task { @MainActor [weak self, recovery, switchLookupSeconds] in
            let found = await TimeLimit.value(within: switchLookupSeconds) { await recovery.wayOver(input) }
            guard let self, self.mirror.switchingRouteID == routeID else { return }
            guard isLive() else {
                self.mirror.withdrawOffer()
                return
            }
            if let found, let seconds = found.expectedTravelTime, let along = self.joinPoint(of: found, on: engine),
               self.mirror.isStillWorth(seconds, insteadOf: current) {
                self.switchOver(
                    to: found, of: plan, saying: Self.switchLine(to: offer?.roadName),
                    startingAlong: along, liveSeconds: seconds
                )
            } else {
                self.mirror.withdrawOffer()
                engine.mention("Staying on this route.")
            }
        }
    }

    /// Where the car joins a way that begins a few seconds ahead of it, nil when it has missed it.
    private func joinPoint(of plan: RoutePlan, on engine: NavigationEngine) -> Double? {
        guard let car = carNow(on: engine), let first = plan.polyline.first else { return nil }
        if let along = LiveRouteCheck.place(of: car, on: plan.polyline) { return along }
        let meters = DriveGeometry.meters(car.coordinate, first)
        let corridor = NavigationEngine.corridorMeters(accuracy: 0)
        if meters <= car.speedMPS * OffRouteRecoveryController.leadSeconds + corridor { return 0 }
        // A way that had to begin farther ahead still counts while the car is heading for it.
        guard let course = car.courseDegrees,
              meters <= car.speedMPS * OffRouteRecoveryController.lateLeadSeconds + corridor else { return nil }
        let bearing = RouteGeometry.bearing(from: car.coordinate, to: first)
        return RouteGeometry.angularDifference(course, bearing) <= 45 ? 0 : nil
    }

    // MARK: - Reports

    /// The driver just named this camera, so it is not announced back to them.
    /// - Returns: the alert id of the saved report, nil when it could not be saved.
    @discardableResult
    func reportCamera(_ kind: CameraReportKind, at coordinate: CLLocationCoordinate2D, heading: Double?) -> String? {
        guard let alertID = effects.reportCamera(kind, coordinate, heading) else { return nil }
        drive?.engine.markCameraAlerted(alertID)
        return alertID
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

    private func stopDrive(keepsLocation: Bool = false, finishingSentence: Bool = false) {
        guard let drive else { return }
        endHush()
        wiring.cancel()
        drive.engine.onOffRoute = nil
        drive.engine.stopNavigation(finishingSentence: finishingSentence)
        mirror.stopObserving()
        if !keepsLocation { location.disableNavigationMode() }
        effects.keepScreenAwake(false)
        archive.clear()
        timeRefreshTask?.cancel()
        switchTask?.cancel()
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
        forgetArrival()
        isTripFinished = false
        parking = nil
        setQuiet(false)
        resumeLookUntil = nil
        restarts = []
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
        if let commuteID = drive.context.commuteID, let direction = drive.context.direction {
            let here = points.last?.coordinate ?? location.currentLocation?.coordinate
            store.commuteDriveEnded(CommuteDriveEnd(
                commuteID: commuteID, direction: direction, arrived: completed,
                startedAt: drive.startedAt, endedAt: points.last?.timestamp ?? effects.now(),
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
           store.offersRouteSave(
               points: points, recordID: recordID, commuteID: commuteID, direction: direction,
               detour: drive.zoneDetour, now: effects.now()
           ) {
            ended.offersRouteSave = true
            routeSaveOffer = ended
            remindedCommuteID = commuteID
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
        // While the car is moved on along the route, what is ahead of it is still known.
        if locationHealth == .lost || locationHealth == .denied, !drive.engine.isGuessingPosition {
            drive.engine.forgetRoadAhead()
        }
        switch phase {
        case .active where isAtTripStop:
            tendWait()
        case .active:
            if let resumeLookUntil, now >= resumeLookUntil { goOnAfterResume(.standing) }
            mirror.tendOffer()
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
            self.reportUnattended(await self.start(request, saysStart: true), request: request)
        }
    }

    // MARK: - Resume after a kill

    private func persistSnapshot(wasClosed: Bool = false) {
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
            lacksLiveTraffic: nextLiveCheck != nil && lacksLiveTraffic,
            avoidsTolls: drive.context.preferences?.avoidsTolls,
            avoidsHighways: drive.context.preferences?.avoidsHighways,
            underWayAt: drive.underWayAt,
            isCarConnected: isCarConnected,
            carLeftAt: carLeftAt,
            wasClosed: wasClosed,
            restarts: restarts,
            zoneDetour: drive.zoneDetour,
            zoneNote: drive.plan.zoneNote,
            lastTollMeters: drive.plan.lastTollMeters,
            isPickedRoute: drive.plan.kind == .picked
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

    private var isCarInUse: Bool {
        isCarConnected
            || carLeftAt.map { effects.now().timeIntervalSince($0) <= DriveSnapshot.carGoneSeconds } ?? false
    }

    /// The driver swiped the app away, which ends the drive, unless the car is showing it: then it can
    /// be picked up again for a while. A drive started since that swipe goes on.
    func appWasClosed(_ close: AppClose) {
        switch close {
        case .now:
            if phase == .active, !isAtTripStop, isCarInUse {
                persistSnapshot(wasClosed: true)
                activity.end(.cancelled)
            } else if phase != .idle {
                _ = end(.userEnded)
            }
        case .beforeThisLaunch:
            if let drive {
                if drive.id == resumedDriveID, !outlivesClosing { _ = end(.userEnded) }
            } else if let snapshot = archive.load(), !mayOutliveClosing(snapshot) {
                archive.clear()
            }
        }
    }

    private func mayOutliveClosing(_ snapshot: DriveSnapshot) -> Bool {
        snapshot.endedInCar && effects.now().timeIntervalSince(snapshot.lastFixAt) <= Self.closedWindow
    }

    private func isRecent(_ snapshot: DriveSnapshot) -> Bool {
        let window = snapshot.wasClosed == true ? Self.closedWindow : Self.resumeWindow
        return effects.now().timeIntervalSince(snapshot.lastFixAt) <= window
    }

    private func recentRestarts(of snapshot: DriveSnapshot) -> [Date] {
        (snapshot.restarts ?? []).filter { effects.now().timeIntervalSince($0) < Self.restartWindow }
    }

    /// iOS closed the app mid-drive, or it crashed, and it is back, maybe with the phone locked.
    /// - Returns: false when no drive goes on by itself. Opening the app can still pick one up.
    func resumeAtLaunch() -> Bool {
        guard phase == .idle, pendingStartTask == nil, let snapshot = archive.load(), isRecent(snapshot),
              snapshot.wasClosed != true, recentRestarts(of: snapshot).count < Self.maxRestarts else { return false }
        resumeInterruptedDrive()
        return phase == .active
    }

    private enum ResumedPlace {
        case moving
        case standing
        case atDoor
    }

    /// What the first good position says about a drive picked up again. Nil while it says nothing.
    private func placeOfResumedDrive(_ fix: CLLocation) -> ResumedPlace? {
        guard resumeLookUntil != nil, fix.speed >= 0, fix.horizontalAccuracy <= Self.startAccuracy else { return nil }
        if fix.speed >= NavigationEngine.courseMinimumSpeedMPS { return .moving }
        guard let door = drive?.context.destination ?? drive?.plan.polyline.last,
              DriveGeometry.meters(fix.coordinate, door) <= Self.resumeDoorMeters else { return .standing }
        return .atDoor
    }

    private func goOnAfterResume(_ place: ResumedPlace) {
        resumeLookUntil = nil
        drive?.engine.releaseVoice(sayingNextTurn: place == .moving)
    }

    private func endAtDoor(_ fix: CLLocation) {
        resumeLookUntil = nil
        recorder.append(fix)
        handleArrival(on: fix)
        if phase == .arrived { end(.arrivedAndLeft) }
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

        guard snapshot.version == DriveSnapshot.currentVersion, isRecent(snapshot),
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
        var preferences: RoutePreferences?
        if let tolls = snapshot.avoidsTolls, let highways = snapshot.avoidsHighways {
            preferences = RoutePreferences(avoidsTolls: tolls, avoidsHighways: highways)
        }
        let context = DriveContext(
            commuteID: snapshot.commuteID, direction: direction,
            tripID: tripID, leg: leg?.context.leg,
            destinationName: snapshot.destinationName,
            destination: destination ?? polyline.last, origin: nil, preferences: preferences
        )

        recorder.resume(id: snapshot.driveID)
        recovery.reset(keepingBudget: false)
        activeTripID = tripID
        resumedDriveID = snapshot.driveID
        outlivesClosing = mayOutliveClosing(snapshot)
        restarts = recentRestarts(of: snapshot) + [effects.now()]
        install(plan: plan, context: context, id: snapshot.driveID, startedAt: snapshot.startedAt)
        drive?.underWayAt = snapshot.underWayAt
        drive?.engine.holdVoice()
        resumeLookUntil = effects.now().addingTimeInterval(Self.resumeLookSeconds)
        note(snapshot.zoneDetour)
        persistSnapshot()
        if snapshot.lacksLiveTraffic == true { beginLiveCheck() }
        nameZones(on: plan, isSpoken: false)
    }
}

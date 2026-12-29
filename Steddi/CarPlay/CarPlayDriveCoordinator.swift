import Foundation
import CoreLocation
import Observation

/// What the car can show. The scene delegate drives real templates; tests record the calls.
@MainActor
protocol CarPlaySurface: AnyObject {
    func beginTrip(to name: String, destination: CLLocationCoordinate2D?, route: [CLLocationCoordinate2D])
    func setManeuvers(_ maneuvers: [CarPlayManeuver])
    func updateManeuver(id: Int, _ estimate: CarPlayEstimate)
    func updateTrip(_ estimate: CarPlayEstimate)
    func pause(_ reason: CarPlayPause)
    func resume(_ maneuvers: [CarPlayManeuver], maneuver: CarPlayEstimate, trip: CarPlayEstimate)
    func finishTrip()
    func cancelTrip()
    func showIdle()
    func present(_ alert: CarPlayAlert)
    func updateAlert(_ alert: CarPlayAlert)
    func dismissAlert()
    func showSpeedLimit(_ text: String?)
}

/// Keeps one car screen in step with the drive session. It holds no drive state of its own, so
/// connecting or leaving mid-drive changes only what is on screen.
@MainActor
final class CarPlayDriveCoordinator {

    static let arrivalSeconds = 8
    static let suggestionSeconds = 30

    private enum Stage: Equatable {
        case idle
        case guiding(UUID)
        case arrival(UUID)
    }

    private let session: DriveSession
    private let mirror: NavigationStateManager
    private weak var surface: CarPlaySurface?
    private let unit: () -> MeasurementUnit
    private let now: () -> Date
    private let sleep: (Duration) async -> Void

    private var stage: Stage = .idle
    private var isRunning = false
    private var maneuvers: [CarPlayManeuver] = []
    private var maneuverShown: (id: Int, shown: CarPlayEstimate.Shown)?
    private var tripShown: CarPlayEstimate.Shown?
    private var paused: CarPlayPause?
    private var limit: String?
    private var stops: (arrived: String, next: String?)?

    private var alert: CarPlayAlert?
    private var acknowledgedCameras: Set<String> = []
    private var continuedNotice: UUID?
    private var expiringRoute: UUID?

    private(set) var arrivalTask: Task<Void, Never>?
    private(set) var suggestionTask: Task<Void, Never>?

    init(
        session: DriveSession,
        mirror: NavigationStateManager,
        surface: CarPlaySurface,
        unit: @escaping () -> MeasurementUnit = { .current },
        now: @escaping () -> Date = { Date() },
        sleep: @escaping (Duration) async -> Void = { duration in _ = try? await Task.sleep(for: duration) }
    ) {
        self.session = session
        self.mirror = mirror
        self.surface = surface
        self.unit = unit
        self.now = now
        self.sleep = sleep
    }

    // MARK: - Connection

    func start() {
        guard !isRunning else { return }
        isRunning = true
        surface?.showIdle()
        observe()
    }

    /// The car went away. The drive carries on.
    func stop() {
        isRunning = false
        arrivalTask?.cancel()
        suggestionTask?.cancel()
        if stage != .idle { surface?.cancelTrip() }
        stage = .idle
        surface = nil
    }

    private func observe() {
        guard isRunning else { return }
        withObservationTracking {
            refresh()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observe() }
        }
    }

    func refresh() {
        guard isRunning else { return }
        refreshTrip()
        refreshAlert()
    }

    // MARK: - Commands from the car

    func endTapped() {
        end(.userEnded)
    }

    func systemCancelled() {
        end(.systemCancelled)
    }

    private func end(_ reason: DriveEndReason) {
        _ = session.end(reason)
        close(cancelled: true)
        refresh()
    }

    // MARK: - Trip

    private func refreshTrip() {
        switch session.phase {
        case .active:
            if let drive = session.drive { guide(drive) }
        case .arrived:
            if case .guiding(let id) = stage {
                showArrival(id, at: session.drive?.context.destinationName ?? "your destination")
            }
        case .betweenLegs:
            holdBetweenLegs()
        case .idle, .routing:
            guard case .guiding(let id) = stage else { return }
            if let notice = session.tripArrival, notice.tripCompleted {
                showArrival(id, at: notice.arrivedStopName)
            } else {
                close(cancelled: true)
            }
        }
    }

    private func guide(_ drive: ActiveDrive) {
        let engine = drive.engine
        if stage != .guiding(drive.id) {
            if stage != .idle { surface?.finishTrip() }
            arrivalTask?.cancel()
            resetTrip()
            stage = .guiding(drive.id)
            surface?.beginTrip(
                to: drive.context.destinationName,
                destination: drive.context.destination ?? drive.plan.destination,
                route: drive.plan.polyline
            )
        }

        let unit = self.unit()
        let limit = CarPlayGuidance.limitText(
            mph: engine.speedLimitMph, isEstimated: engine.speedLimitIsEstimated, unit: unit
        )
        if limit != self.limit {
            self.limit = limit
            surface?.showSpeedLimit(limit)
        }

        let next = CarPlayGuidance.maneuvers(from: engine.upcomingManeuvers)
        // The car needs a maneuver at all times, so an empty list keeps the last one.
        guard let target = engine.currentManeuver, !next.isEmpty else { return }
        let toTurn = max(0, target.along - (engine.navPose?.distanceAlongRoute ?? 0))
        let maneuver = CarPlayEstimate(
            meters: toTurn,
            seconds: CarPlayGuidance.secondsToManeuver(
                meters: toTurn, speedMph: engine.currentSpeedMph,
                tripMeters: engine.distanceRemainingMeters, tripSeconds: engine.etaSeconds
            ),
            unit: unit, now: now()
        )
        let trip = CarPlayEstimate(
            meters: engine.distanceRemainingMeters, seconds: engine.etaSeconds, unit: unit, now: now()
        )

        let reason = CarPlayGuidance.pause(engine: engine.guidanceState, session: session.guidance)
        if reason == nil, paused != nil {
            paused = nil
            maneuvers = next
            maneuverShown = (target.id, maneuver.shown)
            tripShown = trip.shown
            surface?.resume(next, maneuver: maneuver, trip: trip)
            return
        }
        if reason == nil || maneuvers.isEmpty {
            show(next, target: target.id, maneuver: maneuver, trip: trip)
        }
        if let reason { hold(reason) }
    }

    private func show(
        _ next: [CarPlayManeuver],
        target: Int,
        maneuver: CarPlayEstimate,
        trip: CarPlayEstimate
    ) {
        if next != maneuvers {
            maneuvers = next
            maneuverShown = nil
            surface?.setManeuvers(next)
        }
        if maneuverShown?.id != target || maneuverShown?.shown != maneuver.shown {
            maneuverShown = (target, maneuver.shown)
            surface?.updateManeuver(id: target, maneuver)
        }
        if tripShown != trip.shown {
            tripShown = trip.shown
            surface?.updateTrip(trip)
        }
    }

    private func holdBetweenLegs() {
        if let notice = session.tripArrival {
            stops = (notice.arrivedStopName, notice.nextStopName)
        }
        guard case .guiding = stage else { return }
        if session.isCalculatingRoute {
            hold(.loadingLeg(stops?.next ?? "the next stop"))
        } else {
            hold(.arrived(stops?.arrived ?? "your stop"))
        }
    }

    private func hold(_ reason: CarPlayPause) {
        guard paused != reason else { return }
        paused = reason
        surface?.pause(reason)
    }

    private func showArrival(_ id: UUID, at name: String) {
        stage = .arrival(id)
        hold(.arrived(name))
        arrivalTask?.cancel()
        arrivalTask = Task { @MainActor [weak self] in
            await self?.sleep(.seconds(Self.arrivalSeconds))
            guard let self, !Task.isCancelled, self.stage == .arrival(id) else { return }
            self.close(cancelled: false)
        }
    }

    private func close(cancelled: Bool) {
        guard stage != .idle else { return }
        arrivalTask?.cancel()
        stage = .idle
        resetTrip()
        if cancelled {
            surface?.cancelTrip()
        } else {
            surface?.finishTrip()
        }
        surface?.showIdle()
    }

    private func resetTrip() {
        maneuvers = []
        maneuverShown = nil
        tripShown = nil
        paused = nil
        stops = nil
        acknowledgedCameras = []
        if limit != nil {
            limit = nil
            surface?.showSpeedLimit(nil)
        }
    }

    // MARK: - Alerts

    /// CarPlay shows one navigation alert at a time. A stop that needs an answer comes first, then
    /// a camera, which is brief, then a faster route.
    private func wantedAlert() -> CarPlayAlert? {
        if session.awaitingNextLeg, let notice = session.tripArrival {
            return .nextLeg(
                noticeID: notice.id, arrivedAt: notice.arrivedStopName,
                next: notice.nextStopName, failed: continuedNotice == notice.id
            )
        }
        guard case .guiding = stage, session.phase == .active, let engine = session.drive?.engine else { return nil }
        if let camera = engine.approachingCamera, camera.alertClass != .iconOnly,
           !acknowledgedCameras.contains(camera.alertID) {
            return CarPlayGuidance.cameraAlert(camera, limit: limit, unit: unit())
        }
        if let suggestion = mirror.rerouteSuggestion {
            return .fasterRoute(
                routeID: suggestion.routeID, name: suggestion.routeName,
                minutes: max(1, Int(suggestion.savingsMinutes.rounded()))
            )
        }
        return nil
    }

    private func refreshAlert() {
        watchSuggestion()
        let wanted = wantedAlert()
        guard wanted != alert else { return }
        let old = alert
        alert = wanted
        if let wanted, wanted.key == old?.key {
            surface?.updateAlert(wanted)
            return
        }
        if old != nil { surface?.dismissAlert() }
        if let wanted { surface?.present(wanted) }
    }

    /// An unanswered suggestion blocks later ones, and with the phone locked nothing else clears it.
    private func watchSuggestion() {
        let routeID = mirror.rerouteSuggestion?.routeID
        guard routeID != expiringRoute else { return }
        expiringRoute = routeID
        suggestionTask?.cancel()
        suggestionTask = nil
        guard routeID != nil else { return }
        suggestionTask = Task { @MainActor [weak self] in
            await self?.sleep(.seconds(Self.suggestionSeconds))
            guard let self, !Task.isCancelled, self.mirror.rerouteSuggestion?.routeID == routeID else { return }
            self.mirror.expireRerouteSuggestion()
        }
    }

    func alertAccepted(_ answered: CarPlayAlert) {
        guard answered.key == alert?.key else { return }
        alert = nil
        switch answered {
        case .nextLeg(let noticeID, _, _, _):
            continuedNotice = noticeID
            session.continueTrip()
        case .camera(let id, _, _, _):
            acknowledgedCameras.insert(id)
        case .fasterRoute(let routeID, _, _):
            session.switchRoute(to: routeID)
            mirror.rerouteSuggestion = nil
        }
        refresh()
    }

    func alertDeclined(_ answered: CarPlayAlert) {
        guard answered.key == alert?.key else { return }
        alert = nil
        switch answered {
        case .nextLeg:
            end(.userEnded)
        case .camera(let id, _, _, _):
            acknowledgedCameras.insert(id)
        case .fasterRoute:
            mirror.dismissRerouteSuggestion()
        }
        refresh()
    }
}

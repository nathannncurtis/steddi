import Foundation
import CoreLocation
import Observation

/// What the car can show. The scene delegate drives real templates; tests record the calls.
@MainActor
protocol CarPlaySurface: AnyObject {
    func beginTrip(to name: String, destination: CLLocationCoordinate2D?, route: [CLLocationCoordinate2D])
    func holdBar()
    func setManeuvers(_ maneuvers: [CarPlayManeuver])
    func updateManeuver(id: Int, _ estimate: CarPlayEstimate)
    func updateTrip(_ estimate: CarPlayEstimate, speed: CarPlaySpeed?)
    func pause(_ reason: CarPlayPause)
    func resume(
        _ maneuvers: [CarPlayManeuver], maneuver: CarPlayEstimate, trip: CarPlayEstimate, speed: CarPlaySpeed?
    )
    func finishTrip()
    func cancelTrip()
    func showIdle()
    /// A route is being looked for, and the driver can still call it off.
    func showFinding(_ isFinding: Bool)
    func present(_ alert: CarPlayAlert)
    func updateAlert(_ alert: CarPlayAlert)
    func dismissAlert()
    func showSpeedLimit(_ text: String?)
    /// The route choice open on the phone, and its end.
    func showPhonePreview(_ open: OpenPreview)
    func closePhonePreview(_ id: UUID)
}

/// Keeps one car screen in step with the drive session. It holds no drive state of its own, so
/// connecting or leaving mid-drive changes only what is on screen.
@MainActor
final class CarPlayDriveCoordinator {

    static let arrivalSeconds = 8

    private enum Stage: Equatable {
        case idle
        case guiding(UUID)
        case arrival(UUID)
    }

    private let session: DriveSession
    private let mirror: NavigationStateManager
    private weak var surface: CarPlaySurface?
    private let locationProblem: () -> LocationProblem?
    private let unit: () -> MeasurementUnit
    private let now: () -> Date
    private let sleep: (Duration) async -> Void

    private var stage: Stage = .idle
    private var isRunning = false
    private var maneuvers: [CarPlayManeuver] = []
    private var maneuverShown: (id: Int, shown: CarPlayEstimate.Shown)?
    private var tripShown: CarPlayEstimate.Shown?
    private var speedShown: CarPlaySpeed?
    private var speedWarning = SpeedWarning()
    private var paused: CarPlayPause?
    private var limit: String?
    private var stops: (arrived: String, next: String?)?
    private var arrivedName: String?

    private var alert: CarPlayAlert?
    private var cameraPanel = CarPlayCameraPanel()
    private var acknowledgedZone: UUID?
    private var continuedNotice: UUID?
    private var phonePreview: UUID?

    private(set) var arrivalTask: Task<Void, Never>?
    private(set) var findingTask: Task<Void, Never>?
    private(set) var cameraTask: Task<Void, Never>?
    private var showsFinding = false

    init(
        session: DriveSession,
        mirror: NavigationStateManager,
        surface: CarPlaySurface,
        locationProblem: @escaping () -> LocationProblem?,
        unit: @escaping () -> MeasurementUnit = { .current },
        now: @escaping () -> Date = { Date() },
        sleep: @escaping (Duration) async -> Void = { duration in _ = try? await Task.sleep(for: duration) }
    ) {
        self.session = session
        self.mirror = mirror
        self.surface = surface
        self.locationProblem = locationProblem
        self.unit = unit
        self.now = now
        self.sleep = sleep
    }

    // MARK: - Connection

    func start() {
        guard !isRunning else { return }
        isRunning = true
        surface?.showIdle()
        if let open = session.previewForCar {
            phonePreview = open.id
            surface?.showPhonePreview(open)
        }
        observe()
    }

    /// The car went away. The drive carries on.
    func stop() {
        isRunning = false
        arrivalTask?.cancel()
        findingTask?.cancel()
        cameraTask?.cancel()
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
        refreshFinding()
        refreshTrip()
        refreshAlert()
        if let phonePreview, session.openPreview?.id != phonePreview {
            self.phonePreview = nil
            surface?.closePhonePreview(phonePreview)
        }
    }

    // MARK: - Commands from the car

    var hasArrived: Bool { session.phase == .arrived }

    func endTapped() {
        end(.userEnded)
    }

    func startCancelled() {
        session.cancelStart()
        refresh()
    }

    func phonePreviewCancelled(_ id: UUID) {
        guard session.openPreview?.id == id else { return }
        session.closePreview()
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

    /// Most routes are found at once, and the bar should not flash for those.
    private func refreshFinding() {
        let isFinding = session.phase == .routing
        guard isFinding != (findingTask != nil) else { return }
        findingTask?.cancel()
        findingTask = nil
        guard isFinding else {
            if showsFinding { surface?.showFinding(false) }
            showsFinding = false
            return
        }
        findingTask = Task { @MainActor [weak self] in
            await self?.sleep(.seconds(1))
            guard let self, !Task.isCancelled, self.isRunning, self.session.phase == .routing else { return }
            self.showsFinding = true
            self.surface?.showFinding(true)
        }
    }

    private func refreshTrip() {
        switch session.phase {
        case .active:
            if let drive = session.drive { guide(drive) }
        case .arrived:
            if case .guiding(let id) = stage {
                showArrival(id, at: session.drive?.context.destinationName ?? "your destination")
            }
            if session.isParked {
                close(cancelled: false)
            } else if case .arrival = stage, let engine = session.drive?.engine {
                keepSpeed(engine)
            }
        case .betweenLegs:
            holdBetweenLegs()
        case .idle, .routing:
            if case .arrival = stage { close(cancelled: false) } else { close(cancelled: true) }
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
            if drive.remindsVoiceIsOff, !drive.engine.isUnderWay { surface?.holdBar() }
        }

        let unit = self.unit()
        let limit = CarPlayGuidance.limitText(
            mph: engine.speedLimitMph, isEstimated: engine.speedLimitIsEstimated, unit: unit
        )
        if limit != self.limit {
            self.limit = limit
            surface?.showSpeedLimit(limit)
        }

        let next = CarPlayGuidance.maneuvers(from: engine)
        // The car needs a maneuver at all times, so an empty list keeps the last one.
        guard engine.currentManeuver != nil, let shown = next.first else { return }
        let toTurn = engine.stepDistanceRaw
        let maneuver = CarPlayEstimate(
            meters: toTurn,
            seconds: CarPlayGuidance.secondsToManeuver(
                meters: toTurn, speedMph: engine.knownSpeedMph ?? 0,
                tripMeters: engine.distanceRemainingMeters, tripSeconds: engine.etaSeconds
            ),
            unit: unit, now: now()
        )
        let trip = CarPlayEstimate(
            meters: engine.distanceRemainingMeters, seconds: engine.etaSeconds, unit: unit, now: now(),
            arrival: engine.arrivalDate
        )

        let problem = locationProblem()
        let reason = CarPlayGuidance.pause(
            engine: engine.guidanceState, session: session.guidance, locationProblem: problem, signal: engine.signal
        )
        let speed = problem == nil ? readSpeed(engine) : nil
        if reason == nil, paused != nil {
            paused = nil
            maneuvers = next
            maneuverShown = (shown.id, maneuver.shown)
            tripShown = trip.shown
            speedShown = speed
            surface?.resume(next, maneuver: maneuver, trip: trip, speed: speed)
            return
        }
        if reason == nil || maneuvers.isEmpty {
            show(next, target: shown.id, maneuver: maneuver)
        }
        // The speed keeps moving while the turn card says "Rerouting".
        if speedShown != speed || (reason == nil && tripShown != trip.shown) || tripShown == nil {
            tripShown = trip.shown
            speedShown = speed
            surface?.updateTrip(trip, speed: speed)
        }
        if let reason { hold(reason) }
    }

    private func readSpeed(_ engine: NavigationEngine) -> CarPlaySpeed {
        if let speed = engine.knownSpeedMph {
            speedWarning.update(
                speedMph: speed, limitMph: engine.speedLimitMph, isEstimated: engine.speedLimitIsEstimated,
                at: engine.navPose?.fixTimestamp ?? now()
            )
        } else {
            speedWarning = SpeedWarning()
        }
        return CarPlaySpeed(
            mph: engine.knownSpeedMph, limitMph: engine.speedLimitMph, isEstimated: engine.speedLimitIsEstimated,
            level: speedWarning.level, unit: unit(), signal: engine.signal
        )
    }

    /// The car may still be rolling when it has arrived.
    private func keepSpeed(_ engine: NavigationEngine) {
        let speed = locationProblem() == nil ? readSpeed(engine) : nil
        guard speed != speedShown else { return }
        speedShown = speed
        surface?.updateTrip(
            CarPlayEstimate(meters: 0, seconds: 0, unit: unit(), now: now()), speed: speed
        )
    }

    private func show(
        _ next: [CarPlayManeuver],
        target: Int,
        maneuver: CarPlayEstimate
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

    /// The sign leaves by itself. The card, the line and "End" stay until the car has parked.
    private func showArrival(_ id: UUID, at name: String) {
        stage = .arrival(id)
        arrivedName = name
        hold(.arrived(name))
        arrivalTask?.cancel()
        arrivalTask = Task { @MainActor [weak self] in
            await self?.sleep(.seconds(Self.arrivalSeconds))
            guard let self, !Task.isCancelled, self.stage == .arrival(id) else { return }
            self.arrivedName = nil
            self.refreshAlert()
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
        speedShown = nil
        speedWarning = SpeedWarning()
        paused = nil
        stops = nil
        arrivedName = nil
        cameraPanel = CarPlayCameraPanel()
        acknowledgedZone = nil
        if limit != nil {
            limit = nil
            surface?.showSpeedLimit(nil)
        }
    }

    // MARK: - Alerts

    /// CarPlay shows one navigation alert at a time. A stop that needs an answer comes first, then
    /// a camera and a no-go zone, which are brief, then a faster route.
    private func wantedAlert() -> CarPlayAlert? {
        if session.awaitingNextLeg, let notice = session.tripArrival {
            return .nextLeg(
                noticeID: notice.id, arrivedAt: notice.arrivedStopName,
                next: notice.nextStopName, failed: continuedNotice == notice.id
            )
        }
        if case .arrival(let id) = stage {
            return arrivedName.map {
                .arrived(driveID: id, name: $0, side: session.drive?.engine.arrivalSide ?? .none)
            }
        }
        guard case .guiding(let id) = stage, session.phase == .active, let engine = session.drive?.engine else { return nil }
        let isOver = !engine.speedLimitIsEstimated && engine.speedLimitMph.map { (engine.knownSpeedMph ?? 0) > $0 } == true
        if let camera = cameraPanel.camera(
            engine.approachingCamera.flatMap { $0.alertClass == .iconOnly ? nil : $0 },
            isOver: isOver, answered: mirror.answeredCameras.ids(on: id), now: now()
        ) {
            return CarPlayGuidance.cameraAlert(camera, limit: limit, unit: unit())
        }
        if let zone = session.zoneAhead, zone.id != acknowledgedZone {
            return .zone(id: zone.id, name: zone.name)
        }
        if let suggestion = mirror.rerouteSuggestion, mirror.switchingRouteID == nil {
            return .fasterRoute(
                routeID: suggestion.routeID, name: suggestion.routeName,
                minutes: max(1, Int(suggestion.savingsMinutes.rounded()))
            )
        }
        return nil
    }

    private func refreshAlert() {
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
        closeCameraLater()
    }

    /// Standing in a jam nothing else changes, so nothing else would take the panel down.
    private func closeCameraLater() {
        cameraTask?.cancel()
        guard case .camera? = alert else { return }
        cameraTask = Task { @MainActor [weak self] in
            await self?.sleep(.seconds(CarPlayCameraPanel.seconds))
            guard let self, !Task.isCancelled else { return }
            self.refresh()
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
            noteAnswered(id)
        case .zone(let id, _):
            acknowledgedZone = id
        case .fasterRoute(let routeID, _, _):
            session.switchRoute(to: routeID)
        case .arrived:
            arrivedName = nil
        }
        refresh()
    }

    private func noteAnswered(_ camera: String) {
        guard case .guiding(let drive) = stage else { return }
        mirror.answeredCameras.insert(camera, on: drive)
    }

    /// Closed without an answer. A stop still needs one, so it asks again; for the rest closing means no.
    func alertClosed(_ closed: CarPlayAlert) {
        guard closed.key == alert?.key else { return }
        if case .nextLeg = closed {
            alert = nil
            refresh()
        } else {
            alertDeclined(closed)
        }
    }

    func alertDeclined(_ answered: CarPlayAlert) {
        guard answered.key == alert?.key else { return }
        alert = nil
        switch answered {
        case .nextLeg:
            end(.userEnded)
        case .camera(let id, _, _, _):
            noteAnswered(id)
        case .zone(let id, _):
            acknowledgedZone = id
        case .fasterRoute:
            mirror.dismissRerouteSuggestion()
        case .arrived:
            arrivedName = nil
        }
        refresh()
    }
}

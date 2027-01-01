import Foundation
import MapKit
import CoreLocation
import Observation

/// Snapshot of the moment a deviation is confirmed. Fired once per deviation episode.
struct OffRouteEvent {
    /// Raw GPS coordinate of the confirming fix.
    let coordinate: CLLocationCoordinate2D
    /// Raw GPS course of the confirming fix, nil when the fix reports none.
    let courseDegrees: Double?
    /// Ground speed of the confirming fix in meters per second (>= 0).
    let speedMPS: Double
    /// Arc-length position on the active route at the confirming fix.
    let distanceAlongRoute: Double
    /// Index of the maneuver being approached when the deviation was confirmed.
    let currentStepIndex: Int
}

/// What guidance is doing about the car's position relative to the route.
enum GuidanceState: Equatable {
    case onRoute
    /// The car has left the route and no new route is being fetched.
    case offRoute
    /// A deviation was confirmed and reported; recovery is in flight.
    case rerouting
}

/// Turn-by-turn guidance from a polyline and its maneuvers. Each GPS fix is matched to the
/// route once; progress, the banner, prompts, ETA, arrival and off-route all read that match.
@Observable
@MainActor
final class NavigationEngine {

    // MARK: - Public State

    var isNavigating: Bool = false
    /// Index into `steps` of the maneuver being approached.
    var currentStepIndex: Int = 0
    /// Primary banner line.
    var instruction: String = ""
    var stepDistance: String = ""
    /// Meters along the route to the maneuver being approached.
    var stepDistanceRaw: Double = 0
    var etaMinutes: Int = 0
    var etaSeconds: TimeInterval = 0
    var distanceRemaining: String = ""
    var distanceRemainingMeters: Double = 0
    var arrivalTime: String = ""
    /// The moment behind `arrivalTime`, so every screen shows the same minute.
    private(set) var arrivalDate: Date?
    @ObservationIgnored private var arrivalClock = ArrivalClock()
    /// The road the car is on now.
    var roadName: String = ""
    var maneuverType: String = "arrow.up"
    var followOnInstruction: String = ""
    var followOnManeuverSymbol: String = ""
    /// The turn after the next one comes too soon to read it once the first is done.
    private(set) var followOnIsClose = false
    /// From shortly before a turn until shortly after it, when the driver looks for the turn and nothing else.
    private(set) var isNearTurn = false
    var currentSpeedMph: Double = 0
    var speedLimitMph: Double? = nil
    var speedLimitIsEstimated = false

    /// The maneuver being approached, nil when not navigating.
    private(set) var currentManeuver: Maneuver?
    /// The maneuver being approached and every one after it, in driving order.
    private(set) var upcomingManeuvers: [Maneuver] = []
    private(set) var guidanceState: GuidanceState = .onRoute
    /// True when the car is not on the route: off the corridor, driving it backward, or being rerouted.
    var isOffRoute: Bool { guidanceState != .onRoute }
    /// Standing somewhere beside the route, as at a gas stop.
    private(set) var isStandingAway = false
    /// The car drives away from the route, so the time left and the arrival are those of a way it is not on.
    var isTripTimeOld: Bool { isOffRoute && !isStandingAway }
    /// True from a reported deviation until the car is back on the route or guidance restarts.
    private(set) var isOffRouteLatched = false
    /// True when the car is driving the route's own road in the wrong direction.
    private(set) var isWrongWay = false
    /// True while fixes are too imprecise to match; the position coasts along the route.
    private(set) var isGPSWeak = false
    private(set) var signal = GPSSignal.good
    /// True while no position comes and the car is moved on along the route.
    @ObservationIgnored private(set) var isGuessingPosition = false
    /// False when the last fixes came without a speed. `currentSpeedMph` then still holds the last one.
    private(set) var isSpeedKnown = false
    /// The speed to show, nil when it is not known.
    var knownSpeedMph: Double? { isSpeedKnown && signal != .lost ? currentSpeedMph : nil }

    /// The enforcement camera currently being approached, for the overlay banner.
    var approachingCamera: SpeedCameraAlert? = nil
    /// The nearest remembered condition ahead, cleared once passed.
    private(set) var approachingRoadCondition: RoadConditionSnapshot?

    /// Position-based speed limit lookup. The `Bool` asks for a signed heading match, used when
    /// a maneuver may have reversed the direction of travel.
    @ObservationIgnored
    var speedLimitProvider: ((CLLocationCoordinate2D, Double?, Bool) -> (mph: Double, isEstimated: Bool)?)? = nil

    /// Name and limit of the road the car was matched to, for when that is not the route's.
    @ObservationIgnored var roadNameProvider: ((RoadPosition) -> String?)?
    @ObservationIgnored var roadLimitProvider: ((RoadPosition) -> (mph: Double, isEstimated: Bool)?)?
    /// Tells a car standing in a tunnel from one driving through it.
    @ObservationIgnored var motionSource: (any DriveMotionSource)?

    /// Conditions ahead of a position at a speed in m/s, nearest first. Snapshots, never model
    /// objects: it runs every fix and must survive the model being deleted mid-drive.
    @ObservationIgnored
    var roadConditionProvider: ((CLLocationCoordinate2D, Double) -> [RoadConditionSnapshot])? = nil
    @ObservationIgnored
    var onRoadConditionApproaching: ((RoadConditionSnapshot) -> Void)? = nil
    @ObservationIgnored
    private var alertedConditionIDs: Set<UUID> = []

    /// Cameras ahead of a position and bearing, nearest first.
    @ObservationIgnored
    var speedCameraProvider: ((CLLocationCoordinate2D, Double?) -> [SpeedCameraAlert])? = nil
    @ObservationIgnored
    var onSpeedCameraApproaching: ((SpeedCameraAlert) -> Void)? = nil
    /// Whether the driver has passed this camera in this direction often enough to know it.
    @ObservationIgnored
    var isFamiliarCamera: ((String, Double) -> Bool)? = nil
    @ObservationIgnored
    var onSpeedCameraPassed: ((String, Double) -> Void)? = nil
    @ObservationIgnored
    private var cameraAlarm = CameraAlarm()
    /// The car as the cameras ahead were last judged by.
    @ObservationIgnored
    private(set) var cameraCar: CameraAlarm.Car?

    /// Smoothed travel bearing. nil until the first valid bearing, and held when none is available.
    var headingDegrees: Double? = nil
    var currentCoordinate: CLLocationCoordinate2D?
    var snappedCoordinate: CLLocationCoordinate2D?
    /// The latest fix matched onto the route.
    var navPose: NavPose?
    /// Which way the road the car is drawn on runs, nil while it is drawn elsewhere.
    @ObservationIgnored private(set) var placedBearing: Double?
    var hasArrived: Bool = false
    /// Arrived because the car stood still near the destination, without reaching it.
    var hasArrivedByStopping: Bool { hasArrived && arrival.isByStopping }
    /// Which side the destination is on, from the arrival until the car stands or is past it.
    private(set) var arrivalSide = ManeuverSide.none

    var routePolylineCoordinates: [CLLocationCoordinate2D] = []

    /// The active maneuvers in transport form: each performed at its coordinate, with its lead-up distance.
    private(set) var steps: [NavStep] = []
    private(set) var totalRouteDistance: Double = 0
    private(set) var originalExpectedTravelTime: TimeInterval = 0

    /// The real destination, when it differs from the route's last point (a pin inside a lot).
    var destinationPin: CLLocationCoordinate2D?
    /// The time zone of the destination, nil until it is known.
    var destinationZone: TimeZone? {
        didSet {
            guard destinationZone != oldValue, let arrivalDate, !arrivalTime.isEmpty else { return }
            arrivalTime = ArrivalText.text(arrivalDate, there: destinationZone)
        }
    }
    /// True for a place the driver may not know by sight.
    var marksDestination = false

    /// Where the map marks the destination, nil while it is still far off.
    var destinationMark: CLLocationCoordinate2D? {
        guard marksDestination, isNavigating, let end = routePolylineCoordinates.last,
              hasArrived || distanceRemainingMeters <= Self.markMeters else { return nil }
        guard let destinationPin,
              Self.haversineDistance(from: destinationPin, to: end) <= Self.markOffLineMeters else { return end }
        return destinationPin
    }

    /// The car's screen or its speakers are connected, so a spoken arrival is heard in the car.
    @ObservationIgnored
    var isHeardInCar: () -> Bool = { false }
    /// No voice and no buzz. Guidance and the screen go on.
    @ObservationIgnored private(set) var isQuiet = false

    /// Fires once per deviation episode.
    var onOffRoute: ((OffRouteEvent) -> Void)?

    /// How much to say about each maneuver.
    @ObservationIgnored
    var guidancePolicy: GuidancePolicy = FullGuidancePolicy()

    /// Wall-clock source, used to tell a late-delivered fix from a live one and to tick the ETA between fixes.
    @ObservationIgnored
    var clock: () -> Date

    // MARK: - Tuning

    nonisolated static let savedETAInflationBound: Double = 1.4
    nonisolated static let offRouteConfirmSeconds: TimeInterval = 4
    /// A car that turned where the route does not has left it, however slowly it drives.
    nonisolated static let turnedOffConfirmSeconds: TimeInterval = 2
    nonisolated static let turnedOffDegrees = 45.0
    nonisolated static let offRouteGraceSeconds: TimeInterval = 10
    nonisolated static let restartGraceSeconds: TimeInterval = 3
    nonisolated static let movingMPS: Double = 2
    nonisolated static let coastSeconds: TimeInterval = 30
    /// With no position for this long the car is moved on at its last speed.
    nonisolated static let estimateAfterSeconds: TimeInterval = 2
    nonisolated static let standingMPS: Double = 1
    nonisolated static let standingSeconds: TimeInterval = 5
    nonisolated static let sureRoadsInARow = 2
    nonisolated static let missedLimitLookupsBeforeClear = 3
    /// The car is drawn on a matched road only when the matcher is at least this sure of it.
    nonisolated static let placementConfidence = 0.8
    /// Share of the gap to where a weak fix puts the car closed by each such fix.
    nonisolated static let weakFixPull = 0.2
    /// A fix less precise than this says nothing about where the car is.
    nonisolated static let roughAccuracyMeters = 200.0
    /// A weak fix lies clearly off the route beyond this many times its accuracy.
    nonisolated static let clearlyOffPerAccuracy = 1.5
    /// One wild fix proves nothing; this many in a row on the same side do.
    nonisolated static let weakFixesOffRoute = 3
    /// Alerts and heading stop trusting the matched position this far off the line.
    private let offRouteDistance: CLLocationDistance = 80
    private let headingSmoothingSeconds: Double = 2.3
    nonisolated static let courseMinimumSpeedMPS: Double = 2.5
    /// An arrival this long after the car last rolled, or after the signal went, is news to nobody.
    nonisolated static let arrivalNewsSeconds: TimeInterval = 45
    nonisolated static let arrivalSignalGapSeconds: TimeInterval = 60
    /// This far past the end of the line, the side named on arrival is no longer true.
    nonisolated static let arrivalSideMeters = 30.0
    nonisolated static let markMeters = 400.0
    /// A place farther than this from the end of the line is more likely a wrong address.
    nonisolated static let markOffLineMeters = 150.0
    private let timeEpsilon = 0.05

    // MARK: - Private State

    private let speech: GuidanceSpeaking
    @ObservationIgnored private var route = GuidanceRoute.empty
    @ObservationIgnored private var projector: RouteProjector?
    @ObservationIgnored private var progress = GuidanceProgress(route: .empty)
    @ObservationIgnored private var announcer = GuidanceAnnouncer()
    /// Where the car was when the announcer was last asked.
    @ObservationIgnored private var promptInput: GuidanceAnnouncer.Input?
    @ObservationIgnored private var tripETA = TripETA(plan: GuidanceRoute.empty.plan)
    @ObservationIgnored private var carriedETA: TripETA?
    @ObservationIgnored private var arrival = ArrivalDetector()
    @ObservationIgnored private var fixGate = FixGate()

    @ObservationIgnored private var isRestart = false
    /// The car has driven fast enough for its heading to be trusted, so it is no longer parked at the start.
    @ObservationIgnored private(set) var isUnderWay = false
    @ObservationIgnored private var opening = OpeningLine()
    /// Nothing is said while it is unclear what a drive picked up again should say.
    @ObservationIgnored private var isVoiceHeld = false
    @ObservationIgnored private var offRouteGrace: TimeInterval = NavigationEngine.offRouteGraceSeconds
    @ObservationIgnored private var firstFixTime: Date?
    /// When the car first moved on a good fix. Sitting parked or in a garage uses up no grace.
    @ObservationIgnored private var graceSince: Date?
    @ObservationIgnored private var lastFixTime: Date?
    @ObservationIgnored private var lastFixReceivedAt: Date?
    /// Kept across a reroute, unlike the times above, so a new route never looks like a lost signal.
    @ObservationIgnored private var lastSignalAt: Date?
    @ObservationIgnored private var lastSpeedAt: Date?
    @ObservationIgnored private var waitingSince: Date?
    /// Weak fixes in a row clearly off the route, negative on its left.
    @ObservationIgnored private var weakFixesOffSide = 0
    /// When a fix last put the car on the route. Guessing along it ends a while after that.
    @ObservationIgnored private var lastSeenOnRouteAt: Date?
    @ObservationIgnored private var etaAtLastFix: TimeInterval = 0
    @ObservationIgnored private var lastAlong: Double?
    @ObservationIgnored private var lastPreciseFix: CLLocation?
    @ObservationIgnored private var lastGood: (along: Double, speed: Double, time: Date)?
    @ObservationIgnored private var promptLead: String?
    @ObservationIgnored private var lastRolledAt: Date?
    @ObservationIgnored private var lastPreciseAt: Date?
    /// How long there was no precise position before the latest one.
    @ObservationIgnored private var signalGap: TimeInterval = 0
    /// Where the car should be by now, while no position comes.
    @ObservationIgnored private var estimate: (along: Double, time: Date)?
    @ObservationIgnored private var isReadingMotion = false
    @ObservationIgnored private var isStandingStill = false
    /// The last position was not on the route, so the car cannot be moved on along it.
    @ObservationIgnored private var isGuidanceHeld = false
    @ObservationIgnored private var standingSince: Date?
    @ObservationIgnored private var sureRoads = 0
    @ObservationIgnored private var smoothedSpeed: Double = 0
    @ObservationIgnored private var missedLimitLookups = 0
    /// Moving time spent deviating in the current episode; nil when not deviating.
    @ObservationIgnored private var offRouteSeconds: TimeInterval?
    @ObservationIgnored private var offCorridorSeconds: TimeInterval = 0
    @ObservationIgnored private var wrongWaySeconds: TimeInterval = 0
    @ObservationIgnored private var roadVerdict = RoadVerdict.undecided
    @ObservationIgnored private var leavingSeconds: TimeInterval = 0
    /// Time since the car's course left the route's, and how far off the line it was then.
    @ObservationIgnored private var turnedOff: (seconds: TimeInterval, offLine: Double)?
    @ObservationIgnored private var isOffCorridor = false
    /// A reported deviation the car has not driven back from, with or without a fetch running.
    @ObservationIgnored private var isDeviationOpen = false
    /// The open deviation was read from the roads, so only the roads can say it is over.
    @ObservationIgnored private var isRoadDeviation = false
    @ObservationIgnored private var roadDetector: RoadDeviationDetector?
    @ObservationIgnored private var isPlacedOnRoad = false
    @ObservationIgnored private var headingFollowsCourse = false
    @ObservationIgnored private var maneuversShown: Set<Int> = []
    /// Whether the turn after this one counts as close, decided once on the way to it.
    @ObservationIgnored private var closeFollowOn: (id: Int, isClose: Bool)?
    @ObservationIgnored private var lastNearTurn: Date?
    @ObservationIgnored private var rerouteNotice: (notice: RerouteNotice, since: Date, isTurnSaid: Bool)?
    @ObservationIgnored private var lostPromptKeys: Set<String> = []
    @ObservationIgnored private var hasLiveTime = false
    /// Lines about a place further on, kept until the car is there so a lost one can be said again.
    @ObservationIgnored private var linesAhead: [String: SpeechRequest] = [:]
    @ObservationIgnored private var lostLineKeys: Set<String> = []
    @ObservationIgnored private var navigationToken = UUID()
    @ObservationIgnored private var tickTask: Task<Void, Never>?

    init(speech: GuidanceSpeaking? = nil, clock: @escaping () -> Date = Date.init) {
        if let speech { self.speech = speech } else { self.speech = VoiceGuidanceService.shared }
        self.clock = clock
    }

    // MARK: - Start

    /// Start guidance on a polyline and its maneuvers.
    /// - Parameters:
    ///   - steps: maneuvers in transport form (see `NavStep`). Missing depart and arrival are added.
    ///   - preservingAlerts: true for an in-place restart mid-drive (a recovery splice or a
    ///     reroute). Alerts already given stay given, the observed pace carries over, the depart
    ///     line is not spoken and off-route detection re-arms after a short grace.
    ///   - destination: the real destination when it is not the polyline's last point.
    ///   - spans: where each stretch of the polyline came from.
    ///   - checksSavedTime: false when `expectedTravelTime` just came from Apple.
    ///   - startingAlong: where on the polyline the car is, for a route picked up partway.
    func startNavigation(
        polyline: [CLLocationCoordinate2D],
        steps: [NavStep],
        expectedTravelTime: TimeInterval? = nil,
        preservingAlerts: Bool = false,
        destination: CLLocationCoordinate2D? = nil,
        offRouteGrace: TimeInterval? = nil,
        spans: [RouteSpan]? = nil,
        checksSavedTime: Bool = true,
        startingAlong: Double? = nil
    ) {
        begin(
            polyline: polyline, steps: steps, expectedTravelTime: expectedTravelTime,
            preservingAlerts: preservingAlerts, destination: destination,
            offRouteGrace: offRouteGrace, spans: spans, checksSavedTime: checksSavedTime,
            startingAlong: startingAlong
        )
    }

    private func begin(
        polyline: [CLLocationCoordinate2D],
        steps: [NavStep],
        expectedTravelTime: TimeInterval?,
        preservingAlerts: Bool,
        destination: CLLocationCoordinate2D?,
        offRouteGrace: TimeInterval?,
        spans: [RouteSpan]?,
        checksSavedTime: Bool,
        startingAlong: Double? = nil
    ) {
        let newRoute = GuidanceRoute(polyline: polyline, steps: steps, expectedTravelTime: expectedTravelTime, spans: spans)
        route = newRoute
        self.steps = newRoute.navSteps
        isNavigating = true
        hasArrived = false
        arrivalSide = .none
        navigationToken = UUID()
        hasLiveTime = false
        if !preservingAlerts {
            alertedConditionIDs.removeAll()
            cameraAlarm = CameraAlarm()
        }
        cameraAlarm.startNewRoad()
        approachingCamera = nil
        showRoadCondition(nil)
        routePolylineCoordinates = polyline
        if let destination { destinationPin = destination }

        projector = polyline.count >= 2
            ? RouteProjector(polyline: polyline, fullRescanThreshold: offRouteDistance)
            : nil
        totalRouteDistance = newRoute.totalDistance
        originalExpectedTravelTime = newRoute.plan.total

        progress = GuidanceProgress(route: newRoute)
        announcer = GuidanceAnnouncer()
        rerouteNotice = nil
        if preservingAlerts, var kept = carriedETA ?? (firstFixTime != nil ? tripETA : nil) {
            kept.rebase(plan: newRoute.plan)
            tripETA = kept
        } else {
            tripETA = TripETA(plan: newRoute.plan)
        }
        carriedETA = nil
        arrival = ArrivalDetector()
        fixGate.reset()

        if !preservingAlerts || waitingSince == nil {
            resetSignal()
            waitingSince = clock()
        }
        isRestart = preservingAlerts
        if !preservingAlerts {
            isUnderWay = false
            opening = OpeningLine()
            isVoiceHeld = false
        }
        self.offRouteGrace = offRouteGrace ?? (preservingAlerts ? Self.restartGraceSeconds : Self.offRouteGraceSeconds)
        firstFixTime = nil
        graceSince = nil
        lastFixTime = nil
        lastFixReceivedAt = nil
        lastAlong = nil
        lastPreciseFix = nil
        lastGood = nil
        forgetEstimate()
        isGuidanceHeld = false
        isStandingAway = false
        weakFixesOffSide = 0
        lastSeenOnRouteAt = nil
        offRouteSeconds = nil
        wrongWaySeconds = 0
        leavingSeconds = 0
        offCorridorSeconds = 0
        isOffCorridor = false
        isOffRouteLatched = false
        isDeviationOpen = false
        isRoadDeviation = false
        roadDetector = nil
        leaveRoad()
        turnedOff = nil
        isWrongWay = false
        isGPSWeak = false
        headingFollowsCourse = false
        guidanceState = .onRoute
        forgetBanner()
        lostPromptKeys.removeAll()
        promptInput = nil
        let pose = navPose
        navPose = nil
        snappedCoordinate = nil
        if let startingAlong { placeCar(at: startingAlong, as: pose) }

        linesAhead = [:]
        lostLineKeys.removeAll()
        speech.onPromptLost = { [weak self] key in
            guard let self else { return }
            if self.linesAhead[key] != nil {
                self.lostLineKeys.insert(key)
            } else {
                self.promptLost(key)
            }
        }
        speech.onSpeechResumed = { [weak self] in self?.rearmLostPrompts() }
        speech.onPromptFinished = { [weak self] key in self?.announcer.finished(key: key) }
        speech.onNextTurnWanted = { [weak self] seconds in self?.announceNextTurn(unlessDueWithin: seconds) }
        speech.nextPromptDue = { [weak self] in self?.secondsUntilNextPrompt }
        speech.guidanceBegan()

        if checksSavedTime, expectedTravelTime != nil, totalRouteDistance > 0 {
            scheduleSavedETASanityCheck()
        }

        if polyline.count >= 2 {
            let routeKey = Self.tunnelRouteKey(for: polyline)
            Task { await TunnelDetectionService.shared.prefetch(for: polyline, routeKey: routeKey) }
        }

        roadName = newRoute.road(at: startingAlong ?? 0)
        missedLimitLookups = 0
        if !preservingAlerts {
            speedLimitMph = nil
            speedLimitIsEstimated = false
        }
        let along = startingAlong ?? 0
        arrivalClock = ArrivalClock()
        publishBanner()
        publishDistanceAndETA(along: along, eta: tripETA.remaining(along: along))
        startTicking()
    }

    /// The car is already partway along the new route, so nothing starts from its first meter.
    private func placeCar(at along: Double, as pose: NavPose?) {
        guard let projection = projector?.projection(atDistance: along) else { return }
        let time = pose?.fixTimestamp ?? clock()
        let speed = pose?.speedMPS ?? 0
        publishPose(
            projection, speed: speed, time: time, course: pose?.courseDegrees, accuracy: pose?.horizontalAccuracy
        )
        lastAlong = along
        lastGood = (along, speed, time)
        progress.update(route: route, along: along, speed: nil, time: time, mayAdvance: true)
    }

    /// Stable cache key for a route's tunnel geometry.
    nonisolated static func tunnelRouteKey(for polyline: [CLLocationCoordinate2D]) -> String {
        guard let first = polyline.first, let last = polyline.last else { return "empty" }
        return String(
            format: "%.5f,%.5f|%.5f,%.5f|%d",
            first.latitude, first.longitude, last.latitude, last.longitude, polyline.count
        )
    }

    /// Start guidance on an MKRoute.
    func startNavigation(route: MKRoute, preservingAlerts: Bool = false, destination: CLLocationCoordinate2D? = nil) {
        begin(
            polyline: Self.extractCoordinates(from: route.polyline),
            steps: Self.convertMKRouteToSteps(route),
            expectedTravelTime: route.expectedTravelTime,
            preservingAlerts: preservingAlerts,
            destination: destination,
            offRouteGrace: nil,
            spans: nil,
            checksSavedTime: false
        )
    }

    /// The driver just reported these; alerting them to their own report is noise.
    func markCameraAlerted(_ id: String) { cameraAlarm.mark(id, bearing: directionalFilterBearing ?? 0) }

    /// - Parameter finishingSentence: what is being said is still true, so it is read to its end.
    func stopNavigation(finishingSentence: Bool = false) {
        if isNavigating {
            speech.onPromptLost = nil
            speech.onSpeechResumed = nil
            speech.onPromptFinished = nil
            speech.onNextTurnWanted = nil
            speech.nextPromptDue = nil
        }
        speech.guidanceEnded(finishingSentence: finishingSentence)
        promptInput = nil
        tickTask?.cancel()
        tickTask = nil
        TunnelDetectionService.shared.clearRoute()
        // A reroute stops and restarts; the pace observed so far belongs to the same drive.
        carriedETA = firstFixTime != nil ? tripETA : nil
        isNavigating = false
        rerouteNotice = nil
        route = .empty
        steps = []
        currentStepIndex = 0
        currentManeuver = nil
        upcomingManeuvers = []
        instruction = ""
        stepDistance = ""
        stepDistanceRaw = 0
        etaMinutes = 0
        etaSeconds = 0
        distanceRemaining = ""
        distanceRemainingMeters = 0
        arrivalTime = ""
        arrivalDate = nil
        arrivalClock = ArrivalClock()
        roadName = ""
        maneuverType = "arrow.up"
        followOnInstruction = ""
        followOnManeuverSymbol = ""
        forgetBanner()
        currentSpeedMph = 0
        resetSignal()
        speedLimitMph = nil
        speedLimitIsEstimated = false
        approachingCamera = nil
        showRoadCondition(nil)
        headingDegrees = nil
        currentCoordinate = nil
        snappedCoordinate = nil
        navPose = nil
        hasArrived = false
        arrivalSide = .none
        marksDestination = false
        standingSince = nil
        promptLead = nil
        routePolylineCoordinates = []
        projector = nil
        totalRouteDistance = 0
        originalExpectedTravelTime = 0
        destinationPin = nil
        progress = GuidanceProgress(route: .empty)
        firstFixTime = nil
        lastFixTime = nil
        lastFixReceivedAt = nil
        lastAlong = nil
        lastPreciseFix = nil
        lastGood = nil
        forgetEstimate()
        smoothedSpeed = 0
        offRouteSeconds = nil
        wrongWaySeconds = 0
        leavingSeconds = 0
        offCorridorSeconds = 0
        isOffCorridor = false
        isOffRouteLatched = false
        isDeviationOpen = false
        isRoadDeviation = false
        roadDetector = nil
        leaveRoad()
        turnedOff = nil
        isWrongWay = false
        isGPSWeak = false
        isQuiet = false
        lastRolledAt = nil
        lastPreciseAt = nil
        signalGap = 0
        headingFollowsCourse = false
        guidanceState = .onRoute
        alertedConditionIDs.removeAll()
        cameraAlarm = CameraAlarm()
    }

    /// The drive begins away from its route with no way onto it known, so no turn of it is shown yet.
    func beginOffRoute() {
        guard isNavigating else { return }
        isDeviationOpen = true
        updateGuidanceState()
        publishBanner()
    }

    /// A new route is being looked for without a fresh report. Guidance says "Rerouting" meanwhile.
    func beginOffRouteRecovery() {
        guard isNavigating, isOffRoute else { return }
        isOffRouteLatched = true
        updateGuidanceState()
        publishBanner()
    }

    /// The reported deviation produced no new route. Guidance says "Off route" until the car is
    /// back, and the deviation is reported again if it goes on.
    func clearOffRouteRecovery() {
        guard isNavigating else { return }
        isOffRouteLatched = false
        offRouteSeconds = nil
        wrongWaySeconds = 0
        turnedOff = nil
        roadDetector?.rearm()
        updateGuidanceState()
        publishBanner()
    }

    /// Better turns for the route already being driven. Position, pace and alerts carry on.
    func replaceSteps(_ steps: [NavStep]) {
        guard isNavigating, !hasArrived else { return }
        let shown = currentManeuver.flatMap { maneuversShown.contains($0.id) ? $0.along : nil }
        let newRoute = GuidanceRoute(
            polyline: route.polyline, steps: steps, expectedTravelTime: originalExpectedTravelTime, spans: route.spans
        )
        route = newRoute
        self.steps = newRoute.navSteps
        progress = GuidanceProgress(route: newRoute)
        announcer = GuidanceAnnouncer()
        promptInput = nil
        isRestart = true
        forgetBanner()
        lostPromptKeys.removeAll()
        tripETA.rebase(plan: newRoute.plan)
        if let lastAlong {
            progress.update(route: newRoute, along: lastAlong, speed: nil, time: clock(), mayAdvance: true)
        }
        if let shown, newRoute.maneuvers.indices.contains(progress.targetIndex) {
            let target = newRoute.maneuvers[progress.targetIndex]
            if abs(target.along - shown) <= Self.sameTurnMeters { maneuversShown.insert(target.id) }
        }
        publishBanner()
    }

    /// The roads under the route, handed over again as more of them load. Where they are not known,
    /// distance and course alone decide whether the car has left it.
    func useRoads(_ track: RouteRoadTrack) {
        guard isNavigating else { return }
        if roadDetector == nil {
            roadDetector = RoadDeviationDetector(track: track)
        } else {
            roadDetector?.extend(with: track)
        }
    }

    /// What goes with the first turn of the route just started.
    func introduceRoute(with notice: RerouteNotice) {
        guard isNavigating, !isQuiet else { return }
        rerouteNotice = (notice, clock(), false)
    }

    /// Say that a new route is being found. It waits its turn behind a maneuver prompt, and the
    /// new route's first maneuver is announced after it, from the next fix.
    func announceRerouting(_ text: String = "Rerouting") {
        guard !isQuiet else { return }
        speech.announce(SpeechRequest(priority: .rerouteStatus, body: text))
    }

    /// Something worth knowing that never cuts off a turn, and goes unsaid if it has to wait long.
    func mention(_ text: String) {
        guard !isQuiet else { return }
        speech.announce(SpeechRequest(priority: .roadAlert, body: text))
    }

    /// Said once, before the next maneuver prompt.
    func leadNextPrompt(with words: String) {
        promptLead = words
    }

    /// Says once, led by the distance to it, that something on the route is coming up. It waits behind
    /// every turn, and is said again only if it was lost.
    func announceAhead(_ body: String, at along: Double, key: String) {
        guard !isQuiet else { return }
        let request = SpeechRequest(
            priority: .roadAlert, body: body, distanceToAlong: along, validUntilAlong: along, key: key
        )
        linesAhead[key] = request
        speech.announce(request)
    }

    private func repeatLostLines(along: Double) {
        linesAhead = linesAhead.filter { $0.value.validUntilAlong ?? 0 > along }
        for key in lostLineKeys {
            lostLineKeys.remove(key)
            if let request = linesAhead[key] { speech.announce(request) }
        }
    }

    /// A live change smaller than this leaves the arrival time alone.
    nonisolated static let liveTimeChangeSeconds: TimeInterval = 60

    /// The live time left from the current position replaces the plan's. False when there is no
    /// position on the route to apply it to.
    @discardableResult
    func refreshRemainingTravelTime(_ seconds: TimeInterval) -> Bool {
        guard isNavigating, seconds > 0, let along = lastAlong else { return false }
        let driven = route.plan.seconds(at: along)
        let total = route.plan.total
        guard total > driven, driven >= 0 else { return false }
        hasLiveTime = true
        guard abs(seconds - etaSeconds) >= Self.liveTimeChangeSeconds else { return true }
        // Scale so the part still ahead takes `seconds`.
        let scale = seconds / (total - driven)
        tripETA = TripETA(plan: route.plan.rescaled(total: total * scale))
        originalExpectedTravelTime = total * scale
        arrivalClock = ArrivalClock()
        publishDistanceAndETA(along: along, eta: tripETA.remaining(along: along))
        return true
    }

    // MARK: - Signal

    func secondsWithoutFix(now: Date) -> TimeInterval {
        (lastSignalAt ?? waitingSince).map { now.timeIntervalSince($0) } ?? 0
    }

    /// Runs on every fix and every second between them.
    func updateSignal(now: Date? = nil) {
        guard isNavigating else { return }
        let silence = secondsWithoutFix(now: now ?? clock())
        let next: GPSSignal = hasArrived ? .good : .evaluate(
            secondsWithoutFix: silence, hasFix: lastSignalAt != nil,
            wasMoving: currentSpeedMph >= GPSSignal.movingSpeedMPS * 2.23694, isWeak: isGPSWeak
        )
        if signal != next { signal = next }

        var isKnown = false
        if let lastSpeedAt, let lastSignalAt {
            isKnown = lastSignalAt.timeIntervalSince(lastSpeedAt) <= GPSSignal.speedHoldSeconds
                && !(hasArrived && silence > GPSSignal.speedHoldSeconds)
        }
        if isSpeedKnown != isKnown { isSpeedKnown = isKnown }
    }

    private func resetSignal() {
        signal = .good
        isSpeedKnown = false
        lastSignalAt = nil
        lastSpeedAt = nil
        waitingSince = nil
    }

    /// Keep the ETA honest between fixes: time passes even when no fix arrives.
    func tick(now: Date? = nil) {
        updateSignal(now: now)
        repeatOpeningIfDue(now: now ?? clock())
        guard isNavigating, !hasArrived, let received = lastFixReceivedAt else { return }
        let time = now ?? clock()
        let gap = time.timeIntervalSince(received)
        guard gap > 1.5 else { return }
        if isStandingAway {
            holdMinutes(at: time)
        } else {
            etaSeconds = max(0, etaAtLastFix - gap)
            showMinutesLeft(now: time)
        }
        if gap >= Self.estimateAfterSeconds { isGuessingPosition = moveOn(at: time) }
    }

    /// Without positions the car goes on along the route at its last speed: through a tunnel the map knows up to
    /// its far end, elsewhere for a while, and never past a turn.
    /// - Returns: false when nothing says where the car is by now.
    private func moveOn(at time: Date) -> Bool {
        guard guidanceState == .onRoute, !isGuidanceHeld, let last = lastGood,
              last.speed >= NavPoseInterpolator.stationarySpeedMPS else { return false }
        let from = estimate ?? (along: last.along, time: last.time)
        let end = roadDetector?.track.tunnelEnd(at: from.along)
        // The map itself runs on for the last few seconds.
        let limit = Self.coastSeconds - NavPoseInterpolator.predictionHorizon
        guard end != nil || time.timeIntervalSince(lastSeenOnRouteAt ?? last.time) <= limit else { return false }
        readMotion()

        let wanted = from.along + (isStandingStill ? 0 : last.speed * max(0, time.timeIntervalSince(from.time)))
        let turn = upcomingManeuvers.first { $0.kind != .continueOn }?.along ?? totalRouteDistance
        let along = min(wanted, max(from.along, min(end ?? .infinity, turn)))
        estimate = (along, time)
        guard let projection = projector?.projection(atDistance: along) else { return false }
        publishPose(
            projection, speed: isStandingStill || along < wanted ? 0 : last.speed, time: time, course: nil,
            accuracy: navPose?.horizontalAccuracy
        )
        navPose?.isEstimated = true
        currentCoordinate = projection.snappedCoordinate
        leaveRoad()
        updateHeading(course: nil, speedMPS: last.speed, dt: 1)
        updateSpeedLimit(at: projection.snappedCoordinate)
        checkRoadConditionProximity(speedMPS: last.speed)
        checkSpeedCameraProximity()
        progress.update(route: route, along: along, speed: last.speed, time: time, mayAdvance: false)
        roadName = route.road(at: along)
        announce(along: along, mayCallNow: false)
        publishBanner()
        publishDistance(along: along)
        return true
    }

    private func readMotion() {
        guard !isReadingMotion, let motionSource else { return }
        isReadingMotion = true
        motionSource.start { [weak self] in
            guard let self, self.isReadingMotion else { return }
            self.isStandingStill = $0.isStopped
        }
    }

    private func forgetEstimate() {
        estimate = nil
        isGuessingPosition = false
        isStandingStill = false
        guard isReadingMotion else { return }
        isReadingMotion = false
        motionSource?.stop()
    }

    /// Standing beside the route takes no time off the trip, so the arrival moves later.
    private func holdMinutes(at now: Date) {
        etaSeconds = etaAtLastFix
        arrivalClock = ArrivalClock()
        arrivalDate = arrivalClock.update(now.addingTimeInterval(etaAtLastFix), now: now)
        arrivalTime = Self.formatArrivalTime(etaAtLastFix, now: now, there: destinationZone)
        showMinutesLeft(now: now)
    }

    func setQuiet(_ quiet: Bool, lettingSpeechEnd: Bool = false) {
        guard isNavigating, quiet != isQuiet else { return }
        isQuiet = quiet
        promptInput = nil
        if quiet {
            if !lettingSpeechEnd { speech.stop() }
        } else {
            announcer = GuidanceAnnouncer()
            isRestart = true
        }
    }

    /// The car is parked at the destination, though it never came as close as an arrival asks for.
    func arriveQuietly() {
        setQuiet(true)
        if isNavigating, !hasArrived { settleArrival() }
    }

    /// The car stands at the door, whichever way it came.
    func arriveHere() {
        guard isNavigating, !hasArrived else { return }
        settleArrival()
    }

    /// The car drove on after all. Everything still ahead is shown and spoken again.
    func resumeAfterArrival() {
        setQuiet(false)
        guard isNavigating, hasArrived else { return }
        hasArrived = false
        arrivalSide = .none
        arrival = ArrivalDetector()
        if let along = lastAlong {
            publishDistanceAndETA(along: along, eta: tripETA.remaining(along: along))
        }
        publishBanner()
    }

    private func startTicking() {
        tickTask?.cancel()
        tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.isNavigating else { return }
                self.tick()
            }
        }
    }

    // MARK: - Location Updates

    /// - Parameter road: what the road matcher said about this fix.
    func updateLocation(_ location: CLLocation, road: RoadReading = .unavailable) {
        guard isNavigating else { return }

        let now = clock()
        let verdict = fixGate.evaluate(location, receivedAt: now)
        if case .rejected = verdict { return }

        let fixTime = location.timestamp
        let dt = lastFixTime.map { max(0, fixTime.timeIntervalSince($0)) } ?? 0
        if let lastFixTime, fixTime < lastFixTime { moveTimes(by: fixTime.timeIntervalSince(lastFixTime)) }
        if firstFixTime == nil { firstFixTime = fixTime }
        lastFixTime = fixTime
        lastFixReceivedAt = now

        let speed: Double? = location.speed >= 0 ? location.speed : nil
        let speedMPS = speed ?? 0
        if let speed {
            currentSpeedMph = speed * 2.23694
            lastSpeedAt = now
        }
        if speedMPS >= Self.courseMinimumSpeedMPS { lastRolledAt = fixTime }
        if graceSince == nil, isRestart || (verdict == .good && (speed.map { $0 >= Self.movingMPS } ?? true)) {
            graceSince = fixTime
        }
        isGPSWeak = verdict == .weak
        if verdict == .good {
            weakFixesOffSide = 0
            forgetEstimate()
        }
        lastSignalAt = now
        updateSignal(now: now)

        if verdict == .weak {
            coast(on: location, road: road, dt: dt)
            return
        }
        signalGap = lastPreciseAt.map { fixTime.timeIntervalSince($0) } ?? 0
        lastPreciseAt = fixTime

        LastKnownLocation.update(location.coordinate)
        currentCoordinate = location.coordinate
        if let speed {
            let clamped = min(speed, 60)
            let weight = dt > 0 ? 1 - exp(-min(dt, 10) / 4) : 1
            smoothedSpeed += (clamped - smoothedSpeed) * weight
        }
        let course: Double? = location.course >= 0 && location.courseAccuracy >= 0 ? location.course : nil
        let movement = speed ?? lastPreciseFix.flatMap { Self.speed(from: $0, to: location) }
        lastPreciseFix = location
        if !isUnderWay, let movement, movement >= Self.courseMinimumSpeedMPS {
            isUnderWay = true
            opening.droveOff(at: now)
        }

        let projection = projector?.project(
            location.coordinate, course: course, speed: speedMPS,
            timestamp: fixTime, accuracy: location.horizontalAccuracy
        )
        if let projection {
            publishPose(projection, speed: speedMPS, time: fixTime, course: course, accuracy: location.horizontalAccuracy)
            if course != nil { navPose?.courseAccuracyDegrees = location.courseAccuracy }
        } else {
            snappedCoordinate = location.coordinate
            navPose = nil
        }

        var holdGuidance = false
        if let projection, !hasArrived {
            holdGuidance = evaluateRouteState(
                projection, location: location, road: road, speed: speed, movement: movement, course: course,
                time: fixTime, dt: dt
            )
        }
        isGuidanceHeld = holdGuidance || isOffRoute
        noteStanding(speed: speed, at: fixTime)
        if isGuidanceHeld, let spot = placement(on: road, of: location) {
            place(on: spot)
        } else {
            leaveRoad()
        }

        updateHeading(course: course, speedMPS: speedMPS, dt: dt)
        if isOffRoute {
            showRoadDriven(road)
        } else {
            sureRoads = 0
            updateSpeedLimit(at: location.coordinate)
        }

        // Alerts probe the matched position, which means nothing once the car has left the route.
        let offCorridor = isDeviationOpen
            || (projection.map { $0.perpendicularDistance > offRouteDistance } ?? false)
        if offCorridor {
            approachingCamera = nil
            showRoadCondition(nil)
        } else {
            checkRoadConditionProximity(speedMPS: speedMPS)
            checkSpeedCameraProximity()
        }

        if let projection, hasArrived { tendArrivalSide(location, projection: projection) }
        guard let projection, !hasArrived else { return }
        let along = projection.distanceAlongRoute

        if checkArrival(location: location, projection: projection, speed: movement, time: fixTime) {
            return
        }

        if holdGuidance {
            // The matched position is not where the car is: hold the maneuver and let time run.
            if isStandingAway {
                holdMinutes(at: clock())
            } else {
                etaAtLastFix = max(0, etaAtLastFix - dt)
                etaSeconds = etaAtLastFix
                showMinutesLeft(now: clock())
            }
            publishBanner()
            settleRerouteNotice(isOffLine: true)
            return
        }

        lastGood = (along, speedMPS, fixTime)
        lastSeenOnRouteAt = fixTime
        lastAlong = along

        // A whole-route rescan that leapt ahead waits for the next fix to confirm it.
        if !projection.isJump {
            progress.update(route: route, along: along, speed: speed, time: fixTime, mayAdvance: true)
        }
        roadName = route.road(at: along)
        announce(along: along)
        publishBanner()
        publishDistanceAndETA(along: along, eta: tripETA.update(along: along, speed: speedMPS, time: fixTime))
    }

    /// The phone's clock was set back.
    private func moveTimes(by seconds: TimeInterval) {
        graceSince = graceSince?.addingTimeInterval(seconds)
        standingSince = standingSince?.addingTimeInterval(seconds)
        lastNearTurn = lastNearTurn?.addingTimeInterval(seconds)
    }

    private func noteStanding(speed: Double?, at time: Date) {
        if let speed { standingSince = speed < Self.standingMPS ? standingSince ?? time : nil }
        let isStanding = standingSince.map { time.timeIntervalSince($0) >= Self.standingSeconds - timeEpsilon } ?? false
        let next = isGuidanceHeld && isStanding
        if isStandingAway != next { isStandingAway = next }
    }

    /// Off the route the street and its limit are those of the road the car was matched to, or none.
    private func showRoadDriven(_ road: RoadReading) {
        missedLimitLookups = 0
        var position: RoadPosition?
        if case .road(let found, _) = road, found.confidence >= Self.placementConfidence {
            sureRoads += 1
            if sureRoads >= Self.sureRoadsInARow { position = found }
        } else {
            sureRoads = 0
        }
        let limit = position.flatMap { roadLimitProvider?($0) }
        roadName = position.flatMap { roadNameProvider?($0) } ?? ""
        speedLimitMph = limit?.mph
        speedLimitIsEstimated = limit?.isEstimated ?? false
    }

    private func publishPose(_ projection: RouteProjection, speed: Double, time: Date, course: Double?, accuracy: Double?) {
        snappedCoordinate = projection.snappedCoordinate
        navPose = NavPose(
            snappedCoordinate: projection.snappedCoordinate,
            segmentIndex: projection.segmentIndex,
            t: projection.t,
            distanceAlongRoute: projection.distanceAlongRoute,
            segmentBearingDegrees: projector?.bearing(atDistance: projection.distanceAlongRoute),
            speedMPS: speed,
            fixTimestamp: time,
            courseDegrees: course,
            horizontalAccuracy: accuracy
        )
    }

    /// The matched road position to draw the car at, or nil when its own fix is the better guess.
    private func placement(on road: RoadReading, of location: CLLocation) -> RoadPosition? {
        guard case .road(let position, _) = road, position.confidence >= Self.placementConfidence,
              position.distanceMeters <= min(80, max(20, 1.5 * location.horizontalAccuracy)),
              roadVerdict != .setAside || guidanceState != .onRoute else { return nil }
        guard location.speed >= Self.courseMinimumSpeedMPS, location.course >= 0 else {
            return isPlacedOnRoad ? position : nil
        }
        return RouteGeometry.angularDifference(location.course, position.bearing) <= 45 ? position : nil
    }

    private func place(on spot: RoadPosition) {
        currentCoordinate = spot.coordinate
        placedBearing = spot.bearing
        isPlacedOnRoad = true
    }

    private func leaveRoad() {
        placedBearing = nil
        isPlacedOnRoad = false
    }

    /// A fix too imprecise to match on its own still moves the car. On the route it is carried
    /// along the line at its speed; off it, along its course. Either is drawn a little toward the
    /// matched road, or toward the fix itself, so the guess cannot run away from the car.
    private func coast(on location: CLLocation, road: RoadReading, dt: Double) {
        guard !hasArrived else { return }
        noteStanding(speed: Self.reportedSpeed(of: location), at: location.timestamp)
        if isStandingAway {
            holdMinutes(at: clock())
        } else {
            etaAtLastFix = max(0, etaAtLastFix - dt)
            etaSeconds = etaAtLastFix
            showMinutesLeft(now: clock())
        }
        if guidanceState == .onRoute {
            coastAlongRoute(on: location, road: road)
        } else {
            coastOffRoute(on: location, road: road, dt: dt)
            showRoadDriven(road)
        }
        updateHeading(
            course: location.course >= 0 && location.courseAccuracy >= 0 ? location.course : nil,
            speedMPS: max(0, location.speed), dt: dt
        )
    }

    private func coastAlongRoute(on location: CLLocation, road: RoadReading) {
        let time = location.timestamp
        let reportedSpeed = Self.reportedSpeed(of: location)
        let isMoving = reportedSpeed.map { $0 >= Self.courseMinimumSpeedMPS } ?? false
        if lastGood == nil, isMoving, let reportedSpeed,
           let start = roughPosition(of: location, road: road, near: 0, expected: 0) {
            lastGood = (start, reportedSpeed, time)
        }
        guard let last = lastGood else { return }
        let elapsed = max(0, time.timeIntervalSince(last.time))
        let from = estimate ?? (along: last.along, time: last.time)
        // Away from the line, or after a long gap, the last speed no longer says how far the car came.
        let isGuessOld = isGuidanceHeld
            || time.timeIntervalSince(lastSeenOnRouteAt ?? last.time) > Self.coastSeconds
        var expected = isGuidanceHeld
            ? last.along : from.along + last.speed * max(0, time.timeIntervalSince(from.time))
        let tunnelEnd = roadDetector?.track.tunnelEnd(at: from.along)
        let seen = roughPosition(of: location, road: road, near: last.along, expected: expected)
        if seen != nil { lastSeenOnRouteAt = time }
        if hasLeftRoute(location, isSeen: seen != nil, expected: expected) {
            currentCoordinate = location.coordinate
            isGuidanceHeld = true
            report(
                location, course: location.course >= 0 ? location.course : nil, speed: reportedSpeed ?? last.speed,
                along: last.along, isWrongWay: false
            )
            publishBanner()
            return
        }
        if isGuidanceHeld {
            guard seen != nil, isMoving else { return }
            isGuidanceHeld = false
        }
        if seen == nil, let tunnelEnd { expected = min(expected, max(from.along, tunnelEnd)) }
        let guessing = lastSeenOnRouteAt.map { time.timeIntervalSince($0) } ?? 0
        let mayGuess = guessing <= Self.coastSeconds || tunnelEnd != nil
        var here = expected
        if seen != nil || (reportedSpeed != nil && mayGuess) {
            let gap = (seen ?? expected) - expected
            let isScatter = reportedSpeed != nil && !isMoving && abs(gap) <= location.horizontalAccuracy
            let along = expected + gap * (isGuessOld ? 1 : isScatter ? 0 : Self.weakFixPull)
            let farthest = isGuessOld && seen != nil ? .infinity : last.along + 2 * last.speed * elapsed + 10
            here = min(max(last.along, along), farthest)
            lastGood = (here, reportedSpeed ?? last.speed, time)
            estimate = nil
        }
        guard let last = lastGood, mayGuess, let projection = projector?.projection(atDistance: here) else {
            forgetRoadAhead()
            return
        }
        publishPose(projection, speed: last.speed, time: time, course: nil, accuracy: location.horizontalAccuracy)
        currentCoordinate = projection.snappedCoordinate
        leaveRoad()
        updateSpeedLimit(at: projection.snappedCoordinate)
        checkRoadConditionProximity(speedMPS: last.speed)
        checkSpeedCameraProximity()
        let along = projection.distanceAlongRoute
        lastAlong = along
        if seen != nil, let target = currentManeuver {
            progress.update(
                route: route, along: along, speed: last.speed, time: time,
                mayAdvance: along >= target.along + location.horizontalAccuracy
            )
            roadName = route.road(at: along)
            announce(along: along)
            publishBanner()
        } else if tunnelEnd != nil {
            progress.update(route: route, along: along, speed: last.speed, time: time, mayAdvance: false)
            announce(along: along, mayCallNow: false)
            publishBanner()
        } else {
            stepDistanceRaw = max(0, (currentManeuver?.along ?? along) - along)
            stepDistance = MeasurementUnit.current.formatManeuverDistance(meters: stepDistanceRaw)
        }
        publishDistanceAndETA(along: along, eta: tripETA.remaining(along: along))
    }

    /// Among tall buildings every fix may be weak, and together they still show that the car turned off.
    private func hasLeftRoute(_ location: CLLocation, isSeen: Bool, expected: Double) -> Bool {
        let accuracy = location.horizontalAccuracy
        let along = min(max(0, expected), totalRouteDistance)
        let inGrace = graceSince.map {
            location.timestamp.timeIntervalSince($0) < offRouteGrace - timeEpsilon
        } ?? true
        guard !isSeen, !inGrace, accuracy <= Self.roughAccuracyMeters, !isNearDestination(location.coordinate),
              roadDetector?.track.isInTunnel(at: along) != true,
              RouteGeometry.distance(from: location.coordinate, toPolyline: route.polyline)
                > Self.clearlyOffPerAccuracy * accuracy,
              let here = projector?.projection(atDistance: along)?.snappedCoordinate,
              let bearing = projector?.bearing(atDistance: along) else {
            weakFixesOffSide = 0
            return false
        }
        // Standing still off the line is parking or scatter, as with good fixes.
        if let speed = Self.reportedSpeed(of: location), speed < 2 { return false }
        let side = sin((RouteGeometry.bearing(from: here, to: location.coordinate) - bearing) * .pi / 180) < 0 ? -1 : 1
        weakFixesOffSide = weakFixesOffSide.signum() == side ? weakFixesOffSide + side : side
        return abs(weakFixesOffSide) >= Self.weakFixesOffRoute
    }

    private func coastOffRoute(on location: CLLocation, road: RoadReading, dt: Double) {
        guard let shown = currentCoordinate else { return }
        let speed = Self.reportedSpeed(of: location) ?? 0
        let reach = speed * dt + 60
        var next = shown
        if let spot = placement(on: road, of: location),
           RouteGeometry.haversineDistance(from: shown, to: spot.coordinate) <= reach {
            next = spot.coordinate
            placedBearing = spot.bearing
            isPlacedOnRoad = true
        } else {
            leaveRoad()
            if speed >= Self.courseMinimumSpeedMPS, location.course >= 0 {
                next = RouteGeometry.offsetCoordinate(
                    shown, distanceMeters: speed * min(dt, 10), bearingDegrees: location.course
                )
            }
            if location.horizontalAccuracy <= Self.roughAccuracyMeters {
                next = RouteGeometry.interpolate(from: next, to: location.coordinate, t: Self.weakFixPull)
            }
        }
        guard let projection = projector?.project(
            next, course: nil, speed: speed, timestamp: location.timestamp, accuracy: location.horizontalAccuracy
        ) else { return }
        currentCoordinate = next
        publishPose(
            projection, speed: speed, time: location.timestamp,
            course: location.course >= 0 ? location.course : nil, accuracy: location.horizontalAccuracy
        )
    }

    /// Ground speed between two positions. Nil when they are too far apart in time, or when the
    /// step between them could be scatter.
    nonisolated static func speed(from last: CLLocation, to fix: CLLocation) -> Double? {
        let seconds = fix.timestamp.timeIntervalSince(last.timestamp)
        guard seconds > 0.2, seconds <= 10 else { return nil }
        let meters = fix.distance(from: last)
        let speed = meters / seconds
        let isCertain = speed < ArrivalDetector.stoppedSpeed || meters > max(fix.horizontalAccuracy, last.horizontalAccuracy)
        return isCertain ? speed : nil
    }

    private static func reportedSpeed(of location: CLLocation) -> Double? {
        location.speed >= 0 && location.speedAccuracy >= 0 ? min(location.speed, 60) : nil
    }

    /// How far along the route a weak fix puts the car: by the matched road when that is sure and
    /// on the route, else by the fix itself when the route lies within its accuracy.
    private func roughPosition(
        of location: CLLocation, road: RoadReading, near along: Double, expected: Double
    ) -> Double? {
        func onLine(_ point: CLLocationCoordinate2D, within meters: Double) -> Double? {
            RouteGeometry.alongDistance(
                of: point, polyline: route.polyline, cumulative: route.cumulative,
                notBefore: max(0, along - 100), expected: expected
            ).flatMap { $0.perpendicular <= meters ? $0.along : nil }
        }
        if case .road(let position, _) = road, position.confidence >= Self.placementConfidence,
           let track = roadDetector?.track, track.place(of: position, near: along) == .onRoute,
           let matched = onLine(position.coordinate, within: 40) {
            return matched
        }
        guard location.horizontalAccuracy <= Self.roughAccuracyMeters else { return nil }
        return onLine(location.coordinate, within: location.horizontalAccuracy)
    }

    // MARK: - Route State

    /// How far back along the route a course may still belong to, since it lags the car.
    nonisolated static func courseLagMeters(speed: Double) -> Double {
        max(15, 2 * speed)
    }

    /// Whether the car runs a way the route does not, clear of the line.
    private func hasTurnedOff(_ projection: RouteProjection, accuracy: Double, speed: Double, course: Double?) -> Bool {
        guard let course, let projector, speed > Self.courseMinimumSpeedMPS,
              projection.perpendicularDistance > max(8, accuracy) else { return false }
        let along = projection.distanceAlongRoute
        return RouteGeometry.angleOffRoute(
            course: course, from: along - Self.courseLagMeters(speed: speed), to: along + 15,
            polyline: projector.polyline, cumulative: projector.cumulativeDistances
        ) > Self.turnedOffDegrees
    }

    /// False while the matched road is not the one the car is on, so the roads have yet to say.
    private func matchKeepsUp(_ road: RoadReading, course: Double?) -> Bool {
        switch road {
        case .unavailable: return true
        case .noRoad: return false
        case .road(let position, _):
            return course.map { RouteGeometry.angularDifference($0, position.bearing) <= 45 } ?? false
        }
    }

    /// Width of the corridor a fix must stay inside, from how precise the fix is.
    nonisolated static func corridorMeters(accuracy: Double) -> Double {
        min(max(2.5 * accuracy, 40), 80)
    }

    /// The distance rule for "off the route": farther from the line than the corridor for this fix's accuracy.
    nonisolated static func isOutsideCorridor(offLineMeters: Double, accuracy: Double) -> Bool {
        offLineMeters > corridorMeters(accuracy: accuracy)
    }

    /// Tracks whether the car is on the route and reports a confirmed deviation once.
    /// - Returns: true when guidance must hold because the matched position is not where the car is.
    private func evaluateRouteState(
        _ projection: RouteProjection,
        location: CLLocation,
        road: RoadReading,
        speed: Double?,
        movement: Double?,
        course: Double?,
        time: Date,
        dt: Double
    ) -> Bool {
        let offLine = projection.perpendicularDistance
        // A short look-ahead: across a U-turn the usual one points back the way the car came.
        let routeBearing = projector?.bearing(atDistance: projection.distanceAlongRoute, lookAheadMeters: 10)
        var courseDelta: Double?
        if let course, let routeBearing { courseDelta = RouteGeometry.angularDifference(course, routeBearing) }
        let v = speed ?? 0
        let previousAlong = lastAlong

        let outside = Self.isOutsideCorridor(offLineMeters: offLine, accuracy: location.horizontalAccuracy)
        // Steadily driving away from the line is a deviation well before the corridor edge.
        let diverging = offLine > max(20, 2 * location.horizontalAccuracy) && v > 5 && (courseDelta ?? 0) > 12
        let backward = !outside && v > 4 && (courseDelta ?? 0) > 120
            && (previousAlong.map { projection.distanceAlongRoute <= $0 + 1 } ?? true)
        let inGrace = graceSince.map { time.timeIntervalSince($0) < offRouteGrace - timeEpsilon } ?? true
        let nearDestination = isNearDestination(location.coordinate) && v < 8
        roadVerdict = roadDetector?.update(
            RoadFix(
                coordinate: location.coordinate, accuracy: location.horizontalAccuracy,
                timestamp: time, speed: speed, course: course
            ),
            reading: road, along: projection.distanceAlongRoute, offLine: offLine,
            mayReport: !inGrace && !nearDestination
        ) ?? .undecided
        let roadsKeepUp = matchKeepsUp(road, course: course)
        let isTurnedOff = !nearDestination && roadVerdict != .setAside && !(roadVerdict == .onRoute && roadsKeepUp)
            && hasTurnedOff(projection, accuracy: location.horizontalAccuracy, speed: v, course: course)
        if !isTurnedOff {
            turnedOff = nil
        } else if let since = turnedOff {
            turnedOff = (seconds: since.seconds + dt, offLine: since.offLine)
        } else {
            turnedOff = (seconds: 0, offLine: offLine)
        }
        let roadsClearCar = roadVerdict == .onRoute || roadVerdict == .setAside
        offCorridorSeconds = outside ? offCorridorSeconds + dt : 0
        // Starting from a driveway or parking near the end is not "off route".
        isOffCorridor = outside && !roadsClearCar && !inGrace && !nearDestination
            && offCorridorSeconds >= 2 - timeEpsilon

        // The map turns with the car, not the route, as soon as the car is clearly leaving it.
        let leaving = offLine > max(15, 1.5 * location.horizontalAccuracy) && (courseDelta ?? 0) > 25
        leavingSeconds = leaving ? leavingSeconds + dt : 0
        wrongWaySeconds = backward ? wrongWaySeconds + dt : 0
        headingFollowsCourse = isTurnedOff || offLine > 40 || leavingSeconds >= 2 - timeEpsilon
            || wrongWaySeconds >= 2 - timeEpsilon || isWrongWay

        var deviating = (outside || diverging || backward || isTurnedOff) && !nearDestination
        var roadDeviation: RoadDeviation?
        switch roadVerdict {
        case .onRoute, .setAside:
            deviating = false
        case .offRoute(let kind) where !nearDestination:
            deviating = true
            roadDeviation = kind
        case .offRoute, .undecided:
            break
        }

        let isBack: Bool
        if isRoadDeviation, road != .unavailable {
            isBack = roadVerdict == .onRoute
        } else {
            isBack = !deviating && (roadDetector == nil || road == .unavailable || roadVerdict != .undecided)
        }
        if isBack {
            isDeviationOpen = false
            isRoadDeviation = false
            isWrongWay = false
        }

        if let roadDeviation, !isOffRouteLatched, !inGrace {
            isRoadDeviation = true
            report(
                location, course: course, speed: v, along: projection.distanceAlongRoute,
                isWrongWay: roadDeviation == .wrongWay
            )
        } else if isOffRouteLatched {
            if isBack {
                isOffRouteLatched = false
                offRouteSeconds = nil
            }
        } else if !deviating || inGrace {
            offRouteSeconds = nil
        } else if let movement, movement >= Self.movingMPS {
            // Standing still off the line is parking, not a deviation: the count neither grows nor resets.
            let elapsed = offRouteSeconds.map { $0 + dt } ?? 0
            offRouteSeconds = elapsed
            let hasLeft = turnedOff.map {
                $0.seconds >= Self.turnedOffConfirmSeconds - timeEpsilon && offLine > $0.offLine
            } ?? false
            if elapsed >= Self.offRouteConfirmSeconds - timeEpsilon || (hasLeft && roadsKeepUp) {
                report(location, course: course, speed: v, along: projection.distanceAlongRoute, isWrongWay: backward)
            }
        }

        updateGuidanceState()
        return (outside && roadVerdict != .onRoute) || (isTurnedOff && !inGrace) || isDeviationOpen
    }

    private func report(_ location: CLLocation, course: Double?, speed: Double, along: Double, isWrongWay: Bool) {
        projector?.resetWindow()
        isOffRouteLatched = true
        isDeviationOpen = true
        self.isWrongWay = isWrongWay
        rerouteNotice = nil
        offRouteSeconds = nil
        updateGuidanceState()
        onOffRoute?(OffRouteEvent(
            coordinate: location.coordinate,
            courseDegrees: course,
            speedMPS: speed,
            distanceAlongRoute: along,
            currentStepIndex: progress.targetIndex
        ))
    }

    private func updateGuidanceState() {
        if isOffRouteLatched {
            guidanceState = .rerouting
        } else if isDeviationOpen {
            guidanceState = .offRoute
        } else if isOffCorridor {
            guidanceState = .rerouting
        } else {
            guidanceState = .onRoute
        }
    }

    private func isNearDestination(_ coordinate: CLLocationCoordinate2D) -> Bool {
        guard let end = routePolylineCoordinates.last else { return false }
        return ArrivalDetector.distanceToDestination(from: coordinate, routeEnd: end, pin: destinationPin)
            <= ArrivalDetector.parkedRadiusMeters
    }

    /// On the route the published bearing is the route's; once the car leaves it, or drives it
    /// backward, the bearing is the GPS course. With neither, the previous bearing is held.
    private func updateHeading(course: Double?, speedMPS: Double, dt: Double) {
        let target: Double?
        if !headingFollowsCourse, navPose != nil, let routeBearing = navPose?.segmentBearingDegrees {
            target = routeBearing
        } else if let course, speedMPS > Self.courseMinimumSpeedMPS {
            target = course
        } else {
            target = nil
        }

        guard let target else { return }
        if let current = headingDegrees {
            let factor = dt > 0 ? 1 - exp(-min(dt, 10) / headingSmoothingSeconds) : 0.35
            headingDegrees = RouteGeometry.smoothBearing(current: current, target: target, factor: factor)
        } else {
            headingDegrees = target
        }
    }

    // MARK: - Alerts

    private func checkRoadConditionProximity(speedMPS: Double) {
        guard let provider = roadConditionProvider, let probe = snappedCoordinate ?? currentCoordinate else {
            showRoadCondition(nil)
            return
        }
        let ahead = provider(probe, speedMPS)
        showRoadCondition(ahead.first)
        guard !isQuiet else { return }
        for condition in ahead where alertedConditionIDs.insert(condition.id).inserted {
            onRoadConditionApproaching?(condition)
        }
    }

    private func showRoadCondition(_ condition: RoadConditionSnapshot?) {
        if approachingRoadCondition?.id != condition?.id { approachingRoadCondition = condition }
    }

    private func checkSpeedCameraProximity() {
        // Without a bearing the lookup cannot tell ahead from behind, so it does not run.
        guard let provider = speedCameraProvider, let bearing = directionalFilterBearing else {
            approachingCamera = nil
            return
        }
        guard let probe = snappedCoordinate ?? currentCoordinate else {
            approachingCamera = nil
            return
        }
        let found = provider(probe, bearing)
        let speed = currentSpeedMph / 2.23694
        let car = CameraAlarm.Car(
            speedMPS: speed,
            limitMPS: speedLimitIsEstimated || knownSpeedMph == nil ? nil : speedLimitMph.map { $0 / 2.23694 }
        )
        // Shown but not counted as announced while guidance is quiet, so it is still heard if the car drives on.
        let ahead = found.filter { cameraAlarm.isDue($0, speedMPS: speed) }.map { camera in
            isQuiet ? (alert: camera, isNew: false)
                : cameraAlarm.see(camera, bearing: bearing, car: car) { isFamiliarCamera?($0, $1) ?? false }
        }
        let next = ahead.first?.alert
        // Standing still, GPS scatter must not move the number.
        let isHeld = approachingCamera.map { held in
            smoothedSpeed < GuidanceProgress.holdSpeed && next?.alertID == held.alertID
                && next?.alertClass == held.alertClass
                && abs((next?.distanceMeters ?? 0) - held.distanceMeters) < GuidanceProgress.holdReleaseMeters
        } ?? false
        if !isHeld { approachingCamera = next }
        cameraCar = car
        for (alert, isNew) in ahead where isNew { onSpeedCameraApproaching?(alert) }
        for camera in cameraAlarm.takePassed(ahead: found, speedMPS: speed) {
            onSpeedCameraPassed?(camera.id, camera.bearing)
        }
    }

    /// Without any position, the limit and the alerts belong to a place the car may have left.
    func forgetRoadAhead() {
        if approachingCamera != nil { approachingCamera = nil }
        showRoadCondition(nil)
        if speedLimitMph != nil {
            speedLimitMph = nil
            speedLimitIsEstimated = false
        }
    }

    // MARK: - Speed Limit

    /// The limit comes only from the provider. After a few lookups in a row with no answer the
    /// last one is dropped, so a limit never outlives the road it belonged to.
    private func updateSpeedLimit(at coordinate: CLLocationCoordinate2D) {
        // Without a bearing the lookup could return the opposite carriageway's limit.
        guard let provider = speedLimitProvider, let bearing = directionalFilterBearing else { return }
        guard let provided = provider(coordinate, bearing, false) else {
            missedLimitLookups += 1
            if missedLimitLookups >= Self.missedLimitLookupsBeforeClear {
                speedLimitMph = nil
                speedLimitIsEstimated = false
            }
            return
        }
        missedLimitLookups = 0
        speedLimitMph = provided.mph
        speedLimitIsEstimated = provided.isEstimated
    }

    private var directionalFilterBearing: Double? {
        headingDegrees ?? navPose?.segmentBearingDegrees
    }

    // MARK: - Banner

    /// A maneuver this close after another is shown with it.
    nonisolated static let followOnMeters: Double = 300
    /// Better turns for the same road put a turn about where it was.
    private static let sameTurnMeters = 50.0
    nonisolated static let closeDecisionMeters = 300.0
    nonisolated static let closeDecisionSeconds = 15.0
    nonisolated static let nearTurnMeters = 244.0
    nonisolated static let nearTurnSeconds = 15.0
    nonisolated static let afterTurnSeconds: TimeInterval = 3

    /// Farther than this from the next maneuver, the banner says which road to stay on.
    private func cruiseThreshold() -> Double {
        max(1200, smoothedSpeed * 90)
    }

    private func forgetBanner() {
        maneuversShown.removeAll()
        closeFollowOn = nil
        lastNearTurn = nil
        if followOnIsClose { followOnIsClose = false }
        if isNearTurn { isNearTurn = false }
    }

    private func updateNearTurn(_ target: Maneuver, distance: Double) {
        let isTurn = target.kind != .continueOn && target.kind != .arrive && target.kind != .depart
        let isClose = guidanceState == .onRoute && !hasArrived && isTurn
            && distance <= max(Self.nearTurnMeters, smoothedSpeed * Self.nearTurnSeconds)
        let now = clock()
        if isClose { lastNearTurn = now }
        let isNear = isClose || (lastNearTurn.map { now.timeIntervalSince($0) < Self.afterTurnSeconds } ?? false)
        if isNearTurn != isNear { isNearTurn = isNear }
    }

    /// The same gap at which the voice says both turns in one breath.
    private func isClose(_ next: Maneuver, after target: Maneuver, distance: Double) -> Bool {
        if let closeFollowOn, closeFollowOn.id == target.id { return closeFollowOn.isClose }
        guard distance <= max(Self.closeDecisionMeters, smoothedSpeed * Self.closeDecisionSeconds) else { return false }
        let isClose = next.trait != .onlyWay
            && next.along - target.along <= GuidanceAnnouncer.joinedGap(speed: smoothedSpeed)
        closeFollowOn = (target.id, isClose)
        return isClose
    }

    private func publishBanner() {
        let maneuvers = route.maneuvers
        guard isNavigating, maneuvers.indices.contains(progress.targetIndex) else { return }
        let target = maneuvers[progress.targetIndex]
        let distance = progress.distanceToTarget
        currentStepIndex = progress.targetIndex
        currentManeuver = target
        upcomingManeuvers = Array(maneuvers[progress.targetIndex...])
        updateNearTurn(target, distance: distance)
        guard !hasArrived else { return }

        switch guidanceState {
        case .rerouting:
            setBanner("Rerouting", symbol: "arrow.triangle.branch", distance: nil, followOn: nil)
            return
        case .offRoute:
            setBanner("Off route", symbol: "arrow.triangle.branch", distance: nil, followOn: nil)
            return
        case .onRoute:
            break
        }

        if distance > cruiseThreshold(), !maneuversShown.contains(target.id) {
            setBanner(roadName.isEmpty ? "Continue" : "Continue on \(roadName)", symbol: "arrow.up", distance: distance, followOn: nil)
            return
        }
        maneuversShown.insert(target.id)
        var followOn: Maneuver?
        if progress.targetIndex + 1 < maneuvers.count {
            let next = maneuvers[progress.targetIndex + 1]
            if next.along - target.along <= Self.followOnMeters { followOn = next }
        }
        setBanner(
            target.display, symbol: target.symbol, distance: distance, followOn: followOn,
            isClose: followOn.map { isClose($0, after: target, distance: distance) } ?? false
        )
    }

    private func setBanner(_ text: String, symbol: String, distance: Double?, followOn: Maneuver?, isClose: Bool = false) {
        instruction = text
        maneuverType = symbol
        if let distance {
            stepDistanceRaw = distance
            stepDistance = MeasurementUnit.current.formatManeuverDistance(meters: distance)
        } else {
            stepDistance = ""
        }
        followOnInstruction = followOn?.display ?? ""
        followOnManeuverSymbol = followOn?.symbol ?? ""
        if followOnIsClose != isClose { followOnIsClose = isClose }
    }

    // MARK: - Prompts

    private func announce(along: Double, mayCallNow: Bool = true) {
        guard !isQuiet else { return }
        announcer.policy = guidancePolicy
        let input = GuidanceAnnouncer.Input(
            route: route,
            targetIndex: progress.targetIndex,
            distanceToTarget: progress.distanceToTarget,
            along: along,
            speed: smoothedSpeed,
            isRestart: isRestart,
            time: clock().timeIntervalSinceReferenceDate,
            mayCallNow: mayCallNow
        )
        promptInput = input
        speech.noteProgress(along: along, speed: smoothedSpeed)
        guard !isVoiceHeld else { return }
        let arrivalID = route.maneuvers.last?.id
        let announcements = announcer.update(input).filter { $0.maneuverID != arrivalID || isArrivalNews }
        for announcement in announcements {
            if announcement.namesManeuver { maneuversShown.insert(announcement.maneuverID) }
            var request = introducing(announcement)
            request.lead = promptLead
            promptLead = nil
            speech.announce(request)
            HapticService.shared.fire(.turnApproaching, taps: announcement.hapticTaps)
        }
        if let first = announcements.first, !isRestart { opening.said(first.key, at: clock()) }
        repeatOpeningIfDue(now: clock())
        repeatLostLines(along: along)
        settleRerouteNotice(isOffLine: false)
    }

    private func introducing(_ announcement: Announcement) -> SpeechRequest {
        let request = announcement.request
        guard let pending = rerouteNotice, !pending.isTurnSaid else { return request }
        rerouteNotice?.isTurnSaid = true
        return SpeechRequest(
            priority: request.priority,
            body: pending.notice.sentence(
                for: request.body, isNow: announcement.tier == .now,
                secondsAway: progress.distanceToTarget / max(smoothedSpeed, 1)
            ),
            distanceToAlong: request.distanceToAlong, validUntilAlong: request.validUntilAlong, key: request.key
        )
    }

    private func settleRerouteNotice(isOffLine: Bool) {
        guard !isQuiet, let pending = rerouteNotice else { return }
        var after = pending.notice.after
        if !pending.isTurnSaid {
            guard RerouteNotice.isOverdue(
                seconds: clock().timeIntervalSince(pending.since), metersToTurn: progress.distanceToTarget,
                isTurnSpoken: route.maneuvers.indices.contains(progress.targetIndex)
                    && !GuidanceAnnouncer.isSilent(route.maneuvers[progress.targetIndex]), isOffLine: isOffLine
            ) else { return }
            if let line = pending.notice.line {
                announceRerouting(line)
                after.removeAll { $0 == line }
            }
        }
        rerouteNotice = nil
        for line in after { speech.announce(SpeechRequest(priority: .maneuverEarly, body: line)) }
    }

    private func promptLost(_ key: String) {
        lostPromptKeys.insert(key)
        opening.lost(key, at: clock(), isUnderWay: isUnderWay)
    }

    /// The car's screen came on, and with it the speakers the driver will hear.
    func carConnected() {
        guard isNavigating else { return }
        opening.carConnected(at: clock(), isUnderWay: isUnderWay)
    }

    private func repeatOpeningIfDue(now: Date) {
        guard !hasArrived, guidanceState == .onRoute, let promptInput, opening.takeDue(at: now) else { return }
        if let due = secondsUntilNextPrompt, due <= OpeningLine.nextTurnSeconds { return }
        guard let line = announcer.openingAgain(promptInput) else { return }
        if line.namesManeuver { maneuversShown.insert(line.maneuverID) }
        speech.announce(line.request)
    }

    /// For a drive picked up again: nothing is said until `releaseVoice`.
    func holdVoice() {
        isVoiceHeld = true
        opening.isOver = true
    }

    func releaseVoice(sayingNextTurn: Bool) {
        guard isVoiceHeld else { return }
        isVoiceHeld = false
        announcer.skipOpening()
        if sayingNextTurn { announceNextTurn(unlessDueWithin: 0) }
    }

    private var secondsUntilNextPrompt: TimeInterval? {
        guard !hasArrived, let promptInput else { return nil }
        return announcer.secondsUntilNextPrompt(promptInput)
    }

    private func announceNextTurn(unlessDueWithin seconds: TimeInterval) {
        guard !hasArrived, guidanceState == .onRoute, let promptInput else { return }
        opening.isOver = true
        if let due = secondsUntilNextPrompt, due <= seconds { return }
        guard let announcement = announcer.nextTurn(promptInput) else { return }
        if announcement.namesManeuver { maneuversShown.insert(announcement.maneuverID) }
        speech.announce(announcement.request)
    }

    /// Prompts lost to a call or an interruption are spoken again if they are still true.
    private func rearmLostPrompts() {
        for key in lostPromptKeys { announcer.rearm(key: key) }
        lostPromptKeys.removeAll()
    }

    // MARK: - Arrival

    private func checkArrival(location: CLLocation, projection: RouteProjection, speed: Double?, time: Date) -> Bool {
        guard let end = routePolylineCoordinates.last else { return false }
        let along = projection.distanceAlongRoute
        let ahead = route.maneuvers.dropLast().dropFirst(progress.targetIndex).contains { $0.along > along + 5 }
        let arrived = arrival.hasArrived(ArrivalDetector.Input(
            coordinate: location.coordinate,
            along: along,
            totalDistance: totalRouteDistance,
            offLine: projection.perpendicularDistance,
            speed: speed,
            time: time,
            routeEnd: end,
            pin: destinationPin,
            maneuverAhead: ahead
        ))
        guard arrived else { return false }

        let side = route.maneuvers.last?.side ?? ManeuverSide.none
        arrivalSide = isQuiet || arrival.isByStopping ? .none : side
        if !isQuiet, isArrivalNews {
            HapticService.shared.fire(.arrival)
            speech.announce(SpeechRequest(priority: .arrival, body: Self.arrivalLine(side: side)))
        }
        settleArrival()
        return true
    }

    private func tendArrivalSide(_ location: CLLocation, projection: RouteProjection) {
        guard arrivalSide != .none, let end = routePolylineCoordinates.last else { return }
        let stood = standingSince.map { location.timestamp.timeIntervalSince($0) } ?? 0
        let isPast = projection.distanceAlongRoute >= totalRouteDistance - 1
            && Self.haversineDistance(from: location.coordinate, to: end) > Self.arrivalSideMeters
        if isPast || stood >= ArrivalDetector.parkedSeconds { arrivalSide = .none }
    }

    /// Nobody in a parked car, or already walking away from it, needs to be told.
    private var isArrivalNews: Bool {
        if isHeardInCar() { return true }
        guard signalGap <= Self.arrivalSignalGapSeconds, let lastRolledAt, let lastFixTime else { return false }
        return lastFixTime.timeIntervalSince(lastRolledAt) <= Self.arrivalNewsSeconds
    }

    private func settleArrival() {
        hasArrived = true
        forgetBanner()
        instruction = "You have arrived"
        maneuverType = "flag.fill"
        stepDistance = ""
        stepDistanceRaw = 0
        distanceRemaining = ""
        etaMinutes = 0
        arrivalTime = ""
        arrivalDate = nil
        followOnInstruction = ""
        followOnManeuverSymbol = ""
        etaSeconds = 0
        etaAtLastFix = 0
        distanceRemainingMeters = 0
        if let last = route.maneuvers.last {
            currentStepIndex = last.id
            currentManeuver = last
            upcomingManeuvers = [last]
        }
    }

    nonisolated static func arrivalLine(side: ManeuverSide) -> String {
        switch side {
        case .left: return "Your destination is on the left. You have arrived"
        case .right: return "Your destination is on the right. You have arrived"
        case .none: return "You have arrived at your destination"
        }
    }

    // MARK: - Saved ETA Sanity

    /// A saved duration far above a direct estimate is checked in the background. The time in
    /// use is only ever lowered by the check, never raised.
    private func scheduleSavedETASanityCheck() {
        guard let origin = routePolylineCoordinates.first,
              let destination = routePolylineCoordinates.last else { return }
        let token = navigationToken
        let saved = route.plan.total
        let derived = GuidanceRoute(polyline: route.polyline, steps: steps, expectedTravelTime: nil).plan.total
        Task { [weak self] in
            guard let direct = try? await DirectionsService().fetchDirectETA(from: origin, to: destination) else { return }
            guard let self, self.isNavigating, self.navigationToken == token, !self.hasLiveTime else { return }
            let sane = Self.sanitizedExpectedTravelTime(saved: saved, directEstimate: direct, distanceDerived: derived)
            guard sane != saved else { return }
            self.tripETA.setPlannedTotal(sane)
            self.originalExpectedTravelTime = sane
            self.arrivalClock = ArrivalClock()
        }
    }

    nonisolated static func exceedsSanityBound(saved: TimeInterval, directEstimate: TimeInterval) -> Bool {
        directEstimate > 0 && saved > directEstimate * savedETAInflationBound
    }

    nonisolated static func sanitizedExpectedTravelTime(
        saved: TimeInterval,
        directEstimate: TimeInterval,
        distanceDerived: TimeInterval
    ) -> TimeInterval {
        exceedsSanityBound(saved: saved, directEstimate: directEstimate) ? min(saved, distanceDerived) : saved
    }

    // MARK: - Distance & ETA

    private func publishDistanceAndETA(along: Double, eta: TimeInterval) {
        publishDistance(along: along)
        etaSeconds = eta
        etaAtLastFix = eta
        let now = clock()
        let shown = arrivalClock.update(now.addingTimeInterval(eta), now: now)
        arrivalDate = shown
        arrivalTime = Self.formatArrivalTime(shown.timeIntervalSince(now), now: now, there: destinationZone)
        showMinutesLeft(now: now)
    }

    private func publishDistance(along: Double) {
        // On the last stretch the turn card counts down to the same place.
        let isLastStretch = progress.targetIndex > 0 && progress.targetIndex == route.maneuvers.count - 1
        distanceRemainingMeters = isLastStretch ? stepDistanceRaw : max(0, totalRouteDistance - along)
        distanceRemaining = Self.formatDistance(distanceRemainingMeters)
    }

    private func showMinutesLeft(now: Date) {
        etaMinutes = Self.minutesLeft(until: arrivalDate ?? now.addingTimeInterval(etaSeconds), now: now)
    }

    /// Minutes between the two clock readings, so the time now plus the time left is the arrival shown.
    nonisolated static func minutesLeft(until arrival: Date, now: Date) -> Int {
        max(1, Int(floor(arrival.timeIntervalSince1970 / 60) - floor(now.timeIntervalSince1970 / 60)))
    }

    // MARK: - Adapters

    static func convertMKRouteToSteps(_ route: MKRoute) -> [NavStep] {
        MapKitStepAdapter.navSteps(from: route)
    }

    // MARK: - Geometry

    nonisolated static func haversineDistance(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> Double {
        RouteGeometry.haversineDistance(from: a, to: b)
    }

    nonisolated static func extractCoordinates(from polyline: MKPolyline) -> [CLLocationCoordinate2D] {
        let count = polyline.pointCount
        var coords = [CLLocationCoordinate2D](repeating: CLLocationCoordinate2D(), count: count)
        polyline.getCoordinates(&coords, range: NSRange(location: 0, length: count))
        return coords
    }

    // MARK: - Formatting

    nonisolated static func formatDistance(
        _ meters: Double,
        unit: MeasurementUnit = .current
    ) -> String {
        unit.formatNavDistance(meters: meters)
    }

    nonisolated static func formatArrivalTime(
        _ secondsRemaining: TimeInterval,
        now: Date = Date(),
        locale: Locale = .current,
        there: TimeZone? = nil
    ) -> String {
        ArrivalText.text(now.addingTimeInterval(secondsRemaining), there: there, locale: locale)
    }

    // MARK: - Instruction Parsing

    nonisolated static func sfSymbolFromInstruction(_ instruction: String) -> String {
        let lower = instruction.lowercased()
        if lower.contains("arrive") || lower.contains("destination") { return "flag.fill" }
        if lower.contains("depart") || lower.contains("start") || lower.contains("head ") { return "location.fill" }
        if lower.contains("u-turn") || lower.contains("uturn") { return "arrow.uturn.down" }
        if lower.contains("roundabout") || lower.contains("rotary") { return "arrow.triangle.2.circlepath" }
        if lower.contains("merge") { return "arrow.merge" }
        if lower.contains("ramp") && lower.contains("left") { return "arrow.up.left" }
        if lower.contains("ramp") { return "arrow.up.right" }
        if lower.contains("sharp left") { return "arrow.turn.up.left" }
        if lower.contains("sharp right") { return "arrow.turn.up.right" }
        if lower.contains("bear left") || lower.contains("slight left") || lower.contains("keep left") { return "arrow.up.left" }
        if lower.contains("bear right") || lower.contains("slight right") || lower.contains("keep right") { return "arrow.up.right" }
        if lower.contains("turn left") || lower.hasPrefix("left") { return "arrow.turn.up.left" }
        if lower.contains("turn right") || lower.hasPrefix("right") { return "arrow.turn.up.right" }
        return "arrow.up"
    }

    /// Typical speed in mph for a road, from its name. Used to weight the planned-time curve only.
    nonisolated static func estimateSpeedLimit(from instruction: String) -> Double {
        let lower = instruction.lowercased()
        // Road name before maneuver, so "Merge onto I-900" classifies by the road.
        if lower.contains("i-") || lower.contains("interstate") || lower.contains("freeway") || lower.contains("motorway") || lower.contains("us-") || lower.contains("ca-") || lower.contains("sr-") || lower.contains("highway") { return 65 }
        if lower.contains("state route") || lower.contains("expressway") || lower.contains("pkwy") || lower.contains("parkway") || lower.contains("blvd") || lower.contains("boulevard") { return 45 }
        // Word-boundary matched so "Way" lands here while "Parkway" and "Broadway" do not.
        if lower.range(of: #"\b(way|pl|place|ter|terrace|cir|circle|cove|loop|trail|ln|lane|ct|court)\b"#, options: .regularExpression) != nil { return 25 }
        if lower.contains("ave") || lower.contains("avenue") || lower.contains("street") || lower.contains("road") || lower.contains("drive") || lower.range(of: #"\b(st|rd|dr)\b"#, options: .regularExpression) != nil { return 35 }
        if lower.contains("ramp") || lower.contains("merge") { return 40 }
        return 30
    }
}

// MARK: - Last-Known Location (process-wide)

/// The most recent good fix, readable synchronously from any context.
enum LastKnownLocation {
    nonisolated(unsafe) private static var coordinate: CLLocationCoordinate2D?
    private static let lock = NSLock()

    static func update(_ coordinate: CLLocationCoordinate2D) {
        lock.lock()
        defer { lock.unlock() }
        self.coordinate = coordinate
    }

    static var current: CLLocationCoordinate2D? {
        lock.lock()
        defer { lock.unlock() }
        return coordinate
    }
}

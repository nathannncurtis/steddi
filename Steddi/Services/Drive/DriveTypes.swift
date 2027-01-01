import Foundation
import CoreLocation
import MapKit

struct RoutePlan {
    enum Kind: Equatable {
        case saved(routeID: UUID?)
        /// A route the driver chose over the first one offered.
        case picked
        case adhoc
    }

    var kind: Kind
    var polyline: [CLLocationCoordinate2D]
    var steps: [NavStep]
    var expectedTravelTime: TimeInterval?
    var mkRoute: MKRoute?
    /// Set for a route found on the phone: what the driver should know about it.
    var phoneNotice: String?
    var zoneNote: ZoneNote?
    /// Where the last toll road ends on a route found on the phone, which has no `mkRoute` to ask.
    var lastTollMeters: Double?

    var isSaved: Bool {
        if case .saved = kind { return true }
        return false
    }

    /// A road the driver chose, and is led back to after a missed turn.
    var isOwn: Bool { isSaved || kind == .picked }

    /// Whether the line starts by sending the car back the way it came.
    func turnsBack(from course: Double) -> Bool {
        RouteGeometry.bearing(
            atDistance: 0, polyline: polyline, cumulative: RouteGeometry.cumulativeDistances(polyline), lookAheadMeters: 30
        ).map { RouteGeometry.angularDifference(course, $0) > 120 } ?? true
    }

    var savedRouteID: UUID? {
        if case .saved(let id) = kind { return id }
        return nil
    }

    var destination: CLLocationCoordinate2D? { polyline.last }

    var zoneCandidate: ZoneCandidate {
        ZoneCandidate(coordinates: polyline, duration: expectedTravelTime ?? 0)
    }
}

struct FetchedRoute {
    var polyline: [CLLocationCoordinate2D]
    var steps: [NavStep]
    var expectedTravelTime: TimeInterval
    var distance: Double
    var name: String
    var mkRoute: MKRoute?
    /// Set for a route found on the phone: what the driver should know about it.
    var phoneNotice: String?
    var zoneNote: ZoneNote?
    var lastTollMeters: Double?

    var beginsWithUTurn: Bool {
        steps.prefix(2).contains { $0.instruction.lowercased().contains("u-turn") }
    }

    /// Whether the route starts by sending the car back the way it came.
    func turnsBack(from course: Double?) -> Bool {
        if beginsWithUTurn { return true }
        guard let course, let start = RouteGeometry.bearing(
            atDistance: 0, polyline: polyline,
            cumulative: RouteGeometry.cumulativeDistances(polyline), lookAheadMeters: 30
        ) else { return false }
        return RouteGeometry.angularDifference(course, start) > 120
    }

    var adhocPlan: RoutePlan {
        RoutePlan(
            kind: .adhoc, polyline: polyline, steps: steps,
            expectedTravelTime: expectedTravelTime > 0 ? expectedTravelTime : nil, mkRoute: mkRoute,
            phoneNotice: phoneNotice,
            zoneNote: zoneNote,
            lastTollMeters: lastTollMeters
        )
    }

    func plan(isPicked: Bool) -> RoutePlan {
        var plan = adhocPlan
        if isPicked { plan.kind = .picked }
        return plan
    }

    var zoneCandidate: ZoneCandidate {
        ZoneCandidate(coordinates: polyline, duration: expectedTravelTime)
    }
}

extension FetchedRoute {
    init(_ route: DirectionsRoute) {
        self.init(
            polyline: PolylineEncoder.decode(route.encodedPolyline, precision: 6),
            steps: route.legs.flatMap(\.steps).map { SavedStep(from: $0).toNavStep },
            expectedTravelTime: route.duration,
            distance: route.distance,
            name: "",
            mkRoute: nil
        )
    }
}

struct TripLegInfo: Equatable {
    var tripName: String
    var legIndex: Int
    var totalLegs: Int
}

struct DriveContext {
    var commuteID: UUID?
    var direction: CommuteDirection?
    var tripID: UUID?
    var leg: TripLegInfo?
    var destinationName: String
    var destination: CLLocationCoordinate2D?
    var origin: CLLocationCoordinate2D?
    /// The toll and highway choices the route was built with; reroutes keep them.
    var preferences: RoutePreferences?

    static func place(name: String, coordinate: CLLocationCoordinate2D?) -> DriveContext {
        DriveContext(
            commuteID: nil, direction: nil, tripID: nil, leg: nil,
            destinationName: name, destination: coordinate, origin: nil, preferences: nil
        )
    }
}

struct ActiveDrive {
    let id: UUID
    let engine: NavigationEngine
    var plan: RoutePlan
    var context: DriveContext
    /// Value copies: a zone deleted mid-drive must not be read.
    var zones: ZoneAvoidanceService
    let startedAt: Date
    /// When the car first drove, which can be minutes after the start was tapped.
    var underWayAt: Date?
    /// What this commute direction usually takes; nil until enough days are known.
    var usualSeconds: TimeInterval?
    /// The voice was muted on an earlier drive, and this one says so as it starts.
    var remindsVoiceIsOff = false
    var zoneDetour: ZoneDetour?
}

typealias GuidanceStatus = GuidanceState

enum DriveStartRequest {
    case commute(id: UUID?, direction: CommuteDirection?)
    case place(name: String, coordinate: CLLocationCoordinate2D, address: String?)
    case trip(id: UUID)
}

enum DrivePreviewPolicy {
    case never
    case whenCommuteAsks
    case always
}

struct DrivePreview {
    var routes: [FetchedRoute]
    var context: DriveContext
    var preferences: RoutePreferences
    var address: String?
    /// When the routes were asked for.
    var foundAt: Date?

    /// Older than this, the minutes say little about the traffic now.
    static let oldSeconds: TimeInterval = 3 * 60
    /// This far from where the routes begin, the car has already set off.
    static let leftStartMeters: CLLocationDistance = 150

    func isOld(at now: Date) -> Bool {
        foundAt.map { now.timeIntervalSince($0) >= Self.oldSeconds } ?? false
    }

    /// "Via" and the road, as in the car. A number where the name is missing or says nothing.
    func choiceName(_ index: Int) -> String {
        guard routes.indices.contains(index) else { return "" }
        let name = routes[index].name
        let isOnlyOne = routes.filter { $0.name == name }.count == 1
        return name.isEmpty || !isOnlyOne ? "Route \(index + 1)" : "Via \(name)"
    }

    /// Where the route picked before is among these.
    func index(of picked: FetchedRoute) -> Int {
        routes.firstIndex { DriveRouteChoice.follows($0.polyline, picked.polyline) }
            ?? routes.firstIndex { !$0.name.isEmpty && $0.name == picked.name } ?? 0
    }

    func passesThroughZone(_ index: Int) -> Bool {
        routes.indices.contains(index) && routes[index].zoneNote?.isAvoided == false
    }

    func labels(for index: Int) -> [String] {
        guard routes.indices.contains(index) else { return [] }
        let route = routes[index]
        let hasTolls = route.mkRoute?.hasTolls ?? (route.lastTollMeters == nil ? nil : true)
        return [route.zoneNote?.label].compactMap { $0 }
            + (route.phoneNotice == nil ? [] : [SteddiRoutePrefBadge.noTraffic])
            + preferences.labels(hasTolls: hasTolls, hasHighways: route.mkRoute?.hasHighways)
    }
}

/// The route choice open on the phone. The car can show the same one.
struct OpenPreview: Identifiable {
    /// After this the traffic behind it says little, and the driver has likely moved on.
    static let maxAge: TimeInterval = 30 * 60
    static let maxMetersFromStart: Double = 305

    let id = UUID()
    let preview: DrivePreview
    let openedAt: Date
    var selectedIndex = 0
}

/// Neither the driver's place nor the schedule says which way the commute goes.
struct DriveDirectionQuestion: Identifiable, Equatable {
    struct Choice: Equatable {
        let direction: CommuteDirection
        let destinationName: String
    }

    let commuteID: UUID
    let commuteName: String
    let choices: [Choice]

    var id: UUID { commuteID }
}

enum DriveStartFailure: Equatable {
    case noLocation
    /// Neither Apple nor the roads on the phone had one.
    case noRoute(PhoneRouteGap, AppleMapsTrouble, to: String)
    case notFound
    /// Every commute there is has been turned off.
    case paused

    static let pausedMessage = "Your commute is paused. Turn it on in Steddi."
    case underway(to: String)

    /// The same words on the phone, in the car and spoken.
    @MainActor
    var message: String {
        switch self {
        case .noLocation: return LocationProblem.current().message
        case .noRoute(let gap, let trouble, let name): return gap.message(to: name, after: trouble)
        case .notFound: return "That destination is no longer available."
        case .paused: return Self.pausedMessage
        case .underway(let name): return "You're still on a drive to \(name). End it first."
        }
    }

    enum Remedy: Equatable {
        case retry, settings, none
    }

    /// The button that can help. `cause` is why there is no position.
    func remedy(cause: LocationProblem) -> Remedy {
        switch self {
        case .noRoute(_, .nothingFound, _), .notFound, .paused, .underway: return .none
        case .noRoute: return .retry
        case .noLocation:
            switch cause {
            case .off, .approximate: return .settings
            case .restricted: return .none
            case .waiting, .notAsked: return .retry
            }
        }
    }
}

extension DriveStartFailure {
    @MainActor
    var phoneMessage: String {
        self == .noLocation ? LocationProblem.current().phoneMessage : message
    }
}

/// A start that failed, kept until the driver has seen why.
struct FailedStart {
    let failure: DriveStartFailure
    /// Nil when trying again would not help, and for a trip's next leg, which has its own way to.
    var request: DriveStartRequest?
    var preview = DrivePreviewPolicy.never
    /// Siri, a notification, a link or a trip carrying on: no list or button is waiting for the answer.
    var isUnattended = false
}

enum DriveStartOutcome {
    case started
    case needsPreview(DrivePreview)
    case needsDirection(DriveDirectionQuestion)
    case busy
    case failed(DriveStartFailure)

    var didStart: Bool {
        if case .started = self { return true }
        return false
    }
}

enum DriveEndReason: Equatable {
    case userEnded
    case arrivedAndLeft
    case superseded
    case tripPaused
    case tripDeleted
    case systemCancelled
    /// Parked away from the destination, and nobody ended the drive.
    case leftParked
}

enum DrivePhase: Equatable {
    case idle
    case routing
    case active
    case arrived
    case betweenLegs
}

struct EndedDrive: Identifiable {
    let id: UUID
    var points: [GPSPoint]
    var commuteID: UUID?
    var direction: CommuteDirection?
    var completed: Bool
    var recordID: UUID?
    var offersRouteSave: Bool
}

struct TripArrivalNotice: Identifiable, Equatable {
    let id: UUID
    var arrivedStopName: String
    var nextStopName: String?
    var tripCompleted: Bool
}

struct CommuteStart {
    var context: DriveContext
    var address: String?
    var savedPlan: RoutePlan?
    var skipsPreview: Bool
    var preferences: RoutePreferences
    /// Set when the direction was not given and nothing decides it.
    var question: DriveDirectionQuestion?
}

struct TripLeg {
    var context: DriveContext
    var address: String?
    var savedPlan: RoutePlan?
    var preferences: RoutePreferences
    var isContinuous: Bool
}

enum TripArrivalResult {
    case completed(arrivedStopName: String)
    case nextLeg(arrivedStopName: String, next: TripLeg)
    case tripMissing
}

enum DriveActivityEnd: Equatable {
    case arrived
    case cancelled
}

struct DriveSnapshot: Codable {
    static let currentVersion = 1

    var version: Int = DriveSnapshot.currentVersion
    var driveID: UUID
    var startedAt: Date
    var lastFixAt: Date
    var isSavedRoute: Bool
    var savedRouteID: UUID?
    var encodedPolyline: String
    var steps: [SavedStep]
    var expectedTravelTime: TimeInterval?
    var commuteID: UUID?
    var directionRaw: String?
    var tripID: UUID?
    var destinationName: String
    var destinationLatitude: Double?
    var destinationLongitude: Double?
    /// The route was found on the phone and not yet checked against live traffic. Missing from
    /// snapshots saved by older versions.
    var lacksLiveTraffic: Bool?
    /// The choices made for this drive. Nil when it goes by the saved settings, and in older snapshots.
    var avoidsTolls: Bool?
    var avoidsHighways: Bool?
    /// Missing from older snapshots, like everything below.
    var underWayAt: Date?
    var isCarConnected: Bool?
    var carLeftAt: Date?
    /// The driver closed the app with the car connected.
    var wasClosed: Bool?
    /// When this drive was picked up again lately.
    var restarts: [Date]?

    /// Closing the app takes the car's screen down too, sometimes a moment before the app hears of it.
    static let carGoneSeconds: TimeInterval = 5

    /// Whether the car's screen was on when the app was last heard of.
    var endedInCar: Bool {
        isCarConnected == true || carLeftAt.map { lastFixAt.timeIntervalSince($0) <= Self.carGoneSeconds } ?? false
    }
    var zoneDetour: ZoneDetour?
    /// The zones the route goes around. Missing from snapshots saved by older versions.
    var zoneNote: ZoneNote?
    var lastTollMeters: Double?
    var isPickedRoute: Bool?
}

@MainActor
protocol RouteFetching: AnyObject {
    func routes(
        from origin: CLLocationCoordinate2D,
        to destination: CLLocationCoordinate2D,
        preferences: RoutePreferences,
        alternates: Bool
    ) async throws -> [FetchedRoute]

    /// One route through every point, in order.
    func route(
        through points: [CLLocationCoordinate2D],
        preferences: RoutePreferences
    ) async throws -> DirectionsRoute
}

@MainActor
protocol DriveLocationSource: AnyObject {
    var currentLocation: CLLocation? { get }
    /// Every accepted fix, in order.
    var onFix: ((CLLocation) -> Void)? { get set }
    func freshLocation(
        maxAge: TimeInterval, maxAccuracy: CLLocationAccuracy, timeout: TimeInterval
    ) async -> CLLocation?
    func health(now: Date) -> LocationHealth
    var accessProblem: LocationProblem? { get }
    /// iOS shows its question only once.
    var wasNeverAsked: Bool { get }
    func requestPermission()
    func startUpdating()
    func enableNavigationMode()
    /// Precise enough to notice the car driving off, and still on with the phone locked.
    func easeNavigationMode()
    func disableNavigationMode()
}

extension DriveLocationSource {
    func easeNavigationMode() {}
}

@MainActor
protocol DriveEngineWiring: AnyObject {
    func wire(_ engine: NavigationEngine, savedRouteID: UUID?)
    func rewarm(_ engine: NavigationEngine)
    func cancel()
}

@MainActor
protocol DriveArchiving: AnyObject {
    func save(_ snapshot: DriveSnapshot)
    func touch(lastFixAt: Date)
    func load() -> DriveSnapshot?
    func clear()
}

/// The drive's GPS trace, kept on disk fix by fix, and the stored drive it becomes.
@MainActor
protocol DriveRecording: AnyObject {
    var points: [GPSPoint] { get }
    /// Called again with the same id, the recording carries on; a new route is noted.
    func begin(id: UUID, commuteID: UUID?, direction: CommuteDirection?, routeID: UUID?, at date: Date)
    /// Reopens a trace an app kill left behind.
    func resume(id: UUID)
    func append(_ fix: CLLocation)
    func setPlace(_ place: DrivePlace)
    func markArrived(at date: Date)
    /// Leaves out everything after this moment.
    func trim(to date: Date)
    /// The drive goes on after all.
    func reopen()
    /// Stores the drive and returns its record's id; nil when there was nothing to store.
    func finish() -> UUID?
    /// Stores every trace left behind except the one being recorded.
    func recoverInterrupted()
}

@MainActor
protocol DriveDataStore: AnyObject {
    func commuteStart(id: UUID?, direction: CommuteDirection?, location: CLLocation?, now: Date) -> CommuteStart?
    /// The driver really left, at `start`. Another start the same way soon after is the same departure.
    func logDeparture(commuteID: UUID, direction: CommuteDirection, startedAt start: Date)
    /// The detour is the road the app gave because of a no-go zone, if there was one.
    func offersRouteSave(
        points: [GPSPoint], recordID: UUID, commuteID: UUID, direction: CommuteDirection, detour: ZoneDetour?, now: Date
    ) -> Bool
    /// The no-go zones for a drive: the route's own rules when it is a saved one.
    func zones(for context: DriveContext, routeID: UUID?) -> ZoneAvoidanceService
    func commuteDriveBegan(commuteID: UUID, direction: CommuteDirection)
    func commuteDriveEnded(_ drive: CommuteDriveEnd)
    /// Counts the parts of a saved route that a finished drive went around. Returns the one to ask about.
    func noteWaysAround(
        routeID: UUID, points: [GPSPoint], context: DriveContext, now: Date, mayAsk: Bool
    ) -> WayAroundOffer?
    /// The rest of the drive by the way the driver went last time, when they are going that way again.
    func planAround(
        routeID: UUID, event: OffRouteEvent, context: DriveContext, now: Date, except followed: Set<UUID>
    ) -> (plan: RoutePlan, wayID: UUID)?
    func answerWayAround(_ offer: WayAroundOffer, takesIt: Bool)
    /// True when there are commutes and none of them is on.
    func areCommutesPaused() -> Bool
    /// Home and the ends of every commute.
    func parkingPlaces() -> [CLLocationCoordinate2D]
    /// Nil until enough days are known, and for a drive that did not begin near its usual start.
    func usualSeconds(
        commuteID: UUID, direction: CommuteDirection, routeID: UUID?,
        startingAt start: CLLocationCoordinate2D, now: Date
    ) -> TimeInterval?
    func savedPlan(routeID: UUID) -> RoutePlan?
    /// The commute's other saved routes in this direction; empty for any other drive.
    func otherRoutes(for context: DriveContext, than routeID: UUID?) -> [SavedLine]
    /// Whether a saved route's turns did not yet come from the roads it runs on.
    func needsRoadTurns(routeID: UUID) -> Bool
    func saveRoadTurns(_ turns: [Maneuver], routeID: UUID)
    func preferences(commuteID: UUID?) -> RoutePreferences
    /// The leg a trip would start or carry on with. Changes nothing.
    func nextTripLeg(id: UUID) -> TripLeg?
    /// The drive of a trip's leg has begun, so the trip counts as under way.
    func tripLegStarted(id: UUID, now: Date)
    func currentTripLeg(id: UUID) -> TripLeg?
    /// The leg after the one being driven.
    func followingTripLeg(id: UUID) -> TripLeg?
    func arriveAtTripStop(tripID: UUID, now: Date) -> TripArrivalResult
    func pauseTrip(id: UUID, now: Date)
    /// A trip that had only just begun goes back to not started.
    func undoTripStart(id: UUID)
    func models(for context: DriveContext) -> (commute: Commute?, trip: Trip?)
    var zoneLines: ZoneLineMemory { get }
}

/// The time with live traffic along a line from the car, or nil when Apple can't be held to its roads.
typealias LiveTimeAsk = @MainActor (
    _ from: CLLocationCoordinate2D, _ along: [CLLocationCoordinate2D]
) async throws -> TimeInterval?

extension DriveDataStore {
    func parkingPlaces() -> [CLLocationCoordinate2D] { [] }
    func undoTripStart(id: UUID) {}
    func followingTripLeg(id: UUID) -> TripLeg? { nil }
}

@MainActor
struct DriveActivity {
    var start: (String, NavigationEngine, TripActivityContext?) -> Void
    /// The second value is minutes over the usual time, when that is known.
    var update: (NavigationEngine, Int?) -> Void
    /// A trip stop was reached; the activity stays up for the next leg and names it.
    var hold: (String?) -> Void
    var end: (DriveActivityEnd) -> Void
    /// Says the drive has arrived and stays up, since one taken down cannot come back on a locked phone.
    var holdArrived: (NavigationEngine) -> Void = { _ in }
}

@MainActor
struct DriveEffects {
    var speak: (String) -> Void
    var haptic: (HapticEvent) -> Void
    var keepScreenAwake: (Bool) -> Void
    var scheduleRouteSavePrompt: (String, UUID) -> Void
    var cancelRouteSavePrompt: () -> Void
    var clearCommuteAlerts: (UUID) -> Void
    var showWayBack: (UUID, CommuteDirection) -> Void
    /// Saves the camera and returns the id its alerts carry.
    var reportCamera: (CameraReportKind, CLLocationCoordinate2D, Double?) -> String?
    var now: () -> Date
    var sleep: (Duration) async -> Void
    /// Whether to show that the voice is still off. The value passed in is true for a saved commute.
    var remindsVoiceIsOff: (Bool) -> Bool = { _ in false }
    /// Whether the phone or the car shows the app.
    var isOnScreen: () -> Bool = { true }
    /// False when the phone has no passcode.
    var isPhoneLocked: () -> Bool = { false }
    var isInTunnel: () -> Bool = { false }
    /// Keeps the voice quiet while another app gives directions.
    var hush: (Bool) -> Void = { _ in }
    var isCharging: () -> Bool = { true }
    var emergencyIsOpen: () -> Bool = { false }
}

struct DriveNetwork {
    /// Goes up by one each time the phone regains a connection.
    var returns: @MainActor () -> Int = { 0 }
    var isConnected: @MainActor () -> Bool = { true }
}

/// The one place a route is picked from fetched candidates, for a fresh start
/// and for a reroute to the destination.
enum DriveRouteChoice {
    struct Start {
        /// The route to drive, then the others that came back.
        var routes: [FetchedRoute]
        /// Set when even the best route runs through a no-go zone.
        var warning: String?
        /// The zones the route to drive goes around.
        var avoided: [ZoneSnapshot] = []
    }

    /// `usual` is the saved route being replaced, if there is one.
    @MainActor
    static func forStart(
        _ routes: [FetchedRoute],
        insteadOf usual: [CLLocationCoordinate2D]? = nil,
        zones: ZoneAvoidanceService,
        from origin: CLLocationCoordinate2D,
        to destination: CLLocationCoordinate2D,
        detour: @escaping ZoneAvoidanceService.DetourFetch
    ) async -> Start? {
        guard !routes.isEmpty else { return nil }
        guard !zones.zones.isEmpty, let plan = await zones.plan(
            routes.map(\.zoneCandidate), through: [origin, destination], detour: detour
        ) else { return Start(routes: routes) }
        var ordered = zones.marked(routes + [plan.detour].compactMap { $0.map { FetchedRoute($0) } }, insteadOf: usual)
        ordered.insert(ordered.remove(at: plan.detour == nil ? plan.index : ordered.count - 1), at: 0)
        return Start(routes: ordered, warning: plan.validation.warning, avoided: zones.avoided(by: ordered[0]))
    }

    /// - Parameter isLate: whether the car cannot make the route's first turn in time.
    static func forReroute(
        _ routes: [FetchedRoute], zones: ZoneAvoidanceService, course: Double? = nil,
        closed: [ClosedStretch] = [], isLate: (FetchedRoute) -> Bool = { _ in false },
        goesStraight: (FetchedRoute) -> Bool = { _ in true }
    ) -> FetchedRoute? {
        let allowed = RecoveryRules.allowed(
            routes, route: { $0 }, whole: \.zoneCandidate, zones: zones, course: course, closed: closed
        ).map { (route: $0, seconds: $0.expectedTravelTime + RecoveryRules.penalty(isLate: isLate($0), goesStraight: goesStraight($0))) }
        guard let best = allowed.map(\.seconds).min() else { return nil }
        return allowed.filter { $0.seconds <= best + RecoveryRules.tieSeconds }.min { a, b in
            let turns = (a: RecoveryRules.turnCount(a.route), b: RecoveryRules.turnCount(b.route))
            return turns.a != turns.b ? turns.a < turns.b : a.seconds < b.seconds
        }?.route
    }

    /// Whether `route` is the same drive as `line`: about as long, and never far from it.
    static func follows(_ route: [CLLocationCoordinate2D], _ line: [CLLocationCoordinate2D]) -> Bool {
        guard route.count >= 2, line.count >= 2 else { return false }
        let cumulative = RouteGeometry.cumulativeDistances(line)
        guard let length = cumulative.last, length > 0 else { return false }
        let other = RouteGeometry.cumulativeDistances(route).last ?? 0
        guard abs(other - length) <= max(200, length * 0.05) else { return false }
        let samples = 50
        let near = (0...samples).filter { index in
            let along = length * Double(index) / Double(samples)
            guard let point = RouteGeometry.coordinate(atDistance: along, polyline: line, cumulative: cumulative)
            else { return false }
            return CommuteRouteCheck.distance(from: point, to: route) <= 60
        }
        return near.count >= samples - 2
    }
}

enum DriveGeometry {
    static func offset(
        _ coordinate: CLLocationCoordinate2D,
        meters: Double,
        bearingDegrees: Double
    ) -> CLLocationCoordinate2D {
        let radius = 6_371_000.0
        let angular = meters / radius
        let bearing = bearingDegrees * .pi / 180
        let lat1 = coordinate.latitude * .pi / 180
        let lon1 = coordinate.longitude * .pi / 180
        let lat2 = asin(sin(lat1) * cos(angular) + cos(lat1) * sin(angular) * cos(bearing))
        let lon2 = lon1 + atan2(
            sin(bearing) * sin(angular) * cos(lat1),
            cos(angular) - sin(lat1) * sin(lat2)
        )
        return CLLocationCoordinate2D(latitude: lat2 * 180 / .pi, longitude: lon2 * 180 / .pi)
    }

    static func meters(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        NavigationEngine.haversineDistance(from: a, to: b)
    }
}

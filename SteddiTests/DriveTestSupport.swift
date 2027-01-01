import Foundation
import CoreLocation
import SwiftData
@testable import Steddi

/// Invented straight road along latitude 40, heading east from longitude -100.
enum DriveTestRoad {
    static let metersPerDegreeLongitude = 85_180.0
    static let metersPerDegreeLatitude = 111_195.0

    static func point(east meters: Double, north: Double = 0) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(
            latitude: 40 + north / metersPerDegreeLatitude,
            longitude: -100 + meters / metersPerDegreeLongitude
        )
    }

    static func line(lengthMeters: Double, spacing: Double = 100, north: Double = 0) -> [CLLocationCoordinate2D] {
        stride(from: 0.0, through: lengthMeters, by: spacing).map { point(east: $0, north: north) }
    }

    static func steps(every interval: Double, lengthMeters: Double) -> [NavStep] {
        stride(from: 0.0, to: lengthMeters, by: interval).enumerated().map { index, east in
            NavStep(
                instruction: "Turn left onto Street \(index + 1)",
                distance: interval,
                coordinate: point(east: east),
                maneuverSymbol: "arrow.turn.up.left"
            )
        }
    }

    static func savedPlan(lengthMeters: Double = 10_000, routeID: UUID? = UUID()) -> RoutePlan {
        RoutePlan(
            kind: .saved(routeID: routeID),
            polyline: line(lengthMeters: lengthMeters),
            steps: steps(every: 2_000, lengthMeters: lengthMeters),
            expectedTravelTime: lengthMeters / 11,
            mkRoute: nil
        )
    }

    static func fetched(
        from origin: CLLocationCoordinate2D,
        to destination: CLLocationCoordinate2D,
        seconds: TimeInterval? = nil,
        instruction: String = "Turn right onto Detour Road"
    ) -> FetchedRoute {
        let distance = NavigationEngine.haversineDistance(from: origin, to: destination)
        let turn = CLLocationCoordinate2D(
            latitude: (origin.latitude + destination.latitude) / 2,
            longitude: (origin.longitude + destination.longitude) / 2
        )
        return FetchedRoute(
            polyline: [origin, destination],
            steps: [
                NavStep(instruction: "", distance: 0, coordinate: origin, maneuverSymbol: "arrow.up"),
                NavStep(instruction: instruction, distance: distance / 2, coordinate: turn, maneuverSymbol: "arrow.turn.up.right"),
                NavStep(instruction: "Arrive at your destination", distance: distance / 2, coordinate: destination, maneuverSymbol: "flag.fill"),
            ],
            expectedTravelTime: seconds ?? distance / 13,
            distance: distance,
            name: "Detour Road",
            mkRoute: nil
        )
    }

    static func fix(
        east meters: Double,
        north: Double = 0,
        speed: Double = 13,
        course: Double = 90,
        accuracy: Double = 5,
        at time: Date
    ) -> CLLocation {
        CLLocation(
            coordinate: point(east: meters, north: north),
            altitude: 0,
            horizontalAccuracy: accuracy,
            verticalAccuracy: 5,
            course: course,
            courseAccuracy: 5,
            speed: speed,
            speedAccuracy: 1,
            timestamp: time
        )
    }
}

@MainActor
final class TestClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

struct TestFetchError: Error {}

@MainActor
final class FakeFetcher: RouteFetching {
    struct Call {
        let origin: CLLocationCoordinate2D
        let destination: CLLocationCoordinate2D
        let alternates: Bool
        let preferences: RoutePreferences
    }

    private(set) var calls: [Call] = []
    var fails = false
    var error: Error = TestFetchError()
    /// How long Apple takes to say anything, in real time.
    var delay: Duration?
    var onCall: (() -> Void)?
    var respond: (CLLocationCoordinate2D, CLLocationCoordinate2D) -> [FetchedRoute] = { origin, destination in
        [DriveTestRoad.fetched(from: origin, to: destination)]
    }

    func routes(
        from origin: CLLocationCoordinate2D,
        to destination: CLLocationCoordinate2D,
        preferences: RoutePreferences,
        alternates: Bool
    ) async throws -> [FetchedRoute] {
        calls.append(Call(origin: origin, destination: destination, alternates: alternates, preferences: preferences))
        onCall?()
        if let delay { try await Task.sleep(for: delay) }
        if fails { throw error }
        return respond(origin, destination)
    }

    private(set) var detours: [[CLLocationCoordinate2D]] = []
    var detoursFail = false

    func route(through points: [CLLocationCoordinate2D], preferences: RoutePreferences) async throws -> DirectionsRoute {
        detours.append(points)
        if fails || detoursFail { throw TestFetchError() }
        let distance = RouteGeometry.cumulativeDistances(points).last ?? 0
        return DirectionsRoute(
            encodedPolyline: PolylineEncoder.encode(points, precision: 6),
            distance: distance, duration: distance / 13, legs: []
        )
    }
}

@MainActor
final class FakeLocation: DriveLocationSource {
    var currentLocation: CLLocation?
    var onFix: ((CLLocation) -> Void)?
    var state = LocationHealth.ok
    var now: () -> Date = Date.init
    private(set) var navigationMode = false
    private(set) var waits: [(accuracy: CLLocationAccuracy, seconds: TimeInterval)] = []
    private(set) var permissionRequests = 0
    /// Runs while a start waits for a position.
    var onWait: (() -> Void)?

    func freshLocation(
        maxAge: TimeInterval, maxAccuracy: CLLocationAccuracy, timeout: TimeInterval
    ) async -> CLLocation? {
        onWait?()
        waits.append((maxAccuracy, timeout))
        guard let fix = currentLocation, fix.horizontalAccuracy <= maxAccuracy,
              now().timeIntervalSince(fix.timestamp) <= maxAge else { return nil }
        return fix
    }
    func health(now: Date) -> LocationHealth { state }
    var accessProblem: LocationProblem?
    var wasNeverAsked = true
    func requestPermission() {
        permissionRequests += 1
        wasNeverAsked = false
    }
    func startUpdating() {}
    private(set) var isEased = false
    private(set) var timesSwitchedOff = 0
    func enableNavigationMode() {
        navigationMode = true
        isEased = false
    }
    func easeNavigationMode() {
        navigationMode = true
        isEased = true
    }
    func disableNavigationMode() {
        timesSwitchedOff += 1
        navigationMode = false
        isEased = false
    }
}

@MainActor
final class FakeWiring: DriveEngineWiring {
    private(set) var wired = 0
    private(set) var rewarmed = 0
    private(set) var cancelled = 0
    func wire(_ engine: NavigationEngine, savedRouteID: UUID?) { wired += 1 }
    func rewarm(_ engine: NavigationEngine) { rewarmed += 1 }
    func cancel() { cancelled += 1 }
}

@MainActor
final class FakeArchive: DriveArchiving {
    private(set) var snapshot: DriveSnapshot?

    func save(_ snapshot: DriveSnapshot) { self.snapshot = snapshot }
    func touch(lastFixAt: Date) { snapshot?.lastFixAt = lastFixAt }
    func load() -> DriveSnapshot? { snapshot }
    func clear() { snapshot = nil }
}

@MainActor
final class FakeStore: DriveDataStore {
    var commute: CommuteStart?
    var commuteRequests: [(id: UUID?, direction: CommuteDirection?, location: CLLocation?)] = []
    private(set) var departures: [(direction: CommuteDirection, start: Date)] = []
    var wantsRoute = false
    var isPaused = false
    var zoneList: [ZoneSnapshot] = []
    var savedPlans: [UUID: RoutePlan] = [:]
    var legs: [TripLeg] = []
    var legIndex = 0
    var pausedTrips = 0
    var usual: TimeInterval?
    /// Usual times known for single saved routes; `usual` stands for the rest.
    var usualByRoute: [UUID: TimeInterval] = [:]
    private(set) var usualStarts: [CLLocationCoordinate2D] = []

    func commuteStart(id: UUID?, direction: CommuteDirection?, location: CLLocation?, now: Date) -> CommuteStart? {
        commuteRequests.append((id, direction, location))
        return commute
    }
    func areCommutesPaused() -> Bool { isPaused }
    var aroundPlan: RoutePlan?
    var aroundOffer: WayAroundOffer?
    private(set) var aroundAnswers: [Bool] = []
    func noteWaysAround(
        routeID: UUID, points: [GPSPoint], context: DriveContext, now: Date, mayAsk: Bool
    ) -> WayAroundOffer? { mayAsk ? aroundOffer : nil }
    func planAround(
        routeID: UUID, event: OffRouteEvent, context: DriveContext, now: Date, except followed: Set<UUID>
    ) -> (plan: RoutePlan, wayID: UUID)? {
        guard let aroundPlan, !followed.contains(aroundWay) else { return nil }
        return (plan: aroundPlan, wayID: aroundWay)
    }
    let aroundWay = UUID()
    func answerWayAround(_ offer: WayAroundOffer, takesIt: Bool) { aroundAnswers.append(takesIt) }
    private(set) var begun: [CommuteDirection] = []
    private(set) var endings: [CommuteDriveEnd] = []
    func commuteDriveBegan(commuteID: UUID, direction: CommuteDirection) { begun.append(direction) }
    func commuteDriveEnded(_ drive: CommuteDriveEnd) { endings.append(drive) }
    func logDeparture(commuteID: UUID, direction: CommuteDirection, startedAt start: Date) {
        departures.append((direction, start))
    }
    private(set) var offeredDetours: [ZoneDetour?] = []
    func offersRouteSave(
        points: [GPSPoint], recordID: UUID, commuteID: UUID, direction: CommuteDirection, detour: ZoneDetour?, now: Date
    ) -> Bool {
        offeredDetours.append(detour)
        return wantsRoute
    }
    func zones(for context: DriveContext, routeID: UUID?) -> ZoneAvoidanceService {
        ZoneAvoidanceService(zones: zoneList)
    }
    var places: [CLLocationCoordinate2D] = []
    func parkingPlaces() -> [CLLocationCoordinate2D] { places }
    func usualSeconds(
        commuteID: UUID, direction: CommuteDirection, routeID: UUID?,
        startingAt start: CLLocationCoordinate2D, now: Date
    ) -> TimeInterval? {
        usualStarts.append(start)
        return routeID.flatMap { usualByRoute[$0] } ?? usual
    }
    func savedPlan(routeID: UUID) -> RoutePlan? { savedPlans[routeID] }
    var others: [SavedLine] = []
    func otherRoutes(for context: DriveContext, than routeID: UUID?) -> [SavedLine] {
        others.filter { $0.id != routeID }
    }
    var routesNeedingTurns: Set<UUID> = []
    private(set) var roadTurns: [UUID: [Maneuver]] = [:]
    func needsRoadTurns(routeID: UUID) -> Bool { routesNeedingTurns.contains(routeID) }
    func saveRoadTurns(_ turns: [Maneuver], routeID: UUID) {
        roadTurns[routeID] = turns
        routesNeedingTurns.remove(routeID)
    }
    var avoids = RoutePreferences(avoidsTolls: false, avoidsHighways: false)
    func preferences(commuteID: UUID?) -> RoutePreferences { avoids }
    private(set) var startedLegs = 0
    func nextTripLeg(id: UUID) -> TripLeg? {
        legIndex = 0
        return legs.first
    }
    func tripLegStarted(id: UUID, now: Date) { startedLegs += 1 }
    func currentTripLeg(id: UUID) -> TripLeg? {
        legIndex < legs.count ? legs[legIndex] : nil
    }
    func followingTripLeg(id: UUID) -> TripLeg? {
        legIndex + 1 < legs.count ? legs[legIndex + 1] : nil
    }
    func arriveAtTripStop(tripID: UUID, now: Date) -> TripArrivalResult {
        guard legIndex < legs.count else { return .tripMissing }
        let name = legs[legIndex].context.destinationName
        legIndex += 1
        guard legIndex < legs.count else { return .completed(arrivedStopName: name) }
        return .nextLeg(arrivedStopName: name, next: legs[legIndex])
    }
    func pauseTrip(id: UUID, now: Date) { pausedTrips += 1 }
    private(set) var undoneTrips = 0
    func undoTripStart(id: UUID) { undoneTrips += 1 }
    func models(for context: DriveContext) -> (commute: Commute?, trip: Trip?) { (nil, nil) }
    let zoneLines = ZoneLineMemory(defaults: UserDefaults(suiteName: "zone-lines-\(UUID().uuidString)")!)
}

/// Holds no roads until `load`, then the same ones everywhere.
@MainActor
final class FakeRoads: DriveRoadSource {
    private var graph: RoadGraph?
    private var matcher = LiveRoadMatcher()
    private(set) var loadedTiles: Set<RoadTile> = []
    private(set) var followed: [[CLLocationCoordinate2D]] = []
    private(set) var stops = 0
    private(set) var fixes = 0
    /// False when the roads around the car do not reach a way back.
    var findsWayBack = true

    func load(_ graph: RoadGraph, along line: [CLLocationCoordinate2D]) {
        self.graph = graph
        loadedTiles = RoadBand.tiles(along: line, withEnds: true)
    }

    func follow(_ line: [CLLocationCoordinate2D]) { followed.append(line) }

    func stop() {
        stops += 1
        matcher.reset()
    }

    func position(for location: CLLocation) -> RoadPosition? {
        fixes += 1
        guard let graph else { return nil }
        return matcher.update(RoadFix(
            coordinate: location.coordinate, accuracy: location.horizontalAccuracy, timestamp: location.timestamp,
            speed: location.speed >= 0 ? location.speed : nil, course: location.course >= 0 ? location.course : nil
        ), on: graph)
    }

    func roads(near coordinate: CLLocationCoordinate2D, radiusMeters: Double) -> RoadGraph? { graph }
    func roads(along line: [CLLocationCoordinate2D], download: Bool) async -> RoadGraph? { graph }

    func cachedRoads(
        near coordinate: CLLocationCoordinate2D, along route: [CLLocationCoordinate2D]
    ) async -> CachedRoads? {
        findsWayBack ? graph.map { CachedRoads(graph: $0, covers: { _ in true }) } : nil
    }
}

@MainActor
final class DriveHarness {
    let roads = FakeRoads()
    /// Road files for finding whole routes on the phone; empty until a test saves some.
    let savedRoads: URL
    let clock = TestClock()
    let location = FakeLocation()
    let fetcher = FakeFetcher()
    let store = FakeStore()
    let wiring = FakeWiring()
    let archive: FakeArchive
    let container: ModelContainer
    /// An empty store standing in for saved data that would not open; gone with the next launch.
    let storeIsTemporary: Bool
    let traceDirectory: URL
    let motion = RoadFixtureMotionSource()
    let traces: DriveTraceStore
    /// What guidance itself says; `spoken` is what the session says.
    let guidanceSpeech = RecordingSpeech()
    let mirror = NavigationStateManager()
    let commuteStarts = PendingCommuteStartStore()
    let uiRoutes = PendingUIRouteStore()
    var isPhoneLocked = false
    var isInTunnel = false
    var networkReturns = 0
    var isConnected = true

    /// Apple's live time along the route ahead; nil when it gives none.
    var liveSeconds: TimeInterval?
    private(set) var liveAsks: [(at: Date, line: [CLLocationCoordinate2D])] = []

    private(set) var isHushed = false
    var isCharging = true
    var emergencyIsOpen = false
    private(set) var spoken: [String] = []
    private(set) var haptics: [HapticEvent] = []
    private(set) var screenAwake: [Bool] = []
    private(set) var activity: [String] = []
    private(set) var activityUpdates = 0
    private(set) var usualDelta: Int?
    private(set) var routeSavePrompts: [UUID] = []
    private(set) var cancelledPrompts = 0
    var voiceIsStillOff = false
    private(set) var remindersAskedFor: [Bool] = []
    private(set) var clearedAlerts: [UUID] = []
    private(set) var waysBack: [CommuteDirection] = []
    private(set) var reportedCameras: [(kind: CameraReportKind, heading: Double?)] = []

    var isOnScreen = true
    /// Runs after each wait, with the clock moved on.
    var onSleep: (() -> Void)?

    private(set) var session: DriveSession!

    /// `relaunching` is the app after a kill: the same files and store, everything else new.
    init(relaunching killed: DriveHarness? = nil, storeIsTemporary: Bool = false) {
        archive = killed?.archive ?? FakeArchive()
        traceDirectory = killed?.traceDirectory ?? temporaryDirectory()
        savedRoads = killed?.savedRoads ?? temporaryDirectory()
        let isLost = killed?.storeIsTemporary == true || storeIsTemporary
        self.storeIsTemporary = storeIsTemporary
        container = (isLost ? nil : killed?.container) ?? (try! ModelContainer(
            for: ModelStoreLocator.schema,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        ))
        traces = DriveTraceStore(directory: traceDirectory, motionSource: motion)
        let clock = self.clock
        let guidanceSpeech = self.guidanceSpeech
        location.now = { clock.now }
        session = DriveSession(DriveSession.Dependencies(
            location: location,
            fetcher: fetcher,
            store: store,
            wiring: wiring,
            archive: archive,
            recorder: DriveRecorder(trace: traces, container: container, storeIsTemporary: storeIsTemporary),
            // A request still waiting can keep the drive alive after the test let go of the harness.
            activity: DriveActivity(
                start: { [weak self] name, _, _ in self?.activity.append("start:\(name)") },
                update: { [weak self] _, delta in
                    self?.activityUpdates += 1
                    self?.usualDelta = delta
                },
                hold: { [weak self] _ in self?.activity.append("hold") },
                end: { [weak self] reason in self?.activity.append("end:\(reason)") },
                holdArrived: { [weak self] _ in self?.activity.append("arrived") }
            ),
            effects: DriveEffects(
                speak: { [weak self] in self?.spoken.append($0) },
                haptic: { [weak self] in self?.haptics.append($0) },
                keepScreenAwake: { [weak self] in self?.screenAwake.append($0) },
                scheduleRouteSavePrompt: { [weak self] _, id in self?.routeSavePrompts.append(id) },
                cancelRouteSavePrompt: { [weak self] in self?.cancelledPrompts += 1 },
                clearCommuteAlerts: { [weak self] in self?.clearedAlerts.append($0) },
                showWayBack: { [weak self] _, direction in self?.waysBack.append(direction) },
                reportCamera: { [weak self] kind, _, heading in
                    guard let self else { return nil }
                    self.reportedCameras.append((kind, heading))
                    return "report-\(self.reportedCameras.count)"
                },
                now: { clock.now },
                sleep: { [weak self] duration in
                    clock.advance(Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18)
                    self?.onSleep?()
                },
                remindsVoiceIsOff: { [unowned self] isSavedCommute in
                    self.remindersAskedFor.append(isSavedCommute)
                    return self.voiceIsStillOff
                },
                isOnScreen: { [weak self] in self?.isOnScreen ?? true },
                isPhoneLocked: { [weak self] in self?.isPhoneLocked ?? false },
                isInTunnel: { [weak self] in self?.isInTunnel ?? false },
                hush: { [weak self] in self?.isHushed = $0 },
                isCharging: { [weak self] in self?.isCharging ?? true },
                emergencyIsOpen: { [weak self] in self?.emergencyIsOpen ?? false }
            ),
            mirror: mirror,
            commuteStarts: commuteStarts,
            uiRoutes: uiRoutes,
            roads: roads,
            phoneRoutes: PhoneRouteFinder(directory: savedRoads),
            liveTime: { [weak self] _, line in
                guard let self else { return nil }
                self.liveAsks.append((clock.now, line))
                return self.liveSeconds
            },
            makeEngine: { NavigationEngine(speech: guidanceSpeech, clock: { clock.now }) },
            network: DriveNetwork(
                returns: { [weak self] in self?.networkReturns ?? 0 }, isConnected: { [weak self] in self?.isConnected ?? true }
            )
        ))
    }

    /// Drives in the store, oldest first.
    var records: [DriveRecord] {
        (try? container.mainContext.fetch(FetchDescriptor<DriveRecord>(sortBy: [SortDescriptor(\.startedAt)]))) ?? []
    }

    var traceFiles: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: traceDirectory.path)) ?? []
    }

    var engine: NavigationEngine { session.drive!.engine }

    func commuteContext(lengthMeters: Double = 10_000) -> DriveContext {
        DriveContext(
            commuteID: UUID(), direction: .originToDestination, tripID: nil, leg: nil,
            destinationName: "Work", destination: DriveTestRoad.point(east: lengthMeters),
            origin: DriveTestRoad.point(east: 0), preferences: nil
        )
    }

    func useSavedCommute(lengthMeters: Double = 10_000) {
        store.commute = CommuteStart(
            context: commuteContext(lengthMeters: lengthMeters),
            address: nil,
            savedPlan: DriveTestRoad.savedPlan(lengthMeters: lengthMeters),
            skipsPreview: true,
            preferences: RoutePreferences(avoidsTolls: false, avoidsHighways: false)
        )
    }

    /// A started commute on the saved road, with another saved route beside it.
    static func withOtherRoute(add: (DriveHarness) -> UUID) async -> DriveHarness {
        let h = DriveHarness()
        h.useSavedCommute()
        _ = add(h)
        _ = await h.session.start(.commute(id: UUID(), direction: .originToDestination))
        return h
    }

    func placeFreshFix(east meters: Double = 0) {
        location.currentLocation = DriveTestRoad.fix(east: meters, speed: 0, at: clock.now)
    }

    /// Drives east one fix a second, 13 m apart, feeding the session directly.
    func drive(from start: Double, to end: Double, north: Double = 0, speed: Double = 13) {
        var east = start
        while east <= end {
            clock.advance(1)
            session.ingest(DriveTestRoad.fix(east: east, north: north, speed: speed, at: clock.now))
            east += speed
        }
    }

    /// Stands at one place with the app looking after the drive, as it does once a second.
    func stand(at east: Double, north: Double = 0, seconds: Double, every step: Double = 5) {
        var passed = 0.0
        while passed < seconds {
            clock.advance(step)
            passed += step
            session.ingest(DriveTestRoad.fix(east: east, north: north, speed: 0, at: clock.now))
            session.housekeep()
        }
    }

    /// Time passes without a position, as in a garage.
    func wait(_ seconds: Double) {
        clock.advance(seconds)
        session.housekeep()
    }

    func arrive(lengthMeters: Double = 10_000) {
        clock.advance(1)
        session.ingest(DriveTestRoad.fix(east: lengthMeters - 5, speed: 3, at: clock.now))
    }
}

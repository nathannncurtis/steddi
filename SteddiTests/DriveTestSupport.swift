import Foundation
import CoreLocation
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
        return FetchedRoute(
            polyline: [origin, destination],
            steps: [
                NavStep(instruction: "", distance: 0, coordinate: origin, maneuverSymbol: "arrow.up"),
                NavStep(instruction: instruction, distance: distance, coordinate: origin, maneuverSymbol: "arrow.turn.up.right"),
                NavStep(instruction: "Arrive at your destination", distance: 0, coordinate: destination, maneuverSymbol: "flag.fill"),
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
        if fails { throw TestFetchError() }
        return respond(origin, destination)
    }
}

@MainActor
final class FakeLocation: DriveLocationSource {
    var currentLocation: CLLocation?
    private(set) var handler: ((CLLocation) -> Void)?
    private(set) var navigationMode = false
    private(set) var permissionRequests = 0

    func observeFixes(_ handler: @escaping (CLLocation) -> Void) { self.handler = handler }
    func requestPermission() { permissionRequests += 1 }
    func startUpdating() {}
    func enableNavigationMode() { navigationMode = true }
    func disableNavigationMode() { navigationMode = false }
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
    private(set) var trace: [GPSPoint] = []

    func save(_ snapshot: DriveSnapshot) { self.snapshot = snapshot }
    func appendTrace(_ newPoints: [GPSPoint], lastFixAt: Date) {
        trace += newPoints
        snapshot?.lastFixAt = lastFixAt
    }
    func load() -> (snapshot: DriveSnapshot, trace: [GPSPoint])? {
        snapshot.map { ($0, trace) }
    }
    func clear() {
        snapshot = nil
        trace = []
    }
}

@MainActor
final class FakeStore: DriveDataStore {
    var commute: CommuteStart?
    var commuteRequests: [(id: UUID?, direction: CommuteDirection?, location: CLLocation?)] = []
    var loggedStarts = 0
    var preferredRouteExists = true
    var savedPlans: [UUID: RoutePlan] = [:]
    var legs: [TripLeg] = []
    var legIndex = 0
    var pausedTrips = 0
    private(set) var savedDrives: [EndedDrive] = []

    func commuteStart(id: UUID?, direction: CommuteDirection?, location: CLLocation?, now: Date) -> CommuteStart? {
        commuteRequests.append((id, direction, location))
        return commute
    }
    func logCommuteStart(commuteID: UUID, direction: CommuteDirection) { loggedStarts += 1 }
    func hasPreferredRoute(commuteID: UUID, direction: CommuteDirection) -> Bool { preferredRouteExists }
    func commuteName(id: UUID) -> String? { "Work" }
    func savedPlan(routeID: UUID) -> RoutePlan? { savedPlans[routeID] }
    func preferences(commuteID: UUID?) -> RoutePreferences {
        RoutePreferences(avoidsTolls: false, avoidsHighways: false)
    }
    func beginTrip(id: UUID, now: Date) -> TripLeg? {
        legIndex = 0
        return legs.first
    }
    func currentTripLeg(id: UUID) -> TripLeg? {
        legIndex < legs.count ? legs[legIndex] : nil
    }
    func arriveAtTripStop(tripID: UUID, now: Date) -> TripArrivalResult {
        guard legIndex < legs.count else { return .tripMissing }
        let name = legs[legIndex].context.destinationName
        legIndex += 1
        guard legIndex < legs.count else { return .completed(arrivedStopName: name) }
        return .nextLeg(arrivedStopName: name, next: legs[legIndex])
    }
    func pauseTrip(id: UUID, now: Date) { pausedTrips += 1 }
    func saveDrive(_ drive: EndedDrive) -> UUID? {
        guard drive.points.count >= 2 else { return nil }
        savedDrives.append(drive)
        return drive.id
    }
    func models(for context: DriveContext) -> (commute: Commute?, trip: Trip?) { (nil, nil) }
}

@MainActor
final class DriveHarness {
    let clock = TestClock()
    let location = FakeLocation()
    let fetcher = FakeFetcher()
    let store = FakeStore()
    let wiring = FakeWiring()
    let archive: FakeArchive
    let mirror = NavigationStateManager()
    let commuteStarts = PendingCommuteStartStore()
    let uiRoutes = PendingUIRouteStore()

    private(set) var spoken: [String] = []
    private(set) var haptics: [HapticEvent] = []
    private(set) var screenAwake: [Bool] = []
    private(set) var activity: [String] = []
    private(set) var routeSavePrompts = 0

    private(set) var session: DriveSession!

    init(archive: FakeArchive? = nil) {
        let archive = archive ?? FakeArchive()
        self.archive = archive
        let clock = self.clock
        session = DriveSession(DriveSession.Dependencies(
            location: location,
            fetcher: fetcher,
            store: store,
            wiring: wiring,
            archive: archive,
            activity: DriveActivity(
                start: { [unowned self] name, _, _ in self.activity.append("start:\(name)") },
                update: { _, _ in },
                end: { [unowned self] reason in self.activity.append("end:\(reason)") }
            ),
            effects: DriveEffects(
                speak: { [unowned self] in self.spoken.append($0) },
                haptic: { [unowned self] in self.haptics.append($0) },
                keepScreenAwake: { [unowned self] in self.screenAwake.append($0) },
                scheduleRouteSavePrompt: { [unowned self] _, _ in self.routeSavePrompts += 1 },
                now: { clock.now },
                sleep: { duration in
                    clock.advance(Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18)
                }
            ),
            mirror: mirror,
            commuteStarts: commuteStarts,
            uiRoutes: uiRoutes
        ))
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

    func arrive(lengthMeters: Double = 10_000) {
        clock.advance(1)
        session.ingest(DriveTestRoad.fix(east: lengthMeters - 5, speed: 3, at: clock.now))
    }
}

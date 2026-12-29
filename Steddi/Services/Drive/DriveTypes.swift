import Foundation
import CoreLocation
import MapKit

struct RoutePlan {
    enum Kind: Equatable {
        case saved(routeID: UUID?)
        case adhoc
    }

    var kind: Kind
    var polyline: [CLLocationCoordinate2D]
    var steps: [NavStep]
    var expectedTravelTime: TimeInterval?
    var mkRoute: MKRoute?

    var isSaved: Bool {
        if case .saved = kind { return true }
        return false
    }

    var savedRouteID: UUID? {
        if case .saved(let id) = kind { return id }
        return nil
    }

    var destination: CLLocationCoordinate2D? { polyline.last }
}

struct FetchedRoute {
    var polyline: [CLLocationCoordinate2D]
    var steps: [NavStep]
    var expectedTravelTime: TimeInterval
    var distance: Double
    var name: String
    var mkRoute: MKRoute?

    var beginsWithUTurn: Bool {
        steps.prefix(2).contains { $0.instruction.lowercased().contains("u-turn") }
    }

    var adhocPlan: RoutePlan {
        RoutePlan(kind: .adhoc, polyline: polyline, steps: steps, expectedTravelTime: nil, mkRoute: mkRoute)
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
    let startedAt: Date
}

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
}

enum DriveStartFailure: Equatable {
    case noLocation
    case noRoute
    case notFound
}

enum DriveStartOutcome {
    case started
    case needsPreview(DrivePreview)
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
    case tripCompleted
    case tripPaused
    case tripDeleted
    case systemCancelled
}

enum DrivePhase: Equatable {
    case idle
    case routing
    case active
    case arrived
    case betweenLegs
}

enum GuidanceStatus: Equatable {
    case onRoute
    case offRoute
    case rerouting
}

struct EndedDrive: Identifiable {
    let id: UUID
    var points: [GPSPoint]
    var commuteID: UUID?
    var direction: CommuteDirection?
    var routeID: UUID?
    var completed: Bool
    var startedAt: Date
    var endedAt: Date
    var movingDurationSeconds: TimeInterval
    var endCoordinate: CLLocationCoordinate2D?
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
    case legHandoff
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
}

@MainActor
protocol RouteFetching: AnyObject {
    func routes(
        from origin: CLLocationCoordinate2D,
        to destination: CLLocationCoordinate2D,
        preferences: RoutePreferences,
        alternates: Bool
    ) async throws -> [FetchedRoute]
}

@MainActor
protocol DriveLocationSource: AnyObject {
    var currentLocation: CLLocation? { get }
    func observeFixes(_ handler: @escaping (CLLocation) -> Void)
    func requestPermission()
    func startUpdating()
    func enableNavigationMode()
    func disableNavigationMode()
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
    func appendTrace(_ newPoints: [GPSPoint], lastFixAt: Date)
    func load() -> (snapshot: DriveSnapshot, trace: [GPSPoint])?
    func clear()
}

@MainActor
protocol DriveDataStore: AnyObject {
    func commuteStart(id: UUID?, direction: CommuteDirection?, location: CLLocation?, now: Date) -> CommuteStart?
    func logCommuteStart(commuteID: UUID, direction: CommuteDirection)
    func hasPreferredRoute(commuteID: UUID, direction: CommuteDirection) -> Bool
    func commuteName(id: UUID) -> String?
    func savedPlan(routeID: UUID) -> RoutePlan?
    func preferences(commuteID: UUID?) -> RoutePreferences
    func beginTrip(id: UUID, now: Date) -> TripLeg?
    func currentTripLeg(id: UUID) -> TripLeg?
    func arriveAtTripStop(tripID: UUID, now: Date) -> TripArrivalResult
    func pauseTrip(id: UUID, now: Date)
    func saveDrive(_ drive: EndedDrive) -> UUID?
    func models(for context: DriveContext) -> (commute: Commute?, trip: Trip?)
}

@MainActor
struct DriveActivity {
    var start: (String, NavigationEngine, TripActivityContext?) -> Void
    var update: (NavigationEngine, Bool) -> Void
    var end: (DriveActivityEnd) -> Void
}

@MainActor
struct DriveEffects {
    var speak: (String) -> Void
    var haptic: (HapticEvent) -> Void
    var keepScreenAwake: (Bool) -> Void
    var scheduleRouteSavePrompt: (String, String) -> Void
    var now: () -> Date
    var sleep: (Duration) async -> Void
}

/// The one place a route is picked from fetched candidates, for a fresh start
/// and for a reroute to the destination.
enum DriveRouteChoice {
    static func forStart(_ routes: [FetchedRoute]) -> FetchedRoute? {
        routes.first
    }

    static func forReroute(_ routes: [FetchedRoute]) -> FetchedRoute? {
        routes.min { a, b in
            if a.beginsWithUTurn != b.beginsWithUTurn { return !a.beginsWithUTurn }
            return a.expectedTravelTime < b.expectedTravelTime
        }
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

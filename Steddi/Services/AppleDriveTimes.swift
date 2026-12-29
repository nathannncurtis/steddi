import CoreLocation
import Foundation
import MapKit

struct AppleEstimate: Sendable, Equatable {
    let seconds: TimeInterval
    let meters: Double
}

/// Drive times with live traffic, shared by the whole app so answers and the request budget are too.
///
/// Only `calculateETA` takes traffic into account; Apple documents a route's own time as "ideal
/// conditions". Routes are therefore used to see which roads Apple would take, never for a time.
actor AppleDriveTimes {
    static let shared = AppleDriveTimes()

    struct Client: Sendable {
        var estimate: @Sendable (
            _ from: CLLocationCoordinate2D, _ to: CLLocationCoordinate2D,
            _ departure: Date?, _ preferences: RoutePreferences
        ) async throws -> AppleEstimate
        var routes: @Sendable (
            _ from: CLLocationCoordinate2D, _ to: CLLocationCoordinate2D
        ) async throws -> [[CLLocationCoordinate2D]]
    }

    static let keepSeconds: TimeInterval = 90
    /// Drive times asked for one saved route, on top of the shared look at Apple's own routes.
    static let maxLegs = 5
    static let joinMeters: Double = 200
    static let farDepartureSeconds: TimeInterval = 300

    private struct Kept<Value: Sendable> {
        let at: Date
        let task: Task<Value, Error>
    }

    private let client: Client
    private let budget: AppleRequestBudget
    private let now: @Sendable () -> Date
    private var estimates: [String: Kept<AppleEstimate>] = [:]
    private var routes: [String: Kept<[[CLLocationCoordinate2D]]>] = [:]

    init(
        client: Client = .mapKit,
        budget: AppleRequestBudget = .shared,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.client = client
        self.budget = budget
        self.now = now
    }

    // MARK: - Times

    func estimate(
        from: CLLocationCoordinate2D,
        to: CLLocationCoordinate2D,
        departingIn delay: TimeInterval = 0,
        preferences: RoutePreferences
    ) async throws -> AppleEstimate {
        let time = now()
        estimates = estimates.filter { time.timeIntervalSince($0.value.at) < Self.keepSeconds }
        // Traffic a few minutes out is the traffic now, so near legs share their answers.
        let steps = (delay / Self.farDepartureSeconds).rounded(.down)
        let key = "\(Self.key(from, to));\(Int(steps));\(preferences.avoidsTolls);\(preferences.avoidsHighways)"
        if let kept = estimates[key] { return try await kept.task.value }

        let departure = steps > 0 ? time.addingTimeInterval(steps * Self.farDepartureSeconds) : nil
        let ask = client.estimate
        let task = paidTask { try await ask(from, to, departure, preferences) }
        estimates[key] = Kept(at: time, task: task)
        do {
            return try await task.value
        } catch {
            estimates[key] = nil
            throw error
        }
    }

    /// The time along `line` itself, or nil when Apple can't be held to its roads.
    func seconds(
        from origin: CLLocationCoordinate2D,
        along line: [CLLocationCoordinate2D]
    ) async throws -> TimeInterval? {
        let line = RouteGeometry.removeSpikes(line)
        guard line.count >= 2, let end = line.last else { return nil }
        let measured = DriveLine(line)
        var total: TimeInterval = 0

        let joinsHere = RouteGeometry.haversineDistance(from: origin, to: line[0]) <= Self.joinMeters
        if !joinsHere {
            total += try await estimate(from: origin, to: line[0], preferences: .anyRoad).seconds
        }

        // Asked from the driver's own position, so every saved route of one check shares the answer.
        let choices = try await applesRoutes(from: joinsHere ? origin : line[0], to: end)
        var anchors = [0.0] + measured.anchors(against: choices, limit: Self.maxLegs - 2) + [measured.length]
        var asked = 0
        var leg = 0
        while leg < anchors.count - 1 {
            guard asked < Self.maxLegs else { return nil }
            asked += 1
            let answer = try await estimate(
                from: measured.point(at: anchors[leg]),
                to: measured.point(at: anchors[leg + 1]),
                departingIn: total,
                preferences: .anyRoad
            )
            let own = anchors[leg + 1] - anchors[leg]
            if Self.isSameLength(answer.meters, own) {
                total += answer.seconds
                leg += 1
            } else {
                // Apple went another way: hold it to the middle of this leg.
                anchors.insert(measured.straightSpot(between: anchors[leg], and: anchors[leg + 1]), at: leg + 1)
            }
        }
        return total
    }

    static func isSameLength(_ apple: Double, _ own: Double) -> Bool {
        abs(apple - own) <= max(150, own * 0.03)
    }

    // MARK: - Requests

    private func applesRoutes(
        from: CLLocationCoordinate2D, to: CLLocationCoordinate2D
    ) async throws -> [[CLLocationCoordinate2D]] {
        let time = now()
        routes = routes.filter { time.timeIntervalSince($0.value.at) < Self.keepSeconds }
        let key = Self.key(from, to)
        if let kept = routes[key] { return try await kept.task.value }
        let ask = client.routes
        let task = paidTask { try await ask(from, to) }
        routes[key] = Kept(at: time, task: task)
        do {
            return try await task.value
        } catch {
            routes[key] = nil
            throw error
        }
    }

    private func paidTask<Value: Sendable>(_ work: @escaping @Sendable () async throws -> Value) -> Task<Value, Error> {
        let budget = self.budget
        return Task {
            try await budget.spend()
            do {
                return try await work()
            } catch let error as MKError where error.code == .loadingThrottled {
                await budget.rest()
                throw error
            }
        }
    }

    private static func key(_ from: CLLocationCoordinate2D, _ to: CLLocationCoordinate2D) -> String {
        String(format: "%.4f,%.4f;%.4f,%.4f", from.latitude, from.longitude, to.latitude, to.longitude)
    }
}

extension RoutePreferences {
    /// For a saved route, whose roads are already chosen.
    static let anyRoad = RoutePreferences(avoidsTolls: false, avoidsHighways: false)
}

extension AppleDriveTimes.Client {
    static let mapKit = Self(
        estimate: { from, to, departure, preferences in
            let request = driveRequest(from, to)
            request.departureDate = departure
            preferences.apply(to: request)
            let answer = try await MKDirections(request: request).calculateETA()
            return AppleEstimate(seconds: answer.expectedTravelTime, meters: answer.distance)
        },
        routes: { from, to in
            let request = driveRequest(from, to)
            request.requestsAlternateRoutes = true
            return try await MKDirections(request: request).calculate().routes
                .sorted { $0.expectedTravelTime < $1.expectedTravelTime }
                .map(\.polyline)
                .map { polyline in
                    var line = [CLLocationCoordinate2D](
                        repeating: kCLLocationCoordinate2DInvalid, count: polyline.pointCount
                    )
                    polyline.getCoordinates(&line, range: NSRange(location: 0, length: polyline.pointCount))
                    return line
                }
        }
    )
}

private func driveRequest(
    _ from: CLLocationCoordinate2D, _ to: CLLocationCoordinate2D
) -> MKDirections.Request {
    let request = MKDirections.Request()
    request.source = MKMapItem(location: CLLocation(latitude: from.latitude, longitude: from.longitude), address: nil)
    request.destination = MKMapItem(location: CLLocation(latitude: to.latitude, longitude: to.longitude), address: nil)
    request.transportType = .automobile
    return request
}

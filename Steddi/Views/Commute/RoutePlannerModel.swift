import Foundation
import CoreLocation
import Observation
import SwiftData

/// State of one planning session. Only the newest request may set the route, and only a finished one can be saved.
@Observable
@MainActor
final class RoutePlannerModel {
    struct Plan {
        let origin: CLLocationCoordinate2D
        let destination: CLLocationCoordinate2D
        let waypoints: [CLLocationCoordinate2D]
        let preferences: RoutePreferences
    }

    typealias Router = @MainActor (Plan) async throws -> DirectionsRoute

    private(set) var direction: CommuteDirection = .originToDestination
    private(set) var waypoints: [CLLocationCoordinate2D] = []
    private(set) var route: DirectionsRoute?
    private(set) var isCalculating = false
    private(set) var message: String?
    /// Names the no-go zones the planned route runs through.
    private(set) var zoneWarning: String?
    private(set) var savedRoute: Route?

    /// What can clear `message`; nil when nothing on this card can.
    enum Remedy: Equatable {
        case retry
        case pick(CommuteEnd)
    }
    private(set) var remedy: Remedy?

    @ObservationIgnored let commute: Commute
    @ObservationIgnored private let router: Router
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var requestNumber = 0
    /// The last drawn line orders new points while its replacement is still loading.
    @ObservationIgnored private var orderingLine: [CLLocationCoordinate2D] = []
    @ObservationIgnored private var earlierWaypoints: [[CLLocationCoordinate2D]] = []

    init(commute: Commute, router: @escaping Router = RoutePlannerModel.liveRoute) {
        self.commute = commute
        self.router = router
    }

    var start: PinnedLocation? { commute.startPlace(for: direction) }
    var target: PinnedLocation? { commute.targetPlace(for: direction) }
    var canSave: Bool { route != nil && !isCalculating }

    func flipDirection() {
        direction = direction == .originToDestination ? .destinationToOrigin : .originToDestination
        waypoints = []
        earlierWaypoints = []
        orderingLine = []
        calculate()
    }

    /// Adds a point where it falls along the current line, not after the points already placed.
    func addWaypoint(_ coordinate: CLLocationCoordinate2D) {
        earlierWaypoints.append(waypoints)
        waypoints.insert(coordinate, at: Self.insertionIndex(of: coordinate, among: waypoints, along: orderingLine))
        calculate()
    }

    func undoWaypoint() {
        guard let previous = earlierWaypoints.popLast() else { return }
        waypoints = previous
        calculate()
    }

    @discardableResult
    func calculate() -> Task<Void, Never>? {
        task?.cancel()
        requestNumber += 1
        route = nil
        message = nil
        remedy = nil
        zoneWarning = nil
        guard let start, let target else {
            isCalculating = false
            let missing: CommuteEnd = commute.origin == nil ? .origin : .destination
            message = missing == .origin
                ? "This commute has no origin. Pick one to plan a route."
                : "This commute has no destination. Pick one to plan a route."
            remedy = .pick(missing)
            return nil
        }

        isCalculating = true
        let number = requestNumber
        let direction = self.direction
        let router = self.router
        let plan = Plan(
            origin: start.coordinate,
            destination: target.coordinate,
            waypoints: waypoints,
            preferences: .resolve(commute: commute)
        )
        let running = Task { [weak self] in
            let result: DirectionsRoute?
            do { result = try await router(plan) } catch { result = nil }
            self?.finish(number, with: result, direction: direction)
        }
        task = running
        return running
    }

    /// Returns false, with a message set, when the route could not be saved.
    func save(name: String, preferred: Bool, in context: ModelContext) -> Bool {
        guard canSave, let route else { return false }
        let others = commute.orderedRoutes(for: direction)
        let saved = Route(
            rank: preferred ? 0 : others.count,
            encodedPolyline: route.encodedPolyline,
            name: name.isEmpty ? nil : name,
            distanceMeters: route.distance,
            typicalDurationSeconds: route.duration,
            source: .planned,
            direction: direction
        )
        saved.encodedSteps = Route.encodeSteps(route.legs.flatMap(\.steps))
        context.insert(saved)
        if preferred { for other in others { other.rank += 1 } }
        saved.commute = commute
        if commute.routes == nil { commute.routes = [] }
        commute.routes?.append(saved)
        do {
            try context.save()
            savedRoute = saved
            return true
        } catch {
            if preferred { for other in others { other.rank -= 1 } }
            commute.routes?.removeAll { $0.id == saved.id }
            context.delete(saved)
            message = "The route couldn't be saved. Tap Save to try again."
            return false
        }
    }

    private func finish(_ number: Int, with result: DirectionsRoute?, direction: CommuteDirection) {
        guard number == requestNumber else { return }
        isCalculating = false
        guard let result else {
            message = waypoints.isEmpty
                ? "Couldn't get a route. Check your connection and try again."
                : "Couldn't get a route through your points. Check your connection, or undo the last point."
            remedy = .retry
            return
        }
        let line = PolylineEncoder.decode(result.encodedPolyline, precision: 6)
        guard line.count >= 2, let first = line.first, let last = line.last else {
            message = "Couldn't get a route. Check your connection and try again."
            remedy = .retry
            return
        }
        switch CommuteRouteCheck.verdict(from: first, to: last, commute: commute, direction: direction) {
        case .complete, .tooShort:
            route = result
            orderingLine = line
            zoneWarning = warning(on: ZoneCandidate(coordinates: line, duration: result.duration))
        case .startsElsewhere(let place):
            reportUnreachable(place, at: .start(of: direction))
        case .endsShort(let place, _):
            reportUnreachable(place, at: CommuteEnd.start(of: direction).other)
        }
    }

    /// At the hours the commute leaves. A route being planned has no zones of its own yet.
    private func warning(on line: ZoneCandidate) -> String? {
        guard let context = commute.modelContext else { return nil }
        return ZoneAvoidanceService(in: context)
            .validate(line, timing: .planning(commute: commute, direction: direction)).warning
    }

    private func reportUnreachable(_ place: String, at end: CommuteEnd) {
        message = "No road reaches \(place). Pick a place closer to a road."
        remedy = .pick(end)
    }

    /// Fills the end the planner asked for, then plans with it.
    func pick(_ place: PickedPlace, for end: CommuteEnd, in context: ModelContext) {
        if let other = commute.place(at: end.other), place.isSameSpot(as: other.coordinate) {
            message = "\(place.name) is already the other end of this commute. Pick a different place."
            remedy = .pick(end)
            return
        }
        commute.setPlace(place.savedPlace(in: context), at: end)
        do {
            try context.save()
        } catch {
            context.rollback()
            message = "The place couldn't be saved. Pick it again."
            remedy = .pick(end)
            return
        }
        calculate()
    }

    static func insertionIndex(
        of coordinate: CLLocationCoordinate2D,
        among waypoints: [CLLocationCoordinate2D],
        along line: [CLLocationCoordinate2D]
    ) -> Int {
        guard line.count >= 2 else { return waypoints.count }
        let cumulative = RouteGeometry.cumulativeDistances(line)
        let position = { RouteGeometry.alongDistance(of: $0, polyline: line, cumulative: cumulative) }
        let new = position(coordinate)
        return waypoints.firstIndex { position($0) > new } ?? waypoints.count
    }

    static func liveRoute(_ plan: Plan) async throws -> DirectionsRoute {
        if CustomRoutingFlag.isEnabled() {
            let request = RouteRequest(
                origin: plan.origin,
                destination: plan.destination,
                waypoints: plan.waypoints,
                preferences: plan.preferences
            )
            if let generated = await RouteProviderFactory.makeSelector().generateRoute(request) {
                return generated.asDirectionsRoute()
            }
        }

        let service = DirectionsService()
        let points = [plan.origin] + plan.waypoints + [plan.destination]
        // The via-point router knows nothing of toll or highway settings, so those plans go leg by leg.
        if !plan.waypoints.isEmpty, !plan.preferences.isActive,
           let through = try? await service.fetchViaRoute(points: points) {
            return await service.withTrafficTime(through) ?? through
        }
        var legs: [DirectionsRoute] = []
        for (from, to) in zip(points, points.dropFirst()) {
            try Task.checkCancellation()
            legs.append(try await service.fetchRoute(from: from, to: to, preferences: plan.preferences))
        }
        guard let stitched = DirectionsService.stitchTrimmedLegs(legs) else { throw DirectionsError.noRoute }
        return stitched
    }
}

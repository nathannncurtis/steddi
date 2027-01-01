import Foundation
import CoreLocation
import MapKit
import SwiftData

/// A route to weigh against no-go zones.
struct ZoneCandidate: Sendable {
    let coordinates: [CLLocationCoordinate2D]
    let duration: TimeInterval

    init(coordinates: [CLLocationCoordinate2D], duration: TimeInterval) {
        self.coordinates = coordinates
        self.duration = duration
    }

    init(encodedPolyline: String, duration: TimeInterval) {
        self.init(coordinates: PolylineEncoder.decode(encodedPolyline, precision: 6), duration: duration)
    }

    init(_ route: DirectionsRoute) {
        self.init(encodedPolyline: route.encodedPolyline, duration: route.duration)
    }

    init(_ route: MKRoute) {
        let count = route.polyline.pointCount
        var coordinates = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: count)
        route.polyline.getCoordinates(&coordinates, range: NSRange(location: 0, length: count))
        self.init(coordinates: coordinates, duration: route.expectedTravelTime)
    }
}

/// The candidate to drive, with any zones it still crosses.
struct ZoneChoice: Sendable {
    let index: Int
    let validation: RouteValidationResult

    var isClear: Bool { validation.isValid }
}

/// The route to drive: a detour when one beat the candidates, otherwise the candidate at `index`.
struct ZoneRoutePlan: Sendable {
    let index: Int
    let detour: DirectionsRoute?
    let validation: RouteValidationResult

    var isClear: Bool { validation.isValid }
}

/// Picks the route that keeps out of the no-go zones applying to a trip.
struct ZoneAvoidanceService: Sendable {
    /// Fetches one route through the given points, in order.
    typealias DetourFetch = @Sendable ([CLLocationCoordinate2D]) async throws -> DirectionsRoute

    /// What it may cost to drive less of a zone around the start or the end, and what it has to save.
    static let homeZoneExtraSeconds: TimeInterval = 180
    static let homeZoneMetersSaved = 150.0

    private static let detourMargins = [300.0, 1200.0]
    // MapKit throttles at about 50 requests a minute; two rounds stay near 20.
    private static let maximumDetourRounds = 2

    let zones: [ZoneSnapshot]

    init(zones: [ZoneSnapshot]) {
        self.zones = zones
    }

    /// Zones for a trip: the global ones, unless `route` overrides them, plus the route's
    /// own. With no route chosen yet, the commute's routes in that direction supply theirs.
    @MainActor
    init(
        in context: ModelContext,
        route: Route? = nil,
        commute: Commute? = nil,
        direction: CommuteDirection? = nil
    ) {
        var applying: [NoGoZone] = []
        if route?.overridesGlobalNoGoZones != true {
            do {
                applying = try context.fetch(FetchDescriptor<NoGoZone>(predicate: #Predicate { $0.isGlobal }))
            } catch {
                print("[STEDDI-ZONES] could not load no-go zones: \(error)")
            }
        }
        if let route {
            applying += route.noGoZones ?? []
        } else if let commute {
            let routes = direction.map { commute.orderedRoutes(for: $0) } ?? commute.orderedRoutes
            applying += routes.flatMap { $0.noGoZones ?? [] }
        }
        var seen = Set<UUID>()
        self.init(zones: applying.map(\.snapshot).filter { seen.insert($0.id).inserted })
    }

    /// The line's own ends decide whether a zone is around the start or the end: the phone and the
    /// pin can both sit off the road the car uses.
    func validate(
        _ candidate: ZoneCandidate,
        timing: ZoneTiming = .now,
        calendar: Calendar = .current
    ) -> RouteValidationResult {
        guard let first = candidate.coordinates.first, let last = candidate.coordinates.last else { return .clear }
        return ZoneValidationEngine().validateRoute(
            coordinates: candidate.coordinates,
            againstZones: zones,
            timing: timing,
            duration: candidate.duration,
            ends: ZoneTripEnds(origin: first, destination: last),
            calendar: calendar
        )
    }

    /// Indices worth choosing from: every clear candidate, or the one with the fewest
    /// meters inside zones when none is clear. Within `tolerance` meters of it others count as equal.
    func leastCrossing(
        _ candidates: [ZoneCandidate],
        timing: ZoneTiming = .now,
        tolerance: Double = 0,
        calendar: Calendar = .current
    ) -> [ZoneChoice] {
        let choices = candidates.enumerated().map { index, candidate in
            ZoneChoice(
                index: index,
                validation: validate(candidate, timing: timing, calendar: calendar)
            )
        }
        let clear = choices.filter(\.isClear)
        guard clear.isEmpty else { return clear }
        let least = choices.min { a, b in
            let insideA = a.validation.metersInside, insideB = b.validation.metersInside
            if insideA != insideB { return insideA < insideB }
            return candidates[a.index].duration < candidates[b.index].duration
        }
        guard let least, tolerance > 0 else { return least.map { [$0] } ?? [] }
        return choices.filter { $0.validation.metersInside <= least.validation.metersInside + tolerance }
    }

    /// The first candidate if it is clear, so zones never change a route that avoids them.
    /// Otherwise the fastest clear one, or the one with the fewest meters inside zones. Where a zone
    /// holds the start or the end, a slightly slower way with clearly less of it goes first.
    func best(
        of candidates: [ZoneCandidate],
        timing: ZoneTiming = .now,
        calendar: Calendar = .current
    ) -> ZoneChoice? {
        let choices = leastCrossing(candidates, timing: timing, calendar: calendar)
        let fastest = choices.min { candidates[$0.index].duration < candidates[$1.index].duration }
        guard let first = choices.first, let pick = first.index == 0 ? first : fastest else { return nil }
        let lighter = choices.filter {
            pick.validation.exemptMeters - $0.validation.exemptMeters >= Self.homeZoneMetersSaved
                && candidates[$0.index].duration - candidates[pick.index].duration <= Self.homeZoneExtraSeconds
        }
        return lighter.min { a, b in
            let insideA = a.validation.exemptMeters, insideB = b.validation.exemptMeters
            if insideA != insideB { return insideA < insideB }
            return candidates[a.index].duration < candidates[b.index].duration
        } ?? pick
    }

    /// `best(of:)`, and when every candidate crosses a zone, tries to drive around it.
    /// `points` are the trip's origin, plot points and destination.
    func plan(
        _ candidates: [ZoneCandidate],
        through points: [CLLocationCoordinate2D],
        timing: ZoneTiming = .now,
        calendar: Calendar = .current,
        detour fetch: @escaping DetourFetch
    ) async -> ZoneRoutePlan? {
        guard points.count >= 2,
              let choice = best(of: candidates, timing: timing, calendar: calendar) else { return nil }

        var points = points
        var current = candidates[choice.index]
        var validation = choice.validation
        var detour: DirectionsRoute?

        for _ in 0..<Self.maximumDetourRounds where !validation.isValid {
            var trials: [Trial] = []
            for margin in Self.detourMargins {
                let fetched = await self.trials(
                    around: validation, on: current, through: points, margin: margin,
                    timing: timing, calendar: calendar, fetch: fetch
                )
                trials += fetched
                if fetched.contains(where: \.validation.isValid) { break }
            }
            let clear = trials.filter(\.validation.isValid)
            let pick = clear.min { $0.route.duration < $1.route.duration }
                ?? trials.min { $0.validation.metersInside < $1.validation.metersInside }
            guard let pick, pick.validation.isValid
                || pick.validation.metersInside < validation.metersInside else { break }
            points = pick.points
            current = ZoneCandidate(pick.route)
            validation = pick.validation
            detour = pick.route
        }
        // A longer drive that still crosses as many zones is not worth taking.
        guard validation.isValid || validation.violationCount < choice.validation.violationCount else {
            return ZoneRoutePlan(index: choice.index, detour: nil, validation: choice.validation)
        }
        return ZoneRoutePlan(index: choice.index, detour: detour, validation: validation)
    }

    // MARK: - Detours

    private struct Trial: Sendable {
        let points: [CLLocationCoordinate2D]
        let route: DirectionsRoute
        let validation: RouteValidationResult
    }

    private func trials(
        around validation: RouteValidationResult,
        on candidate: ZoneCandidate,
        through points: [CLLocationCoordinate2D],
        margin: Double,
        timing: ZoneTiming,
        calendar: Calendar,
        fetch: @escaping DetourFetch
    ) async -> [Trial] {
        var worst: (zone: ZoneSnapshot, visit: ZoneVisit)?
        for violation in validation.violations {
            for visit in violation.visits where visit.metersInside > (worst?.visit.metersInside ?? -1) {
                worst = (violation.zone, visit)
            }
        }
        guard let worst, let shape = ZoneShape(worst.zone.geometry) else { return [] }

        let position = Self.insertionIndex(
            at: (worst.visit.start + worst.visit.end) / 2, on: candidate.coordinates, among: points
        )
        let vias = shape.passingPoints(around: worst.visit, on: candidate.coordinates, margin: margin)
        return await withTaskGroup(of: Trial?.self) { group in
            for via in vias {
                var stops = points
                stops.insert(via, at: position)
                let path = stops
                group.addTask {
                    guard let route = try? await fetch(path) else { return nil }
                    return Trial(
                        points: path,
                        route: route,
                        validation: validate(ZoneCandidate(route), timing: timing, calendar: calendar)
                    )
                }
            }
            var found: [Trial] = []
            for await trial in group { if let trial { found.append(trial) } }
            return found
        }
    }

    /// Where a new stop at `distance` along the route belongs among the trip's points.
    static func insertionIndex(
        at distance: Double,
        on route: [CLLocationCoordinate2D],
        among points: [CLLocationCoordinate2D]
    ) -> Int {
        guard points.count > 2 else { return max(points.count - 1, 0) }
        let cumulative = RouteGeometry.cumulativeDistances(route)
        for index in 1..<(points.count - 1)
        where RouteGeometry.alongDistance(of: points[index], polyline: route, cumulative: cumulative) > distance {
            return index
        }
        return points.count - 1
    }
}

extension DirectionsService {
    /// One route through every point from chained MapKit legs, so toll and highway
    /// settings hold on trips that need plot points.
    func fetchChainedRoute(
        through points: [CLLocationCoordinate2D],
        preferences: RoutePreferences
    ) async throws -> DirectionsRoute {
        var legs: [DirectionsRoute] = []
        for (start, end) in zip(points, points.dropFirst()) {
            legs.append(try await fetchRoute(from: start, to: end, preferences: preferences))
        }
        guard let route = Self.stitchTrimmedLegs(legs) else { throw DirectionsError.noRoute }
        return route
    }
}

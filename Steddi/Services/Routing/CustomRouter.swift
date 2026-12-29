import Foundation
import CoreLocation

/// Routes over OpenStreetMap roads with the driver's preferences and no-go zones. Returns nil
/// whenever it cannot produce a good route in time, and the caller falls back to MapKit.
@MainActor
final class CustomRouter: RouteProvider {

    /// Known routes for a request, one polyline each, used only to choose which roads to load.
    typealias RouteSeeds = @MainActor (RouteRequest) async -> [[CLLocationCoordinate2D]]

    private static let seedTimeLimitSeconds: Double = 4

    private let graphSource: RoadGraphSource
    private let search: AStarSearch
    private let weights: CostWeights
    private let learnedWeightsStore: LearnedWeightsStore?
    private let scope: @Sendable (RouteRequest) -> String?
    private let routeSeeds: RouteSeeds
    private let timeLimitSeconds: Double

    init(
        graphSource: RoadGraphSource,
        search: AStarSearch = AStarSearch(),
        weights: CostWeights = .default,
        learnedWeightsStore: LearnedWeightsStore? = nil,
        scope: @escaping @Sendable (RouteRequest) -> String? = { _ in nil },
        routeSeeds: @escaping RouteSeeds = { _ in [] },
        timeLimitSeconds: Double = 10
    ) {
        self.graphSource = graphSource
        self.search = search
        self.weights = weights
        self.learnedWeightsStore = learnedWeightsStore
        self.scope = scope
        self.routeSeeds = routeSeeds
        self.timeLimitSeconds = timeLimitSeconds
    }

    /// The weights to route with for a request: the most specific learned set
    /// available (per-scope, then global), else the injected base `weights`
    /// (`CostWeights.default` by default). Pure given the store's contents; the
    /// Phase-7 hook and tests read it directly.
    func resolvedWeights(for request: RouteRequest) -> CostWeights {
        guard let store = learnedWeightsStore else { return weights }
        return store.loadBest(scope: scope(request)) ?? weights
    }

    // MARK: - RouteProvider

    /// Past the time limit the caller gets nil, while the road download carries on so the next
    /// attempt finds it ready.
    func generateRoute(_ request: RouteRequest) async -> GeneratedRoute? {
        await TimeLimit.value(within: timeLimitSeconds) { await self.solve(request) }
    }

    private func solve(_ request: RouteRequest) async -> GeneratedRoute? {
        let stops = [request.origin] + request.waypoints + [request.destination]
        let seeds: [[CLLocationCoordinate2D]]? = await TimeLimit.value(within: Self.seedTimeLimitSeconds) {
            await self.routeSeeds(request)
        }
        guard let graph = await graphSource.load(stops: stops, seeds: seeds ?? []) else { return nil }

        let context = Self.routingContext(for: request)
        let cost = DefaultCostModel(weights: resolvedWeights(for: request), context: context)
        let search = self.search
        guard let synthesis = await Task.detached(priority: .userInitiated, operation: {
            Self.searchAndSynthesize(stops: stops, graph: graph, search: search, cost: cost)
        }).value else {
            return nil
        }

        guard synthesis.coordinates.count >= 2, synthesis.steps.count >= 1 else { return nil }

        let distance = RouteGeometry.cumulativeDistances(synthesis.coordinates).last ?? 0
        let duration = Self.freeFlowDuration(
            edgeFreeFlowSeconds: synthesis.freeFlowSeconds,
            fallbackCoords: synthesis.coordinates,
            fallbackDistance: distance
        )

        return GeneratedRoute(
            coordinates: synthesis.coordinates,
            steps: synthesis.steps,
            distanceMeters: distance,
            expectedTravelTime: duration,
            source: .custom
        )
    }

    // MARK: - Search + synthesize (pure, off-main)

    /// Run one A* per leg between consecutive stops and stitch the legs into a
    /// single synthesis. Any leg with no path aborts the whole route (nil) so the
    /// caller falls back. Pure over its inputs — unit-testable on in-memory graphs.
    nonisolated static func searchAndSynthesize(
        stops: [CLLocationCoordinate2D],
        graph: RoadGraph,
        search: AStarSearch,
        cost: SearchCost
    ) -> StepSynthesizer.Synthesis? {
        guard stops.count >= 2 else { return nil }

        var stitchedCoords: [CLLocationCoordinate2D] = []
        var stitchedSteps: [NavStep] = []
        var freeFlowSeconds: TimeInterval = 0
        // Lead-up length of a stripped intermediate arrival, waiting for the next kept step.
        var carriedDistance: Double = 0

        guard let legs = LegSearch.solve(stops: stops, in: graph, search: search, cost: cost) else { return nil }
        for i in legs.indices {
            guard let synthesis = StepSynthesizer.synthesize(legs[i], in: graph) else { return nil }
            freeFlowSeconds += synthesis.freeFlowSeconds

            // Stitch geometry, deduping the shared junction vertex between legs.
            if let last = stitchedCoords.last, let first = synthesis.coordinates.first,
               RouteGeometry.haversineDistance(from: last, to: first) < 5 {
                stitchedCoords.append(contentsOf: synthesis.coordinates.dropFirst())
            } else {
                stitchedCoords.append(contentsOf: synthesis.coordinates)
            }

            // Waypoints are pass-throughs: an intermediate leg's arrival and the next leg's
            // departure are dropped, and the arrival's lead-up joins the next kept step.
            var legSteps = synthesis.steps
            if i > 0 {
                while let first = legSteps.first, isDeparture(first) {
                    carriedDistance += first.distance
                    legSteps.removeFirst()
                }
            }
            var trailing = 0.0
            if i < stops.count - 2 {
                while let last = legSteps.last, isArrival(last) {
                    trailing += last.distance
                    legSteps.removeLast()
                }
            }
            if carriedDistance > 0, let first = legSteps.first {
                legSteps[0] = withDistance(first, first.distance + carriedDistance)
                carriedDistance = 0
            }
            carriedDistance += trailing
            stitchedSteps.append(contentsOf: legSteps)
        }

        if carriedDistance > 0, let last = stitchedSteps.last {
            stitchedSteps[stitchedSteps.count - 1] = withDistance(last, last.distance + carriedDistance)
            carriedDistance = 0
        }

        guard stitchedCoords.count >= 2 else { return nil }
        return StepSynthesizer.Synthesis(
            coordinates: stitchedCoords,
            steps: stitchedSteps,
            freeFlowSeconds: freeFlowSeconds + LegSearch.delaySeconds(legs, in: graph)
        )
    }

    private nonisolated static func isArrival(_ step: NavStep) -> Bool {
        step.maneuverSymbol == "flag.fill"
            || step.instruction.lowercased().contains("arrive")
    }

    private nonisolated static func isDeparture(_ step: NavStep) -> Bool {
        step.maneuverSymbol == "location.fill"
            || step.instruction.lowercased().hasPrefix("head ")
    }

    private nonisolated static func withDistance(_ step: NavStep, _ distance: Double) -> NavStep {
        NavStep(
            instruction: step.instruction,
            distance: distance,
            coordinate: step.coordinate,
            maneuverSymbol: step.maneuverSymbol,
            duration: step.duration
        )
    }

    // MARK: - Context mapping

    /// Map a `RouteRequest` onto the cost model's `RoutingContext`: preferences
    /// drive toll/highway avoidance, the departure hour drives rush weighting, and
    /// active no-go zones are resolved to `RoutedZone`s and split into hard
    /// exclusions vs soft "rather avoid" penalties.
    nonisolated static func routingContext(for request: RouteRequest) -> RoutingContext {
        var context = RoutingContext()
        context.avoidsTolls = request.preferences.avoidsTolls
        context.avoidsHighways = request.preferences.avoidsHighways
        context.departureHour = Calendar.current.component(.hour, from: request.departureDate)

        let active = request.noGoZones.filter { $0.isActive(now: request.departureDate) }
        // Today's product semantics are hard exclusion (§5.3); soft zones are a
        // future toggle, so every active zone resolves to a hard exclusion here.
        // A zone around either end cannot be avoided: excluding it would leave no route at all.
        context.hardZones = active.filter { zone in
            guard let shape = ZoneShape(zone.geometry) else { return false }
            return !shape.contains(request.origin) && !shape.contains(request.destination)
        }.compactMap { Self.routedZone(from: $0) }
        return context
    }

    /// Convert a `NoGoZone` (SwiftData model) into a pure `RoutedZone` the cost
    /// model can test geometry against — decoding its polyline/circle once so the
    /// hot cost path does pure geometry, never JSON (§5.3).
    nonisolated static func routedZone(from zone: NoGoZone) -> RoutedZone? {
        switch zone.geometry {
        case let .circle(center, radiusMeters):
            return RoutedZone(shape: .circle(center: center, radiusMeters: radiusMeters))
        case let .corridor(encodedPolyline, bufferMeters):
            let coords = PolylineEncoder.decode(encodedPolyline, precision: 6)
            guard coords.count >= 2 else { return nil }
            return RoutedZone(shape: .corridor(polyline: coords, widthMeters: bufferMeters))
        case let .polygon(encodedPolyline):
            let coords = PolylineEncoder.decode(encodedPolyline, precision: 6)
            guard coords.count >= 3 else { return nil }
            return RoutedZone(shape: .polygon(vertices: coords))
        }
    }

    // MARK: - Duration

    nonisolated static func freeFlowDuration(
        edgeFreeFlowSeconds: TimeInterval,
        fallbackCoords: [CLLocationCoordinate2D],
        fallbackDistance: Double
    ) -> TimeInterval {
        if edgeFreeFlowSeconds > 0 { return edgeFreeFlowSeconds }
        return freeFlowDuration(of: fallbackCoords, fallbackDistance: fallbackDistance)
    }

    private static let defaultFreeFlowMPS: Double = 13.4   // ~30 mph mixed urban

    nonisolated static func freeFlowDuration(of coords: [CLLocationCoordinate2D], fallbackDistance: Double) -> TimeInterval {
        let distance = fallbackDistance > 0 ? fallbackDistance : (RouteGeometry.cumulativeDistances(coords).last ?? 0)
        guard distance > 0 else { return 0 }
        return distance / defaultFreeFlowMPS
    }
}

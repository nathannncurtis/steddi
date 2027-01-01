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
        let running = Task.detached(priority: .userInitiated) {
            Self.searchAndSynthesize(stops: stops, graph: graph, search: search, cost: cost)
        }
        let found = await withTaskCancellationHandler { await running.value } onCancel: { running.cancel() }
        guard let synthesis = found else { return nil }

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

    /// Nil when any leg has no path, so the caller falls back.
    nonisolated static func searchAndSynthesize(
        stops: [CLLocationCoordinate2D],
        graph: RoadGraph,
        search: AStarSearch,
        cost: SearchCost
    ) -> StepSynthesizer.Synthesis? {
        guard stops.count >= 2,
              let legs = LegSearch.solve(stops: stops, in: graph, search: search, cost: cost),
              var synthesis = StepSynthesizer.synthesize(legs, in: graph) else { return nil }
        synthesis.freeFlowSeconds += LegSearch.delaySeconds(legs, in: graph)
        return synthesis
    }

    // MARK: - Context mapping

    nonisolated static func routingContext(for request: RouteRequest) -> RoutingContext {
        routingContext(
            preferences: request.preferences, zones: request.noGoZones.map(\.snapshot),
            from: request.origin, to: request.destination, departing: request.departureDate
        )
    }

    /// Roads run longer than a straight line, and town driving is slower than the limits.
    nonisolated private static let roadsPerStraightMeter = 1.4
    nonisolated private static let slowTripMPS = 9.0

    /// Every zone active at any time on the way is shut to the search, except one around either
    /// end: excluding that would leave no route at all.
    nonisolated static func routingContext(
        preferences: RoutePreferences,
        zones: [ZoneSnapshot],
        from origin: CLLocationCoordinate2D,
        to destination: CLLocationCoordinate2D,
        departing date: Date
    ) -> RoutingContext {
        var context = RoutingContext()
        context.avoidsTolls = preferences.avoidsTolls
        context.avoidsHighways = preferences.avoidsHighways
        context.departureHour = Calendar.current.component(.hour, from: date)
        context.isWeekend = Calendar.current.isDateInWeekend(date)
        let straight = RouteGeometry.haversineDistance(from: origin, to: destination)
        let latestArrival = date.addingTimeInterval(straight * roadsPerStraightMeter / slowTripMPS)
        context.hardZones = zones.filter { zone in
            let isActive = zone.timeWindow.map {
                ZoneValidationEngine.isActive($0, from: date, to: latestArrival)
            } ?? true
            guard isActive, let shape = ZoneShape(zone.geometry) else { return false }
            return !shape.contains(origin) && !shape.contains(destination)
        }.compactMap { Self.routedZone(from: $0.geometry) }
        return context
    }

    nonisolated static func routedZone(from geometry: ZoneGeometry) -> RoutedZone? {
        switch geometry {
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

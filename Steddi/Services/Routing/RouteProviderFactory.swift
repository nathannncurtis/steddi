import Foundation
import CoreLocation

enum CustomRoutingDefaultsKey {
    static let enabled = "steddi.useCustomRouter"
}

enum CustomRoutingFlag {
    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: CustomRoutingDefaultsKey.enabled)   // absent => false
    }
}

@MainActor
final class RouteProviderSelector {

    private let custom: RouteProvider
    private let fallback: RouteProvider
    private let isCustomEnabled: () -> Bool

    init(
        custom: RouteProvider,
        fallback: RouteProvider,
        isCustomEnabled: @escaping () -> Bool = { CustomRoutingFlag.isEnabled() }
    ) {
        self.custom = custom
        self.fallback = fallback
        self.isCustomEnabled = isCustomEnabled
    }

    convenience init(
        graphSource: RoadGraphSource,
        directionsService: DirectionsService = DirectionsService(),
        isCustomEnabled: @escaping () -> Bool = { CustomRoutingFlag.isEnabled() }
    ) {
        self.init(
            custom: CustomRouter(
                graphSource: graphSource,
                routeSeeds: { await RouteProviderSelector.mapKitRoutes(for: $0, using: directionsService) }
            ),
            fallback: directionsService,
            isCustomEnabled: isCustomEnabled
        )
    }

    private static let shortestSeededLegMeters: Double = 3_000

    private static func mapKitRoutes(
        for request: RouteRequest,
        using directions: DirectionsService
    ) async -> [[CLLocationCoordinate2D]] {
        let stops = [request.origin] + request.waypoints + [request.destination]
        let longLegs = zip(stops, stops.dropFirst()).filter {
            RouteGeometry.haversineDistance(from: $0, to: $1) > shortestSeededLegMeters
        }
        let lookups = longLegs.map { from, to in
            Task { () async -> [[CLLocationCoordinate2D]] in
                let routes = try? await directions.fetchRouteCandidates(
                    from: from, to: to, preferences: request.preferences
                )
                return (routes ?? []).map { PolylineEncoder.decode($0.encodedPolyline, precision: 6) }
            }
        }
        var lines: [[CLLocationCoordinate2D]] = []
        for lookup in lookups { lines += await lookup.value }
        return lines
    }

    func generateRoute(_ request: RouteRequest) async -> GeneratedRoute? {
        if isCustomEnabled() {
            if let custom = await custom.generateRoute(request) {
                return custom
            }
        }
        return await fallback.generateRoute(request)
    }
}

@MainActor
enum RouteProviderFactory {
    static let sharedGraphSource = RoadGraphSource(queue: .shared, refusals: .shared)

    static func makeSelector(
        directionsService: DirectionsService = DirectionsService()
    ) -> RouteProviderSelector {
        RouteProviderSelector(
            graphSource: sharedGraphSource,
            directionsService: directionsService
        )
    }
}

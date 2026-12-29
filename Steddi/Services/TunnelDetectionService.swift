import Foundation
import CoreLocation
import Observation

enum TunnelStatus: Equatable {
    case outdoor
    case inTunnel
}

/// Tells the theme when the car is in a tunnel. A tunnel is a stretch of the route's own
/// road, so an underpass that only crosses the route never counts.
@Observable
@MainActor
final class TunnelDetectionService {
    static let shared = TunnelDetectionService()

    private(set) var status: TunnelStatus = .outdoor

    private let apply: (Bool) -> Void

    @ObservationIgnored private var projector: RouteProjector?
    @ObservationIgnored private var roads: RouteRoads?
    @ObservationIgnored private var loaded: [ClosedRange<Double>] = []
    @ObservationIgnored private var tunnels: [ClosedRange<Double>] = []

    @ObservationIgnored private var weakFixes = 0
    @ObservationIgnored private var weakSince: Date?
    @ObservationIgnored private var lastFixTimestamp: Date?
    /// Speed at the last good fix. A phone that loses signal while parked is not in a tunnel.
    @ObservationIgnored private var lastGoodSpeed: Double = 0

    init(apply: ((Bool) -> Void)? = nil) {
        self.apply = apply ?? { ThemeEngine.shared.setTunnel(isDetected: $0) }
    }

    // MARK: - Route

    /// Follow a route. Its tunnels arrive through `install(_:)` with the speed limit data.
    func prefetch(for polyline: [CLLocationCoordinate2D], routeKey: String) async {
        guard polyline.count >= 2 else { return }
        projector = RouteProjector(polyline: polyline)
        useRoads()
    }

    func install(_ roads: RouteRoads) {
        self.roads = roads
        useRoads()
    }

    /// The route and its roads arrive in either order.
    private func useRoads() {
        guard let roads, let projector,
              roads.polyline.count == projector.polyline.count,
              zip(roads.polyline, projector.polyline).allSatisfy({
                  $0.latitude == $1.latitude && $0.longitude == $1.longitude
              }) else {
            loaded = []
            tunnels = []
            return
        }
        loaded = roads.loaded
        tunnels = roads.tunnels.filter { $0.upperBound - $0.lowerBound >= Tuning.shortestTunnelMeters }
    }

    func clearRoute() {
        projector = nil
        roads = nil
        loaded = []
        tunnels = []
        weakFixes = 0
        weakSince = nil
        lastFixTimestamp = nil
        lastGoodSpeed = 0
        publish(false)
    }

    // MARK: - Detection

    func updateLocation(_ location: CLLocation) {
        if let lastFixTimestamp, location.timestamp <= lastFixTimestamp { return }
        guard let hit = projector?.project(location.coordinate) else { return }
        lastFixTimestamp = location.timestamp

        if location.horizontalAccuracy < 0 || location.horizontalAccuracy > Tuning.weakAccuracyMeters {
            weakFixes += 1
            if weakSince == nil { weakSince = location.timestamp }
        } else {
            weakFixes = 0
            weakSince = nil
            if location.speed >= 0 { lastGoodSpeed = location.speed }
        }

        let along = hit.distanceAlongRoute
        let isInside = hit.perpendicularDistance <= Tuning.insideRadiusMeters
            && tunnels.contains { $0.contains(along) }
        let isNear = hit.perpendicularDistance <= Tuning.portalMeters && tunnels.contains {
            along >= $0.lowerBound - Tuning.portalMeters && along <= $0.upperBound + Tuning.portalMeters
        }

        if !isNear, let weakSince,
           location.timestamp.timeIntervalSince(weakSince) >= Tuning.blindLatchMaxSeconds {
            lastGoodSpeed = 0
        }

        // Lost signal alone only counts where the map has not said whether there is a tunnel.
        let isMapped = loaded.contains { $0.contains(along) }
        let isBlind = !isMapped
            && weakFixes >= Tuning.weakFixesBlind
            && lastGoodSpeed >= Tuning.blindMinSpeed

        publish(isInside || (isNear && weakFixes >= Tuning.weakFixesNearTunnel) || isBlind)
    }

    private func publish(_ isDetected: Bool) {
        status = isDetected ? .inTunnel : .outdoor
        apply(isDetected)
    }

    nonisolated static var blindLatchMaxSecondsForTesting: TimeInterval { Tuning.blindLatchMaxSeconds }
}

// MARK: - Tuning

private enum Tuning {
    /// Shorter than this is a bridge overhead: gone before the screen has finished dimming.
    static let shortestTunnelMeters: Double = 60
    static let insideRadiusMeters: Double = 30
    /// GPS fixes stall at the portal, so signal loss this close to a tunnel confirms it.
    static let portalMeters: Double = 150
    static let weakAccuracyMeters: Double = 80
    static let weakFixesNearTunnel = 3
    static let weakFixesBlind = 6
    static let blindMinSpeed: Double = 8
    static let blindLatchMaxSeconds: TimeInterval = 180
}

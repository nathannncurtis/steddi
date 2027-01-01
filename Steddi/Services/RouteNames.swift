import CoreLocation
import Foundation

/// Names for saved routes the driver did not name, from the roads that set them apart.
enum RouteNames {
    struct Roads {
        let id: UUID
        /// Meters driven on each road.
        let meters: [String: Double]
    }

    /// The longest road no other of these routes uses. A route without one is left out.
    static func names(for routes: [Roads]) -> [UUID: String] {
        routes.reduce(into: [:]) { names, route in
            let others = Set(routes.filter { $0.id != route.id }.flatMap(\.meters.keys))
            let own = route.meters.filter { !others.contains($0.key) }
            if let road = own.max(by: { ($0.value, $1.key) < ($1.value, $0.key) })?.key {
                names[route.id] = "Via \(road)"
            }
        }
    }

    static func roads(of steps: [NavStep], along polyline: [CLLocationCoordinate2D]) -> [String: Double] {
        let route = GuidanceRoute(polyline: polyline, steps: steps, expectedTravelTime: nil)
        var meters: [String: Double] = [:]
        for (turn, next) in zip(route.maneuvers, route.maneuvers.dropFirst()) {
            let road = route.road(at: turn.along).trimmingCharacters(in: .whitespaces)
            if !road.isEmpty { meters[road, default: 0] += next.along - turn.along }
        }
        return meters
    }

    /// Called when a way gains or loses a route, or first learns the roads of one.
    static func refresh(_ commute: Commute, _ direction: CommuteDirection) {
        let routes = commute.orderedRoutes(for: direction)
        let names = Self.names(for: routes.map {
            Roads(id: $0.id, meters: roads(
                of: $0.savedNavSteps ?? [], along: PolylineEncoder.decode($0.encodedPolyline, precision: 6)
            ))
        })
        for route in routes where route.autoName != names[route.id] { route.autoName = names[route.id] }
    }

    /// Names routes saved before there were automatic names.
    static func fillMissing(in commute: Commute) {
        for direction in [CommuteDirection.originToDestination, .destinationToOrigin]
        where commute.orderedRoutes(for: direction).contains(where: { $0.name == nil && $0.autoName == nil }) {
            refresh(commute, direction)
        }
    }
}

extension Route {
    /// For "Canyon Road is 5 minutes faster". Nil when only the day it was made is known.
    var offerName: String? {
        if let name, !name.isEmpty { return name }
        return autoName.map { $0.hasPrefix("Via ") ? String($0.dropFirst(4)) : $0 }
    }

    /// The typed name, else the road it takes, else the day it was made.
    var label: String {
        if let name, !name.isEmpty { return name }
        if let autoName { return autoName }
        let day = createdAt.formatted(.dateTime.month(.abbreviated).day())
        return source == .recorded ? "Recorded \(day)" : "Planned \(day)"
    }
}

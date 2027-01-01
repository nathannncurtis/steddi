import Foundation

/// Which saved routes a zone lies on, told before the zone is saved.
enum ZoneOnRoutes {
    struct SavedRoute: Sendable {
        let encodedPolyline: String
        let duration: TimeInterval
        let destinationName: String?
    }

    /// What the answer depends on.
    struct Question: Equatable {
        let geometry: ZoneGeometry?
        let window: TimeWindow?
    }

    /// A zone around a route's own start or end does not count, as in a drive.
    static func message(for zone: ZoneSnapshot, on routes: [SavedRoute]) -> String? {
        let service = ZoneAvoidanceService(zones: [zone])
        let crossing = routes.filter {
            !service.validate(
                ZoneCandidate(encodedPolyline: $0.encodedPolyline, duration: $0.duration), timing: .anyTime
            ).isValid
        }
        guard let first = crossing.first else { return nil }
        guard crossing.count == 1 else { return "This zone is on \(crossing.count) of your saved routes." }
        return first.destinationName.map { "This zone is on your saved route to \($0)." }
            ?? "This zone is on one of your saved routes."
    }
}

extension ZoneOnRoutes.SavedRoute {
    init(_ route: Route) {
        self.init(
            encodedPolyline: route.encodedPolyline,
            duration: route.typicalDurationSeconds ?? 0,
            destinationName: route.commute?.targetPlace(for: route.direction)?.name
        )
    }
}

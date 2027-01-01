import CoreLocation
import Foundation

/// A saved route started from somewhere else, as from a store on the way home.
enum WayIn {
    /// This close to where the route begins, the route's own first turn is the right one.
    static let nearStartMeters: Double = 150
    static let answerSeconds: Double = OffRouteRecoveryController.liveAnswerSeconds

    static func isNeeded(for plan: RoutePlan, from fix: CLLocation) -> Bool {
        guard plan.polyline.count >= 2, let first = plan.polyline.first, let last = plan.polyline.last,
              DriveGeometry.meters(first, fix.coordinate) > nearStartMeters,
              DriveGeometry.meters(last, fix.coordinate) > ArrivalDetector.parkedRadiusMeters else { return false }
        return NavigationEngine.isOutsideCorridor(
            offLineMeters: RouteGeometry.distance(from: fix.coordinate, toPolyline: plan.polyline),
            accuracy: fix.horizontalAccuracy
        )
    }
}

/// What is said once when a drive starts without a touch on the phone.
enum StartLine {
    /// A first turn closer than this is said right away instead.
    static let firstTurnMeters: Double = 150

    static func text(
        plan: RoutePlan, destination: String, from position: CLLocationCoordinate2D?, usualSeconds: TimeInterval?
    ) -> String? {
        let route = GuidanceRoute(
            polyline: plan.polyline, steps: plan.steps, expectedTravelTime: plan.expectedTravelTime
        )
        let here = position.map {
            RouteGeometry.alongDistance(of: $0, polyline: route.polyline, cumulative: route.cumulative)
        } ?? 0
        if let turn = route.maneuvers.first(where: { $0.kind != .depart && $0.along >= here }),
           turn.along - here < firstTurnMeters { return nil }
        let line = "Starting your drive to \(destination)"
        let left = plan.expectedTravelTime.map {
            RouteRecoveryEngine.proratedRemainingETA(
                fromAlong: here, totalDistance: route.totalDistance, expectedTravelTime: $0
            )
        }
        guard let seconds = usualSeconds ?? left, seconds >= 30 else { return line + "." }
        let minutes = max(1, Int((seconds / 60).rounded()))
        return line + ", about \(CheckCommuteETAIntent.spokenDuration(minutes: minutes))."
    }
}

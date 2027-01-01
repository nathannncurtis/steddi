import Foundation
import CoreLocation

/// What makes one new route better than another after a missed turn.
enum RecoveryRules {

    /// Below 10 mph a car can take any turn.
    static let slowestCheckedMPS: Double = 4.47
    static let latePenaltySeconds: TimeInterval = 180
    /// What a driver who passes up the turns is worth: a way that goes straight on for a while.
    static let turnPenaltySeconds: TimeInterval = 120
    static let straightMeters: Double = 402
    static let straightSeconds: Double = 30
    /// Routes this close in time are equal, and the one with fewer turns is easier to drive.
    static let tieSeconds: TimeInterval = 60
    /// Meters inside a zone that make no difference between two routes.
    static let sameCrossingMeters: Double = 50
    private static let onLineMeters: Double = 30

    /// Seconds a driver needs to hear the first turn and make it.
    static func firstTurnSeconds(speedMPS: Double) -> Double {
        if speedMPS < 15.65 { return 6 }
        return speedMPS <= 24.6 ? 8 : 10
    }

    static func penalty(isLate: Bool, goesStraight: Bool) -> TimeInterval {
        if isLate { return latePenaltySeconds }
        return goesStraight ? 0 : turnPenaltySeconds
    }

    static func turnCount(_ route: FetchedRoute) -> Int { route.steps.filter(isTurn).count }

    private static func isTurn(_ step: NavStep) -> Bool {
        guard !step.instruction.isEmpty else { return false }
        let kind = step.kind ?? ManeuverText.kind(of: step.instruction, symbol: step.maneuverSymbol)
        return kind != .depart && kind != .continueOn && kind != .arrive
    }

    /// Whether a route's first turn comes too soon to make from where the car is now.
    static func isLate(
        steps: [NavStep], polyline: [CLLocationCoordinate2D], car: CLLocationCoordinate2D, speedMPS: Double
    ) -> Bool {
        guard speedMPS >= slowestCheckedMPS,
              let meters = metersToFirstTurn(steps: steps, polyline: polyline, car: car) else { return false }
        return meters < speedMPS * firstTurnSeconds(speedMPS: speedMPS)
    }

    /// Whether the driver can keep going for a quarter mile or half a minute.
    static func goesStraight(
        steps: [NavStep], polyline: [CLLocationCoordinate2D], car: CLLocationCoordinate2D, speedMPS: Double
    ) -> Bool {
        guard let meters = metersToFirstTurn(steps: steps, polyline: polyline, car: car) else { return true }
        return meters >= min(straightMeters, max(speedMPS, slowestCheckedMPS) * straightSeconds)
    }

    private static func metersToFirstTurn(
        steps: [NavStep], polyline: [CLLocationCoordinate2D], car: CLLocationCoordinate2D
    ) -> Double? {
        guard let turn = steps.first(where: isTurn), let start = polyline.first else { return nil }
        let cumulative = RouteGeometry.cumulativeDistances(polyline)
        let along = RouteGeometry.alongDistance(of: turn.coordinate, polyline: polyline, cumulative: cumulative)
        let here = RouteGeometry.alongDistance(of: car, polyline: polyline, cumulative: cumulative)
        let isOnLine = here > 0 && RouteGeometry.distance(from: car, toPolyline: polyline) <= onLineMeters
        return isOnLine ? along - here : along + DriveGeometry.meters(car, start)
    }

    /// The items worth choosing from: on open road, then forward, then out of the zones. A way forward
    /// through a zone comes before turning back.
    static func allowed<Item>(
        _ items: [Item],
        route: (Item) -> FetchedRoute,
        whole: (Item) -> ZoneCandidate,
        zones: ZoneAvoidanceService,
        ends: ZoneTripEnds,
        course: Double?,
        closed: [ClosedStretch]
    ) -> [Item] {
        func preferring(_ items: [Item], _ isGood: (Item) -> Bool) -> [Item] {
            let good = items.filter(isGood)
            return good.isEmpty ? items : good
        }
        let open = preferring(items) { item in !closed.contains { $0.isUsed(by: route(item).polyline) } }
        let forward = preferring(open) { !route($0).turnsBack(from: course) }
        return zones.leastCrossing(forward.map(whole), ends: ends, tolerance: sameCrossingMeters).map { forward[$0.index] }
    }
}

/// Road the driver turned away from twice. It counts as closed for the rest of the drive.
struct ClosedStretch: Sendable {
    static let meters: Double = 200
    static let samePlaceMeters: Double = 150
    /// Two misses this close in time are one detour, not a second look at the same barrier.
    static let samePlaceSeconds: TimeInterval = 30
    /// How far past it the way back aims, first and then again.
    static let aimPastMeters: [Double] = [800, 3_200]

    private static let sampleMeters: Double = 20
    private static let onRoadMeters: Double = 15
    private static let usedShare = 0.6
    private static let drivenShare = 0.75

    let line: [CLLocationCoordinate2D]
    private let samples: [CLLocationCoordinate2D]
    private var driven: Set<Int> = []

    init?(route: [CLLocationCoordinate2D], from along: Double) {
        let cumulative = RouteGeometry.cumulativeDistances(route)
        guard let total = cumulative.last, along < total else { return nil }
        let end = min(total, along + Self.meters)
        samples = stride(from: max(0, along), through: end, by: Self.sampleMeters).compactMap {
            RouteGeometry.coordinate(atDistance: $0, polyline: route, cumulative: cumulative)
        }
        line = samples
        guard line.count >= 2 else { return nil }
    }

    /// The closed part as the phone's own search sees it, short of both ends so that the streets
    /// crossing there stay open.
    var zone: RoutedZone? {
        let middle = Array(line.dropFirst(2).dropLast(2))
        return middle.count >= 2 ? RoutedZone(shape: .corridor(polyline: middle, widthMeters: 10)) : nil
    }

    func isUsed(by route: [CLLocationCoordinate2D]) -> Bool {
        let near = samples.filter { RouteGeometry.distance(from: $0, toPolyline: route) <= Self.onRoadMeters }
        return Double(near.count) >= Self.usedShare * Double(samples.count)
    }

    /// True once the car has driven through it after all.
    mutating func isOpened(by car: CLLocationCoordinate2D) -> Bool {
        for index in samples.indices where DriveGeometry.meters(samples[index], car) <= Self.sampleMeters {
            driven.insert(index)
        }
        return Double(driven.count) >= Self.drivenShare * Double(samples.count)
    }
}

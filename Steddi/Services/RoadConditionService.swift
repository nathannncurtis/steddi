import Foundation
import SwiftData
import CoreLocation
import Observation
import os

private let roadConditionLog = Logger(subsystem: "to.nathancurtis.steddi", category: "RoadCondition")

/// Road conditions the driver has saved on their routes. Stored on this phone only.
@Observable
@MainActor
final class RoadConditionService {
    static let shared = RoadConditionService()

    private let now: () -> Date

    /// One context for everything, so conditions and their routes never sit in different ones.
    private var context: ModelContext?

    init(now: @escaping () -> Date = { Date() }) {
        self.now = now
    }

    func configure(container: ModelContainer) {
        context = ModelContext(container)
    }

    var testContext: ModelContext? { context }

    // MARK: - Lifecycle (CRUD)

    @discardableResult
    func createCondition(
        kind: RoadConditionKind,
        coordinate: CLLocationCoordinate2D,
        route: Route?,
        note: String? = nil
    ) -> RoadCondition? {
        guard let context else { return nil }
        let condition = RoadCondition(
            kind: kind,
            coordinate: coordinate,
            note: note,
            route: route,
            createdAt: now()
        )
        context.insert(condition)
        if let route {
            if route.roadConditions == nil { route.roadConditions = [] }
            route.roadConditions?.append(condition)
        }
        save(context)
        return condition
    }

    /// Still there: restart both the reconfirm and expiry windows.
    func updateConfirmation(_ condition: RoadCondition) {
        condition.lastConfirmedAt = now()
        condition.status = .active
        persistMutation(of: condition)
    }

    /// Gone: stop alerting now. The row is deleted by the next sweep past its window.
    func expireCondition(_ condition: RoadCondition) {
        condition.status = .expired
        persistMutation(of: condition)
    }

    /// Delete conditions past their window. Run at launch.
    @discardableResult
    func sweepExpiredConditions() -> Int {
        guard let context else { return 0 }
        let cutoff = now().addingTimeInterval(-RoadConditionDecay.expiryWindowDays * 86_400)
        let descriptor = FetchDescriptor<RoadCondition>(
            predicate: #Predicate { $0.lastConfirmedAt < cutoff }
        )
        guard let stale = try? context.fetch(descriptor), !stale.isEmpty else { return 0 }
        for condition in stale { context.delete(condition) }
        save(context)
        roadConditionLog.info("Swept \(stale.count) expired road conditions")
        return stale.count
    }

    // MARK: - Route-scoped queries

    /// Active conditions on a route, most serious kind first.
    func fetchConditionsOnRoute(_ route: Route) -> [RoadCondition] {
        (route.roadConditions ?? [])
            .filter { $0.status == .active }
            .sorted { lhs, rhs in
                if lhs.kind.priority != rhs.kind.priority {
                    return lhs.kind.priority > rhs.kind.priority
                }
                return lhs.createdAt > rhs.createdAt
            }
    }

    /// Conditions to ask "still there?" about, stalest first.
    func staleConditionsOnRoute(_ route: Route) -> [RoadCondition] {
        let reference = now()
        return (route.roadConditions ?? [])
            .filter { $0.needsReconfirmation(now: reference) }
            .sorted { $0.lastConfirmedAt < $1.lastConfirmedAt }
    }

    // MARK: - Alerts

    /// Nearest-circle check, for callers with no route geometry. `RoadConditionLookahead` knows the road.
    nonisolated static func checkProximityToConditions(
        currentCoord: CLLocationCoordinate2D,
        routeConditions: [RoadConditionSnapshot],
        proximityThresholdMeters: CLLocationDistance
    ) -> RoadConditionSnapshot? {
        routeConditions
            .filter {
                RouteGeometry.haversineDistance(from: currentCoord, to: $0.coordinate) < proximityThresholdMeters
            }
            .min { lhs, rhs in
                if lhs.kind.priority != rhs.kind.priority {
                    return lhs.kind.priority > rhs.kind.priority
                }
                return RouteGeometry.haversineDistance(from: currentCoord, to: lhs.coordinate)
                    < RouteGeometry.haversineDistance(from: currentCoord, to: rhs.coordinate)
            }
    }

    /// Copies the drive can hold on to: a condition deleted mid-drive traps if it is read.
    @MainActor
    static func conditionSnapshots(on route: Route) -> [RoadConditionSnapshot] {
        (route.roadConditions ?? [])
            .filter { $0.status == .active && !$0.isDeleted && $0.modelContext != nil }
            .map { RoadConditionSnapshot(condition: $0) }
    }

    // MARK: - Persistence helpers

    private func persistMutation(of condition: RoadCondition) {
        if let ctx = condition.modelContext {
            save(ctx)
        } else {
            save(context)
        }
    }

    private func save(_ context: ModelContext?) {
        guard let context else { return }
        do {
            try context.save()
        } catch {
            roadConditionLog.error("Failed to save road condition change: \(error.localizedDescription)")
        }
    }
}

// MARK: - Sendable Snapshot

/// A copy of a condition that outlives the stored row.
struct RoadConditionSnapshot: Sendable, Identifiable {
    let id: UUID
    let kind: RoadConditionKind
    let coordinate: CLLocationCoordinate2D
    var alertClass: AlertClass = .speak
    let routeName: String?

    @MainActor
    init(condition: RoadCondition) {
        self.id = condition.id
        self.kind = condition.kind
        self.coordinate = condition.coordinate
        self.routeName = condition.route?.name
    }

    init(id: UUID = UUID(), kind: RoadConditionKind, coordinate: CLLocationCoordinate2D, routeName: String? = nil) {
        self.id = id
        self.kind = kind
        self.coordinate = coordinate
        self.routeName = routeName
    }
}

// MARK: - Lookahead

/// Conditions on the road ahead, found by distance along the route.
@MainActor
final class RoadConditionLookahead {
    private var projector: RouteProjector
    private let placed: [(along: Double, snapshot: RoadConditionSnapshot)]

    init(snapshots: [RoadConditionSnapshot], along polyline: [CLLocationCoordinate2D]) {
        let projector = RouteProjector(polyline: polyline)
        self.projector = projector
        placed = snapshots.flatMap { snapshot in
            RouteCorridor.passes(
                of: snapshot.coordinate,
                polyline: polyline,
                cumulative: projector.cumulativeDistances,
                within: Tuning.roadRadiusMeters
            ).map { (along: $0.along, snapshot: snapshot) }
        }
        .sorted { $0.along < $1.along }
    }

    /// Every condition the car reaches within the lead time, nearest first.
    func conditions(ahead coordinate: CLLocationCoordinate2D, speedMPS: Double) -> [RoadConditionSnapshot] {
        guard let hit = projector.project(coordinate),
              hit.perpendicularDistance <= Tuning.onRouteMeters else { return [] }
        let lead = max(Tuning.shortestLeadMeters, speedMPS * Tuning.leadSeconds)
        return placed.compactMap { along, snapshot in
            let ahead = along - hit.distanceAlongRoute
            guard ahead > 0, ahead <= lead else { return nil }
            var alert = snapshot
            alert.alertClass = .speak
            return alert
        }
    }
}

private enum Tuning {
    static let roadRadiusMeters: Double = 60
    static let onRouteMeters: Double = 80
    static let shortestLeadMeters: Double = 100
    static let leadSeconds: Double = 10
}

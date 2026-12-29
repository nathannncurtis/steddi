import CoreLocation
import SwiftUI
import SwiftData

/// Changes to a commute that touch more than one field, kept out of the views.
enum CommuteEditing {
    /// Moving an endpoint less than this keeps the saved routes: it's the same place.
    static let samePlaceMeters: CLLocationDistance = 150

    /// Saved routes that would lead to the wrong place after swapping `old` for `new`.
    static func routesLeftBehind(
        by new: PinnedLocation, replacing old: PinnedLocation?, in commute: Commute
    ) -> [Route] {
        guard let old, !commute.orderedRoutes.isEmpty else { return [] }
        let moved = CLLocation(latitude: old.latitude, longitude: old.longitude)
            .distance(from: CLLocation(latitude: new.latitude, longitude: new.longitude))
        return moved > samePlaceMeters ? commute.orderedRoutes : []
    }

    /// Reorders one direction and leaves the other alone.
    static func moveRoutes(
        in commute: Commute, direction: CommuteDirection, from source: IndexSet, to destination: Int
    ) {
        var routes = commute.orderedRoutes(for: direction)
        routes.move(fromOffsets: source, toOffset: destination)
        rank(routes)
    }

    static func deleteRoutes(
        in commute: Commute, direction: CommuteDirection, at offsets: IndexSet, context: ModelContext
    ) {
        let routes = commute.orderedRoutes(for: direction)
        rank(routes.enumerated().filter { !offsets.contains($0.offset) }.map(\.element))
        remove(offsets.map { routes[$0] }, from: commute, context: context)
    }

    /// Detaches first: a deleted route stays in the relationship until the next save.
    static func remove(_ routes: [Route], from commute: Commute, context: ModelContext) {
        let ids = Set(routes.map(\.id))
        commute.routes?.removeAll { ids.contains($0.id) }
        routes.forEach { context.delete($0) }
    }

    private static func rank(_ routes: [Route]) {
        for (index, route) in routes.enumerated() { route.rank = index }
    }

    /// Deletes a commute with its waiting alerts and learned numbers.
    static func delete(
        _ commute: Commute,
        context: ModelContext,
        notifications: CommuteNotificationCenter = .shared
    ) throws {
        let id = commute.id
        context.delete(commute)
        do {
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
        notifications.forget(commuteId: id)
    }

    /// Weekday numbers stored as "2,3,4" (Sunday is 1).
    static func days(from stored: String?) -> Set<Int> {
        Set((stored ?? "").split(separator: ",").compactMap { Int($0) })
    }

    static func stored(_ days: Set<Int>) -> String {
        days.sorted().map(String.init).joined(separator: ",")
    }
}

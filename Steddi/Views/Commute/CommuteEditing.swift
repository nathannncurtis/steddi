import CoreLocation
import SwiftUI
import SwiftData
import UserNotifications

enum CommuteEnd: String, Identifiable {
    case origin, destination

    var id: String { rawValue }
    var pickerTitle: String { self == .origin ? "Pick Origin" : "Pick Destination" }
    var other: CommuteEnd { self == .origin ? .destination : .origin }

    static func start(of direction: CommuteDirection) -> CommuteEnd {
        direction == .originToDestination ? .origin : .destination
    }
}

extension Commute {
    func place(at end: CommuteEnd) -> PinnedLocation? {
        end == .origin ? origin : destination
    }

    func setPlace(_ place: PinnedLocation, at end: CommuteEnd) {
        switch end {
        case .origin: origin = place
        case .destination: destination = place
        }
    }
}

/// What a delete asks first. Holds no model, because reading one after its delete is saved crashes.
struct DeletionRequest: Identifiable, Equatable {
    let id: UUID
    let title: String
    let message: String
}

extension View {
    func confirmsDeletion(
        of request: Binding<DeletionRequest?>, delete: @escaping @MainActor (UUID) -> Void
    ) -> some View {
        confirmationDialog(
            request.wrappedValue?.title ?? "",
            isPresented: Binding(get: { request.wrappedValue != nil }, set: { if !$0 { request.wrappedValue = nil } }),
            titleVisibility: .visible,
            presenting: request.wrappedValue
        ) { pending in
            Button("Delete", role: .destructive) { delete(pending.id) }
            Button("Cancel", role: .cancel) {}
        } message: { pending in
            Text(pending.message)
        }
    }
}

/// Changes to a commute that touch more than one field, kept out of the views.
enum CommuteEditing {
    /// Moving an endpoint less than this keeps the saved routes: it's the same place.
    static let samePlaceMeters: CLLocationDistance = 150

    /// Saved routes that would lead to the wrong place after swapping `old` for `new`.
    static func routesLeftBehind(
        by new: CLLocationCoordinate2D, replacing old: PinnedLocation?, in commute: Commute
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

    static func deletionRequest(for route: Route, isDriving: Bool) -> DeletionRequest {
        let loss: String
        if route.source != .recorded {
            loss = "You can plan it again on the map."
        } else if let drive = storedDrive(behind: route) {
            loss = "You can save it again from your drive on \(drive.dateText()), in Drive history."
        } else {
            loss = "Steddi recorded it while you drove. To get it back you'd have to drive it again."
        }
        let name = route.name.map { "\u{201C}\($0)\u{201D}" } ?? "this route"
        return DeletionRequest(
            id: route.id,
            title: "Delete \(name)?",
            message: isDriving ? "\(loss) \(drivingNote)" : loss
        )
    }

    private static func storedDrive(behind route: Route) -> DriveRecord? {
        let id: UUID? = route.id
        var drives = FetchDescriptor<DriveRecord>(predicate: #Predicate { $0.wasConverted && $0.routeID == id })
        drives.fetchLimit = 1
        return try? route.modelContext?.fetch(drives).first
    }

    static func deleteRoute(
        _ id: UUID, from commute: Commute, context: ModelContext, downloads: OfflineCacheService
    ) {
        guard let route = commute.orderedRoutes.first(where: { $0.id == id }) else { return }
        rank(commute.orderedRoutes(for: route.direction).filter { $0.id != id })
        remove([route], from: commute, context: context, downloads: downloads)
    }

    /// Detaches first: a deleted route stays in the relationship until the next save.
    static func remove(
        _ routes: [Route], from commute: Commute, context: ModelContext, downloads: OfflineCacheService
    ) {
        let ids = Set(routes.map(\.id))
        removeDownloads(ids, from: downloads)
        commute.routes?.removeAll { ids.contains($0.id) }
        routes.forEach { context.delete($0) }
    }

    private static func rank(_ routes: [Route]) {
        for (index, route) in routes.enumerated() { route.rank = index }
    }

    private static func removeDownloads(_ ids: Set<UUID>, from downloads: OfflineCacheService) {
        downloads.removeDownloads(except: downloads.downloadedRouteIDs.subtracting(ids))
    }

    private static let drivingNote = "You're driving it now. Directions keep going until you end the drive."

    static func deletionRequest(for commute: Commute, isDriving: Bool) -> DeletionRequest {
        let loss = "Its saved routes are deleted too. Past drives stay in Drive history."
        return DeletionRequest(
            id: commute.id,
            title: "Delete \u{201C}\(commute.name)\u{201D}?",
            message: isDriving ? "\(loss) \(drivingNote)" : loss
        )
    }

    /// Deletes a commute with its downloads, waiting alerts, learned numbers and any offer to save a route for it.
    /// A drive under way carries on: it holds copies, not the commute.
    @MainActor
    static func delete(
        _ commute: Commute,
        context: ModelContext,
        downloads: OfflineCacheService,
        session: DriveSession?,
        notifications: CommuteNotificationCenter = .shared,
        answers: RouteSaveAnswers? = nil
    ) throws {
        let id = commute.id
        let routeIDs = Set(commute.orderedRoutes.map(\.id))
        context.delete(commute)
        do {
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
        removeDownloads(routeIDs, from: downloads)
        notifications.forget(commuteId: id)
        (answers ?? RouteSaveAnswers.shared).forget(commuteID: id)
        session?.commuteWasDeleted(id: id)
    }

    static func defaultName(from origin: String?, to destination: String?) -> String {
        guard let origin, let destination else { return "Commute" }
        return "\(origin) to \(destination)"
    }

    /// iOS shows its question once, so it is asked only when alerts could arrive.
    static func shouldAskPermission(
        alertsOn: Bool, onInSettings: Bool, permission: UNAuthorizationStatus?
    ) -> Bool {
        alertsOn && onInSettings && permission == .notDetermined
    }

    static func alertsFooter(
        alertsOn: Bool, onInSettings: Bool, permission: UNAuthorizationStatus?, knowsDeparture: Bool
    ) -> String {
        if !alertsOn { return "Steddi won't tell you when this commute is slower than usual." }
        if !onInSettings { return "Commute alerts are off in Settings, so this commute gets none." }
        if permission == .denied {
            return "Notifications are off for Steddi in iOS Settings, so no alerts can arrive."
        }
        if permission == .notDetermined {
            return "No alerts can arrive until you allow notifications."
        }
        if !knowsDeparture {
            return "Alerts start once Steddi knows when you leave. Set a schedule above, or drive this commute about five times."
        }
        return "Steddi checks traffic and weather before you leave and tells you how much earlier to go. No alerts arrive during quiet hours."
    }

    /// Weekday numbers stored as "2,3,4" (Sunday is 1).
    static func days(from stored: String?) -> Set<Int> {
        Set((stored ?? "").split(separator: ",").compactMap { Int($0) })
    }

    static func stored(_ days: Set<Int>) -> String {
        days.sorted().map(String.init).joined(separator: ",")
    }
}

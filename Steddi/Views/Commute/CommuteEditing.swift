import CoreLocation
import SwiftUI
import SwiftData
import UserNotifications

enum CommuteEnd: String, Identifiable {
    case origin, destination

    var id: String { rawValue }
    var pickerTitle: String { self == .origin ? "From" : "To" }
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
        let follows = hasAutomaticName
        switch end {
        case .origin: origin = place
        case .destination: destination = place
        }
        if follows { useAutomaticName() }
    }

    static func automaticName(_ origin: String?, _ destination: String?) -> String {
        guard let origin, let destination else { return "Commute" }
        return "\(origin) and \(destination)"
    }

    /// True until the driver types a name. Earlier versions wrote "Home to Work".
    var hasAutomaticName: Bool {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return true }
        guard let from = origin?.name, let to = destination?.name else { return name == "Commute" }
        return [Self.automaticName(from, to), "\(from) to \(to)"].contains(name)
    }

    func useAutomaticName() {
        let automatic = Self.automaticName(origin?.name, destination?.name)
        if name != automatic { name = automatic }
    }
}

/// What a switch on the commute page clears, kept so that turning it back on brings it back.
struct CommuteSchedule: Equatable {
    var toDestDays: String?
    var toDestStart: Int?
    var toDestEnd: Int?
    var toOriginDays: String?
    var toOriginStart: Int?
    var toOriginEnd: Int?

    static let off = CommuteSchedule()
    static let standard = CommuteSchedule(
        toDestDays: "2,3,4,5,6", toDestStart: 6, toDestEnd: 10,
        toOriginDays: "2,3,4,5,6", toOriginStart: 15, toOriginEnd: 19
    )
}

extension Commute {
    var schedule: CommuteSchedule {
        get {
            CommuteSchedule(
                toDestDays: scheduleToDestDays, toDestStart: scheduleToDestStartHour, toDestEnd: scheduleToDestEndHour,
                toOriginDays: scheduleToOriginDays, toOriginStart: scheduleToOriginStartHour,
                toOriginEnd: scheduleToOriginEndHour
            )
        }
        set {
            scheduleToDestDays = newValue.toDestDays
            scheduleToDestStartHour = newValue.toDestStart
            scheduleToDestEndHour = newValue.toDestEnd
            scheduleToOriginDays = newValue.toOriginDays
            scheduleToOriginStartHour = newValue.toOriginStart
            scheduleToOriginEndHour = newValue.toOriginEnd
        }
    }
}

/// The last values of the commute page's switches, for as long as the page is open.
struct CommuteSwitchMemory {
    var schedule = CommuteSchedule.standard
    var quietHours = (start: 22, end: 7)
    var reroute: RerouteDefaults?

    mutating func useSchedule(_ isOn: Bool, in commute: Commute) {
        if !isOn { schedule = commute.schedule }
        commute.schedule = isOn ? schedule : .off
    }

    mutating func useQuietHours(_ isOn: Bool, in commute: Commute) {
        if !isOn, let start = commute.quietHoursStart, let end = commute.quietHoursEnd { quietHours = (start, end) }
        commute.quietHoursStart = isOn ? quietHours.start : nil
        commute.quietHoursEnd = isOn ? quietHours.end : nil
    }

    mutating func followSettings(_ follows: Bool, in commute: Commute, settings: RerouteDefaults) {
        if follows {
            reroute = RerouteDefaults(
                percentage: commute.thresholdPercentage, floorMinutes: commute.hardMinuteFloor ?? settings.floorMinutes
            )
        }
        let own = reroute ?? settings
        commute.thresholdPercentage = follows ? RerouteDefaults.followsSettings : own.percentage
        commute.hardMinuteFloor = follows ? nil : own.floorMinutes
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
        return DeletionRequest(
            id: route.id,
            title: "Delete \u{201C}\(route.label)\u{201D}?",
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
        RouteNames.refresh(commute, .originToDestination)
        RouteNames.refresh(commute, .destinationToOrigin)
    }

    /// Said before routes are deleted because their commute moved.
    static func movedPlaceMessage(for commute: Commute, to place: String) -> String {
        let question = "They lead to the old place. Keep them only if they still work for \(place)."
        guard commute.orderedRoutes.contains(where: { $0.source == .recorded }) else { return question }
        return question + " Steddi can't rebuild the ones it recorded. One drive is enough to save a route again."
    }

    /// Commutes and routes saved by earlier versions get today's automatic names.
    static func updateAutomaticNames(in context: ModelContext) {
        for commute in (try? context.fetch(FetchDescriptor<Commute>())) ?? [] {
            if commute.hasAutomaticName { commute.useAutomaticName() }
            RouteNames.fillMissing(in: commute)
        }
        if context.hasChanges { try? context.save() }
    }

    /// Call before a place is deleted: without it nothing shows that a commute's name was made from it.
    static func dropAutomaticNames(using place: PinnedLocation) {
        for commute in (place.commutesAsOrigin ?? []) + (place.commutesAsDestination ?? [])
        where commute.hasAutomaticName {
            commute.name = Commute.automaticName(nil, nil)
        }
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

    /// iOS shows its question once, so it is asked only when alerts could arrive.
    static func shouldAskPermission(
        alertsOn: Bool, onInSettings: Bool, permission: UNAuthorizationStatus?
    ) -> Bool {
        alertsOn && onInSettings && permission == .notDetermined
    }

    static func alertsFooter(
        alertsOn: Bool, onInSettings: Bool, permission: UNAuthorizationStatus?, knowsDeparture: Bool,
        canCheckInBackground: Bool = true
    ) -> String {
        if !alertsOn { return "Steddi won't tell you when this commute is slower than usual." }
        if !onInSettings { return "Commute alerts are off in Settings, so this commute gets none." }
        if permission == .denied {
            return "Notifications are off for Steddi in iOS Settings, so no alerts can arrive."
        }
        if permission == .notDetermined {
            return "No alerts can arrive until you allow notifications."
        }
        if !canCheckInBackground {
            return "Background App Refresh is off for Steddi in iOS Settings, so no checks can run."
        }
        if !knowsDeparture {
            return "Alerts start once Steddi knows when you leave. Set a schedule above, or drive this commute about five times."
        }
        return "Steddi checks traffic and weather before you leave and tells you how much earlier to go. No alerts arrive during quiet hours."
    }

    /// Checks begin while the departure window is still this far off, on top of the chosen lead.
    static func checkingStarts(leadMinutes: Int) -> String {
        "Start checking \(leadMinutes + CommuteNotificationDecisionEngine.departureWindowMinutes) min before"
    }

    /// Weekday numbers stored as "2,3,4" (Sunday is 1).
    static func days(from stored: String?) -> Set<Int> {
        Set((stored ?? "").split(separator: ",").compactMap { Int($0) })
    }

    static func stored(_ days: Set<Int>) -> String {
        days.sorted().map(String.init).joined(separator: ",")
    }
}

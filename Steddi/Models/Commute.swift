import Foundation
import SwiftData

@Model
final class Commute {
    var id: UUID
    var name: String
    var origin: PinnedLocation?
    var destination: PinnedLocation?
    var thresholdPercentage: Double  // Base percentage for reroute sensitivity (e.g., 0.20 = 20%)
    var hardMinuteFloor: Int?        // Optional hard minute floor for long drives (e.g., 10)
    var isActive: Bool
    var createdAt: Date

    // Route preferences (nil = use global defaults from Settings)
    var avoidsTolls: Bool?
    var avoidsHighways: Bool?
    var skipRoutePreview: Bool?  // Skip the route preview screen for this commute

    // Schedule-based direction rules
    var scheduleToDestDays: String?      // e.g. "2,3,4,5,6" (weekday components, Sun=1..Sat=7)
    var scheduleToDestStartHour: Int?    // e.g. 6
    var scheduleToDestEndHour: Int?      // e.g. 10
    var scheduleToOriginDays: String?    // e.g. "2,3,4,5,6"
    var scheduleToOriginStartHour: Int?  // e.g. 15
    var scheduleToOriginEndHour: Int?    // e.g. 19
    /// When the driver last changed the days or hours; drives from before say less about when they leave now.
    var scheduleChangedAt: Date?

    // Smart-commute notification settings (defaults enable lightweight migration)
    var notificationsEnabled: Bool = true
    var quietHoursStart: Int? = nil        // Hour 0–23, e.g. 22 (10pm)
    var quietHoursEnd: Int? = nil          // Hour 0–23, e.g. 7 (7am)
    var notificationLeadMinutes: Int = 15  // How early to alert (15–120 min)

    @Relationship(deleteRule: .cascade)
    var routes: [Route]?

    @Relationship(deleteRule: .cascade, inverse: \CommuteTrip.commute)
    var trips: [CommuteTrip]?

    /// Kept after the commute is deleted; the nullify rule lives on `DriveRecord.associatedCommute`.
    var driveRecords: [DriveRecord]?

    /// Changes whenever a day or an hour does.
    var scheduleKey: String {
        let hours = [
            scheduleToDestStartHour, scheduleToDestEndHour, scheduleToOriginStartHour, scheduleToOriginEndHour
        ]
        let days = [scheduleToDestDays, scheduleToOriginDays].map { $0 ?? "-" }
        return (days + hours.map { "\($0 ?? -1)" }).joined(separator: ";")
    }

    /// There are commutes, and the driver has turned every one off.
    static func areAllPaused(in context: ModelContext) -> Bool {
        let isOn = #Predicate<Commute> { $0.isActive }
        guard let on = try? context.fetchCount(FetchDescriptor<Commute>(predicate: isOn)),
              let all = try? context.fetchCount(FetchDescriptor<Commute>()) else { return false }
        return on == 0 && all > 0
    }

    /// All routes sorted by rank
    var orderedRoutes: [Route] {
        (routes ?? []).sorted { $0.rank < $1.rank }
    }

    /// Routes for a specific direction, sorted by rank
    func orderedRoutes(for direction: CommuteDirection) -> [Route] {
        (routes ?? []).filter { $0.direction == direction }.sorted { $0.rank < $1.rank }
    }

    /// Saved routes that still run between this commute's places.
    func drivableRoutes(for direction: CommuteDirection) -> [Route] {
        orderedRoutes(for: direction).filter { CommuteRouteCheck.fits($0, commute: self) }
    }

    func preferredRoute(for direction: CommuteDirection) -> Route? {
        drivableRoutes(for: direction).first
    }

    /// First usable route in either direction.
    var preferredRoute: Route? {
        orderedRoutes.first { CommuteRouteCheck.fits($0, commute: self) }
    }

    /// Saved routes that no longer lead between this commute's places, such as after a job change.
    var outdatedRoutes: [Route] {
        orderedRoutes.filter { !CommuteRouteCheck.fits($0, commute: self) }
    }

    func startPlace(for direction: CommuteDirection) -> PinnedLocation? {
        direction == .originToDestination ? origin : destination
    }

    func targetPlace(for direction: CommuteDirection) -> PinnedLocation? {
        direction == .originToDestination ? destination : origin
    }

    /// True when a place was deleted, so the commute cannot start until a new one is picked.
    var needsPlace: Bool { origin == nil || destination == nil }

    init(
        name: String,
        origin: PinnedLocation? = nil,
        destination: PinnedLocation? = nil,
        thresholdPercentage: Double = 0.20,
        hardMinuteFloor: Int? = 10
    ) {
        self.id = UUID()
        self.name = name
        self.origin = origin
        self.destination = destination
        self.thresholdPercentage = thresholdPercentage
        self.hardMinuteFloor = hardMinuteFloor
        self.isActive = true
        self.createdAt = Date()
    }
}

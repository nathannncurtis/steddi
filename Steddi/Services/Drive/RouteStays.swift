import Foundation

/// The roads a driver keeps turning down, kept from one drive to the next. After enough days the
/// usual saving no longer asks.
struct RouteStays {
    static let key = "steddi.routeStays"
    static let daysBeforeQuiet = 3
    static let marginSeconds: TimeInterval = 300
    static let lifetimeDays = 30

    struct Way: Equatable {
        let commuteID: UUID
        let direction: CommuteDirection
        /// The commute's routes in the driver's order.
        let order: [UUID]
    }

    private struct Entry: Codable {
        var days: Int
        var lastDay: Date
        var largestSaving: TimeInterval
        var order: [UUID]
    }

    private let defaults: UserDefaults
    private let calendar: Calendar

    init(defaults: UserDefaults = .standard, calendar: Calendar = .current) {
        self.defaults = defaults
        self.calendar = calendar
    }

    func noteStay(on routeID: UUID, way: Way, savingsSeconds: TimeInterval, now: Date) {
        var entries = live(now: now)
        let today = calendar.startOfDay(for: now)
        let id = Self.id(routeID, way)
        if var entry = entries[id], Self.isSameOrder(entry.order, way.order) {
            if entry.lastDay != today { entry.days += 1 }
            entry.lastDay = today
            entry.largestSaving = max(entry.largestSaving, savingsSeconds)
            entry.order = way.order
            entries[id] = entry
        } else {
            entries[id] = Entry(days: 1, lastDay: today, largestSaving: savingsSeconds, order: way.order)
        }
        save(entries)
    }

    /// The driver took this road, so it may ask again.
    func forget(_ routeID: UUID, way: Way) {
        var entries = all()
        guard entries.removeValue(forKey: Self.id(routeID, way)) != nil else { return }
        save(entries)
    }

    /// Roads that no longer ask, each with the saving it has to reach first.
    func quieted(on way: Way, now: Date) -> [UUID: TimeInterval] {
        let entries = live(now: now)
        return way.order.reduce(into: [:]) { found, routeID in
            guard let entry = entries[Self.id(routeID, way)], entry.days >= Self.daysBeforeQuiet,
                  Self.isSameOrder(entry.order, way.order) else { return }
            found[routeID] = entry.largestSaving + Self.marginSeconds
        }
    }

    /// A route added or deleted does not change how the others rank.
    private static func isSameOrder(_ a: [UUID], _ b: [UUID]) -> Bool {
        let shared = Set(a).intersection(b)
        return a.filter(shared.contains) == b.filter(shared.contains)
    }

    private static func id(_ routeID: UUID, _ way: Way) -> String {
        "\(way.commuteID.uuidString)|\(way.direction.rawValue)|\(routeID.uuidString)"
    }

    private func live(now: Date) -> [String: Entry] {
        guard let oldest = calendar.date(byAdding: .day, value: -Self.lifetimeDays, to: now) else { return all() }
        return all().filter { $0.value.lastDay >= oldest }
    }

    private func all() -> [String: Entry] {
        guard let data = defaults.data(forKey: Self.key) else { return [:] }
        return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
    }

    private func save(_ entries: [String: Entry]) {
        defaults.set(try? JSONEncoder().encode(entries), forKey: Self.key)
    }
}

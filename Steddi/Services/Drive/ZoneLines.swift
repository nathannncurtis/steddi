import CoreLocation
import Foundation

/// How a route stands to the driver's no-go zones: around them, or through them.
struct ZoneNote: Codable, Equatable, Sendable {
    /// Less than this much longer is not worth a number.
    static let worthSayingMinutes = 3

    var isAvoided: Bool
    var zoneIDs: [UUID]
    var names: String
    /// How much longer than the road it replaces; nil when that road's time is unknown.
    var extraSeconds: TimeInterval?

    var label: String { isAvoided ? "Avoiding \(names)" : "Goes through \(names)" }

    var extraMinutes: Int? { extraSeconds.map { Int(($0 / 60).rounded()) } }

    /// For a route that avoids its zones.
    var spoken: String {
        guard let minutes = extraMinutes, minutes >= Self.worthSayingMinutes else { return "Going around \(names)" }
        return "Going around \(names), about \(minutes) minutes longer"
    }
}

extension ZoneAvoidanceService {
    /// Marks each route against the road the driver would take without zones: `usual`, or the first route.
    func marked(_ routes: [FetchedRoute], insteadOf usual: [CLLocationCoordinate2D]? = nil) -> [FetchedRoute] {
        guard !zones.isEmpty, let line = usual ?? routes.first?.polyline else { return routes }
        let replaced = usual == nil ? routes.first : routes.first { DriveRouteChoice.follows($0.polyline, line) }
        let avoided = validate(
            ZoneCandidate(coordinates: line, duration: replaced?.expectedTravelTime ?? 0)
        ).violatedZones
        return routes.map { route in
            let crossed = validate(route.zoneCandidate).violatedZones
            let zones = crossed.isEmpty ? avoided : crossed
            guard !zones.isEmpty else { return route }
            var route = route
            route.zoneNote = ZoneNote(
                isAvoided: crossed.isEmpty, zoneIDs: zones.map(\.id), names: RouteValidationResult.names(zones),
                extraSeconds: crossed.isEmpty
                    ? replaced.map { route.expectedTravelTime - $0.expectedTravelTime } : nil
            )
            return route
        }
    }

    /// The zones a marked route goes around.
    func avoided(by route: FetchedRoute) -> [ZoneSnapshot] {
        guard let note = route.zoneNote, note.isAvoided else { return [] }
        return zones.filter { note.zoneIDs.contains($0.id) }
    }
}

/// What has been said about no-go zones on each commute, so the same line is not heard every morning.
struct ZoneLineMemory {
    static let key = "noGoZoneLines"
    /// A way around this much longer than last time is worth saying again.
    static let longerMinutes = 5
    private static let unknownMinutes = -1

    var defaults: UserDefaults = .standard

    /// Whether to say the way around aloud. Remembers how much longer it was either way.
    func saysAround(_ note: ZoneNote, commuteID: UUID, direction: CommuteDirection) -> Bool {
        var lines = said
        var isNews = false
        for id in note.zoneIDs {
            let key = "\(commuteID)-\(direction.rawValue)-around-\(id)"
            let last = lines[key]
            if let last {
                if let minutes = note.extraMinutes, last != Self.unknownMinutes,
                   minutes >= last + Self.longerMinutes { isNews = true }
            } else {
                isNews = true
            }
            lines[key] = note.extraMinutes.map { max(0, $0) } ?? last ?? Self.unknownMinutes
        }
        defaults.set(lines, forKey: Self.key)
        return isNews
    }

    func saysThrough(_ zoneIDs: [UUID], commuteID: UUID, direction: CommuteDirection) -> Bool {
        var lines = said
        let keys = zoneIDs.map { "\(commuteID)-\(direction.rawValue)-through-\($0)" }
        let isNews = keys.contains { lines[$0] == nil }
        keys.forEach { lines[$0] = Self.unknownMinutes }
        defaults.set(lines, forKey: Self.key)
        return isNews
    }

    private var said: [String: Int] { defaults.dictionary(forKey: Self.key) as? [String: Int] ?? [:] }
}

/// The no-go zones on the route being driven: a short line at the start, and one more just before each zone.
struct ZoneLines {
    static let shownSeconds: TimeInterval = 10
    static let leadSeconds = 90.0
    /// Slow traffic is told at least this far ahead.
    static let leastLeadMeters = 400.0
    /// A zone this close was just named at the start.
    static let startCoversMeters = 1_600.0
    private static let slowestMPS = 5.0

    /// A zone the car is about to reach.
    struct Ahead: Equatable {
        let id: UUID
        let name: String
        let start: Double

        var key: String { "zone-\(id)" }
    }

    private struct OnRoute {
        let zone: ZoneSnapshot
        let visits: [ZoneVisit]
    }

    private struct Shown {
        let text: String
        let until: Date
        /// Where the last zone it names is behind the car.
        let end: Double
        let ahead: Ahead?
    }

    private var onRoute: [OnRoute] = []
    private var named: Set<UUID> = []
    private var announced: Set<UUID> = []
    private var shown: Shown?

    var text: String? { shown?.text }
    var ahead: Ahead? { shown?.ahead }

    /// Takes up a new route. Zones already named on this drive stay named.
    mutating func follow(_ route: ZoneCandidate, zones: ZoneAvoidanceService) {
        shown = nil
        onRoute = zones.validate(route, timing: .anyTime).violations.map { OnRoute(zone: $0.zone, visits: $0.visits) }
    }

    /// Shows the zones the route crosses that this drive has not named yet, and returns them.
    mutating func name(_ crossed: [ZoneSnapshot], now: Date) -> [ZoneSnapshot] {
        let fresh = crossed.filter { named.insert($0.id).inserted }
        guard !fresh.isEmpty else { return [] }
        let ids = Set(fresh.map(\.id))
        let end = onRoute.filter { ids.contains($0.zone.id) }.flatMap(\.visits).map(\.end).max()
        show(fresh, until: end ?? .infinity, ahead: nil, now: now)
        return fresh
    }

    /// The start line was spoken, so a zone right after the start is not spoken again.
    mutating func startWasSpoken(at along: Double) {
        for entry in onRoute where named.contains(entry.zone.id)
            && entry.visits.contains(where: { $0.start <= along + Self.startCoversMeters }) {
            announced.insert(entry.zone.id)
        }
    }

    /// The zone to announce now, once: about a minute and a half ahead, if it is open when the car gets there.
    mutating func approach(along: Double, speed: Double, now: Date, calendar: Calendar = .current) -> Ahead? {
        let pace = max(speed, Self.slowestMPS)
        let lead = max(Self.leastLeadMeters, speed * Self.leadSeconds)
        for entry in onRoute where !announced.contains(entry.zone.id) {
            guard let visit = entry.visits.filter({ $0.start > along }).min(by: { $0.start < $1.start }),
                  visit.start - along <= lead else { continue }
            if let window = entry.zone.timeWindow, !ZoneValidationEngine.isActive(
                window, from: now.addingTimeInterval((visit.start - along) / pace),
                to: now.addingTimeInterval((visit.end - along) / pace), calendar: calendar
            ) { continue }
            announced.insert(entry.zone.id)
            named.insert(entry.zone.id)
            let ahead = Ahead(
                id: entry.zone.id, name: RouteValidationResult.names([entry.zone]), start: visit.start
            )
            show([entry.zone], until: visit.end, ahead: ahead, now: now)
            return ahead
        }
        return nil
    }

    mutating func expire(along: Double?, now: Date) {
        guard let shown, now >= shown.until || (along ?? 0) > shown.end else { return }
        self.shown = nil
    }

    private mutating func show(_ zones: [ZoneSnapshot], until end: Double, ahead: Ahead?, now: Date) {
        shown = Shown(
            text: "Your route goes through \(RouteValidationResult.names(zones))",
            until: now.addingTimeInterval(Self.shownSeconds), end: end, ahead: ahead
        )
    }
}

/// Looking for a way around a zone while the car already drives the saved route.
struct WayAroundSearch {
    /// How long a start waits for the answer.
    static let startSeconds = 3.0
    /// A zone this close to the start is settled before setting off, and no later than this before it on the way.
    static let nearMeters = 805.0
    static let parkedMeters = 45.0
    static let splitSeconds = 30.0
    private static let sameRoadMeters = 40.0
    private static let stepMeters = 50.0

    /// Finished looking, with or without a clear road.
    struct Answer {
        let choice: DriveRouteChoice.Start?
    }

    let answer: Task<Answer, Never>
    let startedAt: CLLocationCoordinate2D?
    /// Past this point on the saved route it is too late.
    let decideBy: Double

    /// Whether the driver has room to take `line`: still parked, or the roads part well ahead.
    func canTake(
        _ line: [CLLocationCoordinate2D],
        insteadOf current: [CLLocationCoordinate2D],
        at position: CLLocationCoordinate2D,
        along: Double,
        speed: Double
    ) -> Bool {
        if let startedAt, DriveGeometry.meters(startedAt, position) < Self.parkedMeters { return true }
        let cumulative = RouteGeometry.cumulativeDistances(current)
        let room = max(Self.nearMeters, speed * Self.splitSeconds)
        return stride(from: 0.0, through: room, by: Self.stepMeters).allSatisfy { ahead in
            guard let point = RouteGeometry.coordinate(
                atDistance: along + ahead, polyline: current, cumulative: cumulative
            ) else { return false }
            return RouteGeometry.distance(from: point, toPolyline: line) <= Self.sameRoadMeters
        }
    }
}

import Foundation
import CoreLocation

/// The road the app gave to keep clear of no-go zones.
struct ZoneDetour: Codable, Equatable {
    struct Zone: Codable, Equatable {
        let id: UUID
        let name: String
    }

    /// Encoded; the app can give a better one on the way.
    private(set) var lines: [String]
    /// The zones that are always on. Empty when one that only counts at some hours was in the way too.
    let lastingZones: [Zone]

    init?(around zones: [ZoneSnapshot], line: [CLLocationCoordinate2D]) {
        guard !zones.isEmpty, line.count >= 2 else { return nil }
        lines = [Self.encoded(line)]
        lastingZones = zones.allSatisfy { $0.timeWindow == nil }
            ? zones.map { Zone(id: $0.id, name: RouteValidationResult.names([$0])) } : []
    }

    mutating func add(_ line: [CLLocationCoordinate2D]) {
        lines.append(Self.encoded(line))
    }

    func begins(with line: [CLLocationCoordinate2D]) -> Bool { lines.first == Self.encoded(line) }

    func covers(_ drive: [GPSPoint]) -> Bool {
        !CommuteRouteCheck.differs(drive, from: lines.map { PolylineEncoder.decode($0, precision: 6) })
    }

    private static func encoded(_ line: [CLLocationCoordinate2D]) -> String {
        PolylineEncoder.encode(line, precision: 6)
    }
}

/// What the driver answered when asked to save the way they drove. Read from disk each time, so erasing
/// the app's data takes it along.
@MainActor
final class RouteSaveAnswers {
    static let shared = RouteSaveAnswers()
    static let key = "steddi.routeSaveAnswers"

    static let swipesForNo = 2
    static let drivesAfterNo = 3
    static let daysAfterNo = 30
    static let drivesBesideSaved = 2
    static let daysBesideSaved = 14
    private static let keptQuestions = 10
    private static let linePoints = 400.0

    private struct Way: Codable {
        let id: UUID
        let commuteID: UUID
        let direction: CommuteDirection
        let line: String
        var drivenAt: [Date] = []
        var swipes = 0
        var noes = 0
        var saidNoAt: Date?
    }

    private struct Question: Codable {
        let driveID: UUID
        let commuteID: UUID
        let direction: CommuteDirection
        /// Nil for a question about the way around a zone.
        let wayID: UUID?
        let zones: [ZoneDetour.Zone]
        var isSeen = false
    }

    private struct AskedZone: Codable, Equatable {
        let zoneID: UUID
        let commuteID: UUID
        let direction: CommuteDirection
    }

    private struct Stored: Codable {
        var ways: [Way] = []
        var questions: [Question] = []
        var askedZones: [AskedZone] = []
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Notes a finished drive that no saved route covers, and says whether to ask about it.
    func shouldAsk(
        about drive: [GPSPoint], driveID: UUID, commuteID: UUID, direction: CommuteDirection,
        hasSavedRoute: Bool, detour: ZoneDetour?, now: Date
    ) -> Bool {
        var stored = load()
        defer { save(stored) }
        if let detour, detour.covers(drive) {
            let isNew = detour.lastingZones.contains { zone in
                !stored.askedZones.contains(AskedZone(zoneID: zone.id, commuteID: commuteID, direction: direction))
            }
            guard isNew else { return false }
            add(Question(
                driveID: driveID, commuteID: commuteID, direction: direction, wayID: nil, zones: detour.lastingZones
            ), to: &stored)
            return true
        }

        let index = wayIndex(of: drive, commuteID: commuteID, direction: direction, in: &stored)
        stored.ways[index].drivenAt.append(now)
        let way = stored.ways[index]
        func drives(since start: Date) -> Int { way.drivenAt.filter { $0 > start }.count }
        let asks: Bool
        switch way.noes {
        case 0 where hasSavedRoute:
            asks = drives(since: now.addingTimeInterval(-Double(Self.daysBesideSaved) * 86_400)) >= Self.drivesBesideSaved
        case 0:
            asks = true
        case 1:
            let window = now.addingTimeInterval(-Double(Self.daysAfterNo) * 86_400)
            asks = drives(since: max(window, way.saidNoAt ?? window)) >= Self.drivesAfterNo
        default:
            asks = false
        }
        if asks {
            add(Question(
                driveID: driveID, commuteID: commuteID, direction: direction, wayID: way.id, zones: []
            ), to: &stored)
        }
        return asks
    }

    /// "School zone" when the question is about the way around it.
    func zoneNames(driveID: UUID) -> String? {
        guard let zones = load().questions.first(where: { $0.driveID == driveID })?.zones, !zones.isEmpty else { return nil }
        return zones.map(\.name).formatted(.list(type: .and))
    }

    /// The driver has the question in front of them. One that never got this far counts for nothing.
    func seen(driveID: UUID) {
        update(driveID) { question, stored in
            question.isSeen = true
            Self.markAsked(question, in: &stored)
            return true
        }
    }

    func declined(driveID: UUID, now: Date = Date()) {
        update(driveID) { question, stored in
            Self.markAsked(question, in: &stored)
            Self.change(question, in: &stored) { Self.countNo(&$0, now: now) }
            return false
        }
    }

    func swipedAway(driveID: UUID, now: Date = Date()) {
        update(driveID) { question, stored in
            guard question.isSeen else { return true }
            Self.change(question, in: &stored) { way in
                way.swipes += 1
                if way.swipes >= Self.swipesForNo { Self.countNo(&way, now: now) }
            }
            return false
        }
    }

    /// The driver went on to plan the route by hand, which is neither a yes nor a no.
    func setAside(driveID: UUID) {
        update(driveID) { _, _ in false }
    }

    /// A saved way starts over, should its route be deleted later.
    func saved(
        _ line: [CLLocationCoordinate2D], driveID: UUID?, commuteID: UUID, direction: CommuteDirection
    ) {
        var stored = load()
        stored.questions.removeAll { $0.driveID == driveID }
        stored.ways.removeAll {
            $0.commuteID == commuteID && $0.direction == direction
                && !CommuteRouteCheck.differs(line, from: [PolylineEncoder.decode($0.line, precision: 6)])
        }
        save(stored)
    }

    func forget(commuteID: UUID) {
        var stored = load()
        stored.ways.removeAll { $0.commuteID == commuteID }
        stored.questions.removeAll { $0.commuteID == commuteID }
        stored.askedZones.removeAll { $0.commuteID == commuteID }
        save(stored)
    }

    // MARK: - Private

    private func wayIndex(
        of drive: [GPSPoint], commuteID: UUID, direction: CommuteDirection, in stored: inout Stored
    ) -> Int {
        let oldest = (drive.last?.timestamp ?? Date()).addingTimeInterval(-Double(Self.daysAfterNo) * 86_400)
        for index in stored.ways.indices { stored.ways[index].drivenAt.removeAll { $0 < oldest } }
        stored.ways.removeAll { $0.drivenAt.isEmpty && $0.noes == 0 }
        if let known = stored.ways.firstIndex(where: {
            $0.commuteID == commuteID && $0.direction == direction
                && !CommuteRouteCheck.differs(drive, from: [PolylineEncoder.decode($0.line, precision: 6)])
        }) { return known }
        stored.ways.append(Way(
            id: UUID(), commuteID: commuteID, direction: direction,
            line: PolylineEncoder.encode(Self.thinned(drive.map(\.coordinate)), precision: 6)
        ))
        return stored.ways.count - 1
    }

    private static func thinned(_ line: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
        guard let first = line.first, let last = line.last else { return line }
        let spacing = max(25, (RouteGeometry.cumulativeDistances(line).last ?? 0) / linePoints)
        var kept = [first]
        for point in line where RouteGeometry.haversineDistance(from: kept[kept.count - 1], to: point) >= spacing {
            kept.append(point)
        }
        return kept + [last]
    }

    private func add(_ question: Question, to stored: inout Stored) {
        stored.questions.removeAll { $0.driveID == question.driveID }
        stored.questions.append(question)
        stored.questions.removeFirst(max(0, stored.questions.count - Self.keptQuestions))
    }

    /// The closure says whether the question is still open.
    private func update(_ driveID: UUID, _ change: (inout Question, inout Stored) -> Bool) {
        var stored = load()
        guard let index = stored.questions.firstIndex(where: { $0.driveID == driveID }) else { return }
        var question = stored.questions.remove(at: index)
        if change(&question, &stored) { stored.questions.insert(question, at: index) }
        save(stored)
    }

    private static func markAsked(_ question: Question, in stored: inout Stored) {
        for zone in question.zones {
            let asked = AskedZone(zoneID: zone.id, commuteID: question.commuteID, direction: question.direction)
            if !stored.askedZones.contains(asked) { stored.askedZones.append(asked) }
        }
    }

    private static func change(_ question: Question, in stored: inout Stored, _ body: (inout Way) -> Void) {
        guard let index = stored.ways.firstIndex(where: { $0.id == question.wayID }) else { return }
        body(&stored.ways[index])
    }

    private static func countNo(_ way: inout Way, now: Date) {
        way.noes += 1
        way.saidNoAt = now
        way.swipes = 0
    }

    private func load() -> Stored {
        guard let data = defaults.data(forKey: Self.key) else { return Stored() }
        return (try? JSONDecoder().decode(Stored.self, from: data)) ?? Stored()
    }

    private func save(_ stored: Stored) {
        guard let data = try? JSONEncoder().encode(stored) else { return }
        defaults.set(data, forKey: Self.key)
    }
}

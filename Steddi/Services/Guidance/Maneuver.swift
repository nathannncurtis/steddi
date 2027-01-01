import Foundation
import CoreLocation

/// Transport form of one maneuver, shared by every route producer, saved routes and the engine.
/// The instruction is performed AT `coordinate`; `distance` is the length of the leg leading up to it.
struct NavStep {
    let instruction: String
    let distance: Double
    let coordinate: CLLocationCoordinate2D
    let maneuverSymbol: String
    /// Planned seconds for the lead-up leg, when the producer knows it.
    let duration: TimeInterval?
    /// Set by producers that know the maneuver itself; nil means it is read from the wording.
    let kind: ManeuverKind?
    let side: ManeuverSide?
    let roadAfter: String?
    let trait: ManeuverTrait?

    init(
        instruction: String,
        distance: Double,
        coordinate: CLLocationCoordinate2D,
        maneuverSymbol: String,
        duration: TimeInterval? = nil,
        kind: ManeuverKind? = nil,
        side: ManeuverSide? = nil,
        roadAfter: String? = nil,
        trait: ManeuverTrait? = nil
    ) {
        self.instruction = instruction
        self.distance = distance
        self.coordinate = coordinate
        self.maneuverSymbol = maneuverSymbol
        self.duration = duration
        self.kind = kind
        self.side = side
        self.roadAfter = roadAfter
        self.trait = trait
    }

    func moved(to coordinate: CLLocationCoordinate2D) -> NavStep {
        NavStep(
            instruction: instruction, distance: distance, coordinate: coordinate, maneuverSymbol: maneuverSymbol,
            duration: duration, kind: kind, side: side, roadAfter: roadAfter, trait: trait
        )
    }

    func lengthened(by meters: Double) -> NavStep {
        NavStep(
            instruction: instruction, distance: distance + meters, coordinate: coordinate,
            maneuverSymbol: maneuverSymbol, duration: duration, kind: kind, side: side, roadAfter: roadAfter, trait: trait
        )
    }
}

enum ManeuverKind: String, Sendable {
    case depart, turn, bear, sharp, uturn, merge, rampOn, exit, fork, roundabout, continueOn, arrive

    /// Kinds after which the car is on a different road.
    var changesRoad: Bool {
        switch self {
        case .depart, .continueOn, .arrive: return false
        default: return true
        }
    }

    var isFreewayKind: Bool {
        self == .exit || self == .merge || self == .fork
    }
}

/// What the roads themselves say about a maneuver and its wording does not.
enum ManeuverTrait: String, Sendable {
    /// There is no other way on, so there is nothing to choose.
    case onlyWay
    /// The road being driven is a freeway and divides here.
    case freewaySplit
}

enum ManeuverSide: String, Sendable {
    case left, right, none

    /// Nil when the side is not known.
    var words: String? {
        switch self {
        case .left: return "On the left"
        case .right: return "On the right"
        case .none: return nil
        }
    }
}

struct Maneuver {
    /// Index in route order.
    let id: Int
    /// Meters from the route start to the maneuver point.
    let along: Double
    let coordinate: CLLocationCoordinate2D
    let kind: ManeuverKind
    let side: ManeuverSide
    let bearingIn: Double?
    let bearingOut: Double?
    let roadAfter: String?
    let display: String
    let spoken: String
    let symbol: String
    /// Meters from the previous maneuver.
    let leadDistance: Double
    let plannedLeadSeconds: TimeInterval?
    var trait: ManeuverTrait? = nil

    /// Lane choices at speed: exits, and forks of a freeway itself.
    var isFreewayChoice: Bool {
        kind == .exit || (kind == .fork && trait == .freewaySplit)
    }
}

/// Reads kind, side and road out of instruction text. Every producer's wording passes through here once.
enum ManeuverText {

    static func ordinal(_ number: Int) -> String {
        switch number {
        case 1: return "1st"
        case 2: return "2nd"
        case 3: return "3rd"
        default: return "\(number)th"
        }
    }

    static func isNotice(_ instruction: String) -> Bool {
        instruction.lowercased().hasPrefix("prepare to park")
    }

    static func kind(of instruction: String, symbol: String = "") -> ManeuverKind {
        let lower = action(of: instruction)
        if symbol == "flag.fill" || lower.contains("arrive") || lower.contains("destination") { return .arrive }
        if symbol == "location.fill" || instruction.lowercased().hasPrefix("head ") || lower.hasPrefix("depart") || lower.hasPrefix("start") {
            return .depart
        }
        if lower.contains("u-turn") || lower.contains("uturn") { return .uturn }
        if lower.contains("roundabout") || lower.contains("rotary") { return .roundabout }
        if lower.contains("exit") { return .exit }
        if lower.contains("turn left") || lower.contains("turn right") { return .turn }
        if lower.contains("merge") { return .merge }
        if lower.range(of: #"\bramp\b"#, options: .regularExpression) != nil { return .rampOn }
        if lower.contains("keep left") || lower.contains("keep right") || lower.contains("fork") { return .fork }
        if lower.contains("sharp") { return .sharp }
        if lower.contains("bear ") || lower.contains("slight") { return .bear }
        if side(of: instruction) != .none, !lower.hasPrefix("continue") { return .turn }
        return .continueOn
    }

    /// What to do, without the road's name: "Turn right onto Bear Creek Road" is a turn, not a bear.
    private static func action(of instruction: String) -> String {
        let lower = instruction.lowercased()
        let end = [" onto ", " on ", " toward "].compactMap { lower.range(of: $0)?.lowerBound }.min()
        return end.map { String(lower[..<$0]) } ?? lower
    }

    static func side(of instruction: String) -> ManeuverSide {
        let lower = instruction.lowercased()
        let left = lower.range(of: #"\bleft\b"#, options: .regularExpression)
        let right = lower.range(of: #"\bright\b"#, options: .regularExpression)
        switch (left, right) {
        case let (l?, r?): return l.lowerBound < r.lowerBound ? .left : .right
        case (_?, nil): return .left
        case (nil, _?): return .right
        default: return .none
        }
    }

    /// The road the car is on after the maneuver: the text after "onto" or "on", without a "toward" clause.
    static func roadAfter(_ instruction: String) -> String? {
        var name: String?
        if let onto = instruction.range(of: " onto ", options: .caseInsensitive) {
            name = String(instruction[onto.upperBound...])
        } else if let on = instruction.range(of: " on ", options: .caseInsensitive) {
            name = String(instruction[on.upperBound...])
        }
        guard var road = name else { return nil }
        if let toward = road.range(of: " toward ", options: .caseInsensitive) {
            road = String(road[..<toward.lowerBound])
        }
        road = road.trimmingCharacters(in: .whitespaces)
        let lower = road.lowercased()
        if lower.hasPrefix("your ") || lower == "the left" || lower == "the right" { return nil }
        return road.isEmpty ? nil : road
    }

    static func symbol(kind: ManeuverKind, side: ManeuverSide) -> String {
        switch kind {
        case .depart: return "location.fill"
        case .arrive: return "flag.fill"
        case .uturn: return "arrow.uturn.down"
        case .roundabout: return "arrow.triangle.2.circlepath"
        case .merge: return "arrow.merge"
        case .rampOn, .exit: return side == .left ? "arrow.up.left" : "arrow.up.right"
        case .bear, .fork:
            switch side {
            case .left: return "arrow.up.left"
            case .right: return "arrow.up.right"
            case .none: return "arrow.up"
            }
        case .turn, .sharp:
            switch side {
            case .left: return "arrow.turn.up.left"
            case .right: return "arrow.turn.up.right"
            case .none: return "arrow.up"
            }
        case .continueOn: return "arrow.up"
        }
    }

    /// Typical free-flow speed in m/s for a leg, from the road it runs on and its length.
    static func classSpeedMPS(road: String?, legMeters: Double) -> Double {
        if let road, !road.isEmpty {
            return NavigationEngine.estimateSpeedLimit(from: "onto \(road)") * 0.44704
        }
        if legMeters >= 3000 { return 27 }
        if legMeters >= 1000 { return 18 }
        return 11
    }
}

/// Where a stretch of the active route came from.
enum RouteSpanOrigin: Equatable {
    case saved(routeID: UUID)
    case connector
    case live
}

struct RouteSpan: Equatable {
    let fromAlong: Double
    let toAlong: Double
    let origin: RouteSpanOrigin
}

/// A route ready for guidance: geometry, maneuvers in driving order and the planned-time curve.
struct GuidanceRoute {
    let polyline: [CLLocationCoordinate2D]
    let cumulative: [Double]
    /// Never empty: the first is the depart at 0 and the last is the arrival at `totalDistance`.
    let maneuvers: [Maneuver]
    let totalDistance: Double
    let plan: PlannedTimeCurve
    /// Contiguous stretches covering the route, each tagged with where it came from.
    let spans: [RouteSpan]

    static let empty = GuidanceRoute(polyline: [], steps: [], expectedTravelTime: nil)

    init(
        polyline: [CLLocationCoordinate2D],
        steps: [NavStep],
        expectedTravelTime: TimeInterval?,
        spans: [RouteSpan]? = nil
    ) {
        let cumulative = RouteGeometry.cumulativeDistances(polyline)
        let total = cumulative.last ?? 0
        let maneuvers = Self.buildManeuvers(polyline: polyline, cumulative: cumulative, total: total, steps: steps)
        self.polyline = polyline
        self.cumulative = cumulative
        self.totalDistance = total
        self.maneuvers = maneuvers
        self.plan = PlannedTimeCurve(maneuvers: maneuvers, totalDistance: total, expectedTravelTime: expectedTravelTime)
        self.spans = spans ?? [RouteSpan(fromAlong: 0, toAlong: total, origin: .live)]
    }

    func spanOrigin(at along: Double) -> RouteSpanOrigin {
        spans.first { along >= $0.fromAlong && along <= $0.toAlong }?.origin ?? .live
    }

    /// The maneuvers in transport form. Feeding this back into `init` gives the same maneuvers.
    var navSteps: [NavStep] {
        maneuvers.map {
            NavStep(
                instruction: $0.display,
                distance: $0.leadDistance,
                coordinate: $0.coordinate,
                maneuverSymbol: $0.symbol,
                duration: $0.plannedLeadSeconds,
                kind: $0.kind,
                side: $0.side,
                roadAfter: $0.roadAfter
            )
        }
    }

    func bearing(at along: Double, lookAhead: Double = 25) -> Double? {
        RouteGeometry.bearing(atDistance: along, polyline: polyline, cumulative: cumulative, lookAheadMeters: lookAhead)
    }

    /// The road being driven at `along`: the last passed maneuver's `roadAfter`.
    func road(at along: Double) -> String {
        var road = ""
        for maneuver in maneuvers where maneuver.along <= along + 1 {
            if let after = maneuver.roadAfter {
                road = after
            } else if maneuver.kind.changesRoad {
                road = ""
            }
        }
        return road
    }

    /// Problems with the maneuver list, empty when it is well formed.
    func invariantViolations() -> [String] {
        var problems: [String] = []
        guard let first = maneuvers.first, let last = maneuvers.last else { return ["no maneuvers"] }
        if first.kind != .depart || first.along != 0 { problems.append("first maneuver is not a depart at 0") }
        if last.kind != .arrive || abs(last.along - totalDistance) > 0.5 { problems.append("last maneuver is not the arrival at the end") }
        for (a, b) in zip(maneuvers, maneuvers.dropFirst()) where b.along <= a.along && totalDistance > 0 {
            problems.append("along not increasing at \(b.id)")
        }
        for (index, maneuver) in maneuvers.enumerated() where maneuver.id != index {
            problems.append("id \(maneuver.id) at index \(index)")
        }
        return problems
    }

    // MARK: - Building

    private struct Draft {
        var along: Double
        var kind: ManeuverKind
        var side: ManeuverSide
        var text: String
        var roadAfter: String?
        var duration: TimeInterval?
        var trait: ManeuverTrait?
    }

    private static let minimumSeparation = 1.0
    private static let offLineLimit = 60.0

    private static func buildManeuvers(
        polyline: [CLLocationCoordinate2D],
        cumulative: [Double],
        total: Double,
        steps: [NavStep]
    ) -> [Maneuver] {
        var drafts: [Draft] = []
        var carriedDuration: TimeInterval = 0
        var durationsKnown = true
        var previousAlong = 0.0
        var carriedDistance = 0.0

        for step in steps {
            let text = step.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
            if let duration = step.duration { carriedDuration += duration } else { durationsKnown = false }
            if text.isEmpty || ManeuverText.isNotice(text) {
                carriedDistance += step.distance
                continue
            }
            let parsed = step.kind ?? ManeuverText.kind(of: text, symbol: step.maneuverSymbol)
            let kind: ManeuverKind = parsed == .depart && !drafts.isEmpty ? .continueOn : parsed
            let lead = step.distance + carriedDistance
            carriedDistance = 0

            var along: Double
            if kind == .depart, drafts.isEmpty {
                along = 0
            } else if polyline.count >= 2 {
                let hint = lead > 0 ? previousAlong + lead : nil
                let found = RouteGeometry.alongDistance(
                    of: step.coordinate, polyline: polyline, cumulative: cumulative,
                    notBefore: previousAlong, expected: hint
                )
                if let found, found.perpendicular <= offLineLimit {
                    along = found.along
                } else if lead > 0 {
                    along = previousAlong + lead
                } else {
                    continue
                }
            } else {
                along = previousAlong + lead
            }
            along = min(max(along, previousAlong), total)

            let draft = Draft(
                along: along, kind: kind, side: step.side ?? ManeuverText.side(of: text), text: text,
                roadAfter: step.kind == nil ? ManeuverText.roadAfter(text) : step.roadAfter,
                duration: carriedDuration, trait: step.trait
            )
            carriedDuration = 0
            // The arrival never takes the place of a turn just before it, however short the last leg.
            if kind != .arrive, let last = drafts.last, along - last.along < minimumSeparation {
                // Two maneuvers at one point: keep the one that names a road.
                if last.kind != .depart,
                   draft.roadAfter != nil || last.roadAfter == nil {
                    drafts[drafts.count - 1] = Draft(
                        along: last.along, kind: kind, side: draft.side, text: text, roadAfter: draft.roadAfter,
                        duration: (last.duration ?? 0) + (draft.duration ?? 0), trait: draft.trait
                    )
                }
                continue
            }
            drafts.append(draft)
            previousAlong = along
        }

        drafts = drafts.enumerated().filter { index, draft in
            draft.kind != .arrive || index == drafts.count - 1
        }.map(\.element)

        if drafts.first?.kind != .depart {
            let heading = RouteGeometry.bearing(atDistance: 0, polyline: polyline, cumulative: cumulative, lookAheadMeters: 25)
            let text = heading.map { "Head \(CustomRouteBuilder.cardinalDirection($0))" } ?? "Head out"
            drafts.insert(Draft(along: 0, kind: .depart, side: .none, text: text, duration: 0), at: 0)
        }

        var arrival: Draft
        if let last = drafts.last, last.kind == .arrive {
            arrival = last
            arrival.along = total
            drafts.removeLast()
        } else {
            arrival = Draft(along: total, kind: .arrive, side: .none, text: "Arrive at your destination", duration: nil)
            durationsKnown = false
        }
        // A maneuver on top of the start or the end cannot be acted on.
        drafts = drafts.enumerated().filter { index, draft in
            index == 0 || (draft.along >= minimumSeparation && draft.along < total - 0.05)
        }.map(\.element)
        drafts.append(arrival)

        var maneuvers: [Maneuver] = []
        for (index, draft) in drafts.enumerated() {
            let previous = index > 0 ? drafts[index - 1].along : 0
            let coordinate = RouteGeometry.coordinate(atDistance: draft.along, polyline: polyline, cumulative: cumulative)
                ?? polyline.first ?? CLLocationCoordinate2D()
            let bearingIn = draft.along > 0
                ? RouteGeometry.bearing(atDistance: max(0, draft.along - 25), polyline: polyline, cumulative: cumulative, lookAheadMeters: min(25, draft.along))
                : nil
            let bearingOut = draft.along < total
                ? RouteGeometry.bearing(atDistance: draft.along, polyline: polyline, cumulative: cumulative, lookAheadMeters: min(25, total - draft.along))
                : nil
            maneuvers.append(Maneuver(
                id: index,
                along: draft.along,
                coordinate: coordinate,
                kind: draft.kind,
                side: draft.side,
                bearingIn: bearingIn,
                bearingOut: bearingOut,
                roadAfter: draft.kind == .arrive ? nil : draft.roadAfter,
                display: draft.text,
                spoken: SpokenText.normalize(draft.text),
                symbol: ManeuverText.symbol(kind: draft.kind, side: draft.side),
                leadDistance: draft.along - previous,
                plannedLeadSeconds: durationsKnown ? draft.duration : nil,
                trait: draft.trait ?? (draft.kind == .fork && Self.joinsInterstate(draft.roadAfter) ? .freewaySplit : nil)
            ))
        }
        return maneuvers
    }

    /// A fork onto an interstate shield is a freeway dividing, when only its wording is known.
    private static func joinsInterstate(_ road: String?) -> Bool {
        road?.range(of: #"^I-\d"#, options: .regularExpression) != nil
    }
}

/// Planned seconds from the route start to any arc length, scaled so the whole route takes the expected time.
struct PlannedTimeCurve {
    private let alongs: [Double]
    private let seconds: [Double]
    let total: TimeInterval

    init(maneuvers: [Maneuver], totalDistance: Double, expectedTravelTime: TimeInterval?) {
        var alongs: [Double] = [0]
        var seconds: [Double] = [0]
        var road: String?
        let useDurations = maneuvers.dropFirst().allSatisfy { ($0.plannedLeadSeconds ?? 0) > 0 }
        for maneuver in maneuvers.dropFirst() {
            let legSeconds: Double
            if useDurations, let planned = maneuver.plannedLeadSeconds {
                legSeconds = planned
            } else {
                legSeconds = maneuver.leadDistance / ManeuverText.classSpeedMPS(road: road, legMeters: maneuver.leadDistance)
            }
            alongs.append(maneuver.along)
            seconds.append((seconds.last ?? 0) + max(0, legSeconds))
            if let after = maneuver.roadAfter {
                road = after
            } else if maneuver.kind.changesRoad {
                road = nil
            }
        }
        if let last = alongs.last, last < totalDistance {
            alongs.append(totalDistance)
            seconds.append((seconds.last ?? 0) + (totalDistance - last) / 13.4)
        }
        let raw = seconds.last ?? 0
        let target: TimeInterval
        if let expectedTravelTime, expectedTravelTime > 0 { target = expectedTravelTime } else { target = raw }
        let scale = raw > 0 ? target / raw : 0
        self.alongs = alongs
        self.seconds = seconds.map { $0 * scale }
        self.total = raw > 0 ? target : 0
    }

    /// Planned seconds from the start to `along`.
    func seconds(at along: Double) -> TimeInterval {
        guard alongs.count >= 2 else { return 0 }
        if along <= 0 { return 0 }
        if along >= alongs[alongs.count - 1] { return total }
        var lo = 0
        var hi = alongs.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if alongs[mid] <= along { lo = mid } else { hi = mid }
        }
        let span = alongs[hi] - alongs[lo]
        let t = span > 0 ? (along - alongs[lo]) / span : 0
        return seconds[lo] + (seconds[hi] - seconds[lo]) * t
    }

    func rescaled(total newTotal: TimeInterval) -> PlannedTimeCurve {
        PlannedTimeCurve(alongs: alongs, seconds: seconds, total: total, newTotal: newTotal)
    }

    private init(alongs: [Double], seconds: [Double], total: TimeInterval, newTotal: TimeInterval) {
        let scale = total > 0 ? newTotal / total : 0
        self.alongs = alongs
        self.seconds = seconds.map { $0 * scale }
        self.total = total > 0 ? newTotal : 0
    }
}

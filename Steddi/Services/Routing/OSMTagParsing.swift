import Foundation

enum OSMTagParsing {

    static let mphPerKmh = 0.621371
    static let mpsPerMph = 0.44704

    static func parseMaxspeed(_ raw: String?) -> Double? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty else { return nil }

        let value: Double?
        if raw.hasSuffix("mph") {
            value = Double(raw.dropLast(3).trimmingCharacters(in: .whitespaces))
        } else if raw.hasSuffix("km/h") {
            value = Double(raw.dropLast(4).trimmingCharacters(in: .whitespaces)).map { $0 * mphPerKmh }
        } else {
            value = Double(raw).map { $0 * mphPerKmh }
        }

        // Anyone can edit the map, and a number like 1e300 cannot be shown on a sign.
        guard let value, value > 0, value < 200 else { return nil }
        return value
    }

    static func defaultSpeedMph(forHighwayClass highway: String) -> Double? {
        if highway.hasSuffix("_link") { return 35 }
        switch highway {
        case "motorway": return 65
        case "trunk": return 55
        case "primary": return 45
        case "secondary": return 40
        case "tertiary": return 35
        case "unclassified": return 35
        case "residential": return 25
        case "living_street": return 10
        case "service": return 15
        default: return nil
        }
    }

    static func freeFlowSpeedMPS(maxspeed: String?, highway: String) -> Double? {
        let mph = parseMaxspeed(maxspeed) ?? defaultSpeedMph(forHighwayClass: highway)
        guard let mph else { return nil }
        return mph * mpsPerMph
    }

    enum OnewayDirection: Sendable, Equatable {
        case forward      // travel only in node order
        case reverse      // travel only against node order
        case both         // bidirectional

        var allowsForward: Bool { self != .reverse }
        var allowsReverse: Bool { self != .forward }
    }

    static func parseOneway(
        oneway: String?,
        junction: String? = nil,
        highway: String? = nil
    ) -> OnewayDirection {
        let value = oneway?.trimmingCharacters(in: .whitespaces).lowercased()
        switch value {
        case "yes", "true", "1":
            return .forward
        case "-1", "reverse":
            return .reverse
        case "no", "false", "0":
            return .both
        default:
            let junctionValue = junction?.trimmingCharacters(in: .whitespaces).lowercased()
            if junctionValue == "roundabout" || junctionValue == "circular" {
                return .forward
            }
            if highway?.trimmingCharacters(in: .whitespaces).lowercased() == "motorway" {
                return .forward
            }
            return .both
        }
    }

    enum AccessLevel: Sendable, Equatable {
        case allowed         // default
        case destinationOnly // access=destination — usable only if it holds an endpoint
        case restricted      // private / no — hard-excluded from the driving profile
    }

    static func parseAccess(
        access: String?,
        motorVehicle: String? = nil,
        vehicle: String? = nil
    ) -> AccessLevel {
        for raw in [motorVehicle, vehicle, access] {
            guard let value = raw?.trimmingCharacters(in: .whitespaces).lowercased(), !value.isEmpty else { continue }
            switch value {
            case "no", "private":
                return .restricted
            case "destination", "customers", "delivery", "permit":
                return .destinationOnly
            case "yes", "permissive", "designated", "destination_only":
                return value == "destination_only" ? .destinationOnly : .allowed
            default:
                continue
            }
        }
        return .allowed
    }

    private static let accessKeys = ["motorcar", "motor_vehicle", "vehicle", "access"]

    static func accessLevel(tags: [String: String]) -> AccessLevel {
        let level = parseAccess(
            access: tags["access"],
            motorVehicle: tags["motorcar"] ?? tags["motor_vehicle"],
            vehicle: tags["vehicle"]
        )
        guard level == .allowed else { return level }
        let closedAtTimes = accessKeys.contains { key in
            guard let value = tags[key + ":conditional"]?.lowercased() else { return false }
            return value.split(separator: ";").contains { clause in
                let rule = clause.trimmingCharacters(in: .whitespaces)
                return (rule.hasPrefix("no") || rule.hasPrefix("private")) && rule.contains("@") && rule.contains(":")
            }
        }
        return closedAtTimes ? .destinationOnly : .allowed
    }

    /// False for roads whose direction changes by schedule and for carpool-only roads.
    static func isOpenToAllDrivers(tags: [String: String]) -> Bool {
        if tags["oneway"]?.trimmingCharacters(in: .whitespaces).lowercased() == "reversible" { return false }
        if tags["oneway:conditional"] != nil { return false }
        let hov = tags["hov"]?.trimmingCharacters(in: .whitespaces).lowercased()
        return hov != "designated" && hov != "only"
    }

    static func parseBarrier(tags: [String: String]) -> NodeBarrier {
        guard let barrier = tags["barrier"]?.trimmingCharacters(in: .whitespaces).lowercased() else { return .open }
        let explicit = accessKeys.lazy.compactMap { tags[$0]?.lowercased() }.first
        if let explicit, ["yes", "permissive", "designated", "public"].contains(explicit) { return .open }
        switch barrier {
        case "gate", "lift_gate", "swing_gate", "sliding_gate", "hampshire_gate", "bump_gate":
            return .gate
        case "bollard", "block", "jersey_barrier", "log", "debris", "chain", "planter", "bus_trap",
             "cycle_barrier", "motorcycle_barrier", "turnstile", "full-height_turnstile", "kissing_gate", "stile":
            return .blocked
        default:
            return .open
        }
    }

    static func laneCount(
        lanes: String?,
        lanesForward: String? = nil,
        lanesBackward: String? = nil,
        oneway: OnewayDirection,
        traveling: TravelDirection
    ) -> Int {
        let total = lanes.flatMap(Int.init) ?? 0
        if oneway != .both { return max(0, total) }
        let own = (traveling == .forward ? lanesForward : lanesBackward).flatMap(Int.init)
        let other = (traveling == .forward ? lanesBackward : lanesForward).flatMap(Int.init)
        return max(0, own ?? (total > 0 ? other.map { total - max(0, $0) } : nil) ?? total / 2)
    }

    struct LaneTurns: Sendable, Equatable {
        let left: Bool
        let through: Bool
        let right: Bool
        var uTurn: Bool = false
        var isDedicatedLeft: Bool { left && !through && !right && !uTurn }
        var isDedicatedRight: Bool { right && !through && !left && !uTurn }
    }

    static func parseTurnLanes(_ raw: String?) -> [LaneTurns] {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return [] }
        return raw.split(separator: "|", omittingEmptySubsequences: false).map { cell in
            let tokens = cell
                .lowercased()
                .split(whereSeparator: { $0 == ";" })
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && $0 != "none" }

            if tokens.isEmpty {
                return LaneTurns(left: false, through: true, right: false)
            }

            var left = false, through = false, right = false, uTurn = false
            for token in tokens {
                if token == "reverse" {
                    uTurn = true
                } else if token == "merge_to_left" || token == "merge_to_right" {
                    through = true
                } else {
                    if token.contains("left") { left = true }
                    if token.contains("right") { right = true }
                    if token.contains("through") { through = true }
                }
            }
            return LaneTurns(left: left, through: through, right: right, uTurn: uTurn)
        }
    }

    enum TravelDirection: Sendable, Equatable {
        case forward   // along OSM node order — oncoming = the backward lanes
        case reverse   // against OSM node order — oncoming = the forward lanes
    }

    static func oncomingLaneCount(
        lanes: String?,
        lanesForward: String? = nil,
        lanesBackward: String? = nil,
        oneway: OnewayDirection,
        traveling: TravelDirection = .forward
    ) -> Int {
        if oneway != .both { return 0 }
        let total = lanes.flatMap(Int.init)
        let forward = lanesForward.flatMap(Int.init)
        let backward = lanesBackward.flatMap(Int.init)

        let oncoming: Int?
        switch traveling {
        case .forward:
            oncoming = backward ?? (total.flatMap { t in forward.map { t - $0 } })
        case .reverse:
            oncoming = forward ?? (total.flatMap { t in backward.map { t - $0 } })
        }
        if let oncoming, oncoming > 0 {
            return max(1, oncoming)
        }

        if let total, total > 0 {
            return max(1, total / 2)
        }
        return 1
    }

    enum RoadClass: UInt8, Comparable, Sendable, Codable {
        case motorway = 0
        case trunk = 1
        case primary = 2
        case secondary = 3
        case tertiary = 4
        case unclassified = 5
        case residential = 6
        case livingStreet = 7
        case service = 8
        case link = 9
        case unknown = 255

        static func < (lhs: RoadClass, rhs: RoadClass) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    static func isSideStreet(_ tags: [String: String]?) -> Bool {
        switch parseRoadClass(tags?["highway"]) {
        case .unclassified, .residential, .livingStreet, .service: return true
        default: return false
        }
    }

    static func isHighwayRamp(_ highway: String?) -> Bool {
        ["motorway_link", "trunk_link"].contains(highway?.trimmingCharacters(in: .whitespaces).lowercased())
    }

    static func parseRoadClass(_ highway: String?) -> RoadClass {
        guard let highway = highway?.trimmingCharacters(in: .whitespaces).lowercased(), !highway.isEmpty else {
            return .unknown
        }
        if highway.hasSuffix("_link") { return .link }
        switch highway {
        case "motorway": return .motorway
        case "trunk": return .trunk
        case "primary": return .primary
        case "secondary": return .secondary
        case "tertiary": return .tertiary
        case "unclassified": return .unclassified
        case "residential": return .residential
        case "living_street": return .livingStreet
        case "service": return .service
        default: return .unknown
        }
    }

    static func parseBoolTag(_ raw: String?, presentIfNonNo: Bool = false) -> Bool {
        guard let value = raw?.trimmingCharacters(in: .whitespaces).lowercased(), !value.isEmpty else { return false }
        if presentIfNonNo { return value != "no" && value != "false" && value != "0" }
        return value == "yes" || value == "true" || value == "1"
    }
}

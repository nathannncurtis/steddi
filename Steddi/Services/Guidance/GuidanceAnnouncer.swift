import Foundation

/// How much to say about one maneuver.
enum GuidanceLevel {
    case full
    case nowOnly
    case silent
}

protocol GuidancePolicy {
    func level(for maneuver: Maneuver, in route: GuidanceRoute) -> GuidanceLevel
}

struct FullGuidancePolicy: GuidancePolicy {
    func level(for maneuver: Maneuver, in route: GuidanceRoute) -> GuidanceLevel { .full }
}

enum PromptTier: Int, Comparable {
    case confirmation
    case early
    case near
    case now

    static func < (lhs: PromptTier, rhs: PromptTier) -> Bool { lhs.rawValue < rhs.rawValue }
}

struct Announcement {
    let maneuverID: Int
    let tier: PromptTier
    /// What to say, without a distance.
    let body: String
    /// Position of the maneuver, when the spoken text should lead with the distance left at the moment it is spoken.
    let distanceToAlong: Double?
    /// Past this position the prompt is no longer true.
    let validUntilAlong: Double
    let hapticTaps: Int
    /// The driver has now heard of this maneuver, so the screen shows it too.
    var namesManeuver = false

    var key: String { "\(maneuverID)-\(tier.rawValue)" }

    var priority: SpeechPriority {
        switch tier {
        case .now: return .maneuverNow
        case .near: return .maneuverNear
        case .early, .confirmation: return .maneuverEarly
        }
    }

    var request: SpeechRequest {
        SpeechRequest(priority: priority, body: body, distanceToAlong: distanceToAlong, validUntilAlong: validUntilAlong, key: key)
    }
}

/// Decides what to say and when, from distance to the maneuver and speed. Each maneuver gets
/// at most an early, a near and a now prompt, each spoken once.
struct GuidanceAnnouncer {

    struct Input {
        let route: GuidanceRoute
        let targetIndex: Int
        let distanceToTarget: Double
        let along: Double
        /// Smoothed ground speed in m/s.
        let speed: Double
        /// The route replaced another mid-drive, so there is no depart to announce.
        let isRestart: Bool
        /// False while the position is only worked out: then no call may say that the turn is here.
        var mayCallNow = true
    }

    struct Thresholds {
        let early: Double?
        let near: Double
        let now: Double
    }

    static let longStretchMeters = 8000.0
    static let secondsPerCharacter = 0.07

    /// A maneuver this soon after another is named with it.
    static func joinedGap(speed: Double) -> Double { max(150, speed * 8) }

    var policy: GuidancePolicy = FullGuidancePolicy()

    private struct Fired: Hashable {
        let maneuverID: Int
        let tier: PromptTier
    }

    private var fired: Set<Fired> = []
    private var chained: Set<Int> = []
    private var lastTarget: Int?
    private var started = false
    /// The drive began partway along a route, so the first prompt says where the next maneuver is however far it is.
    private var orientationPending = false

    static func thresholds(speed: Double, kind: ManeuverKind, leadDistance: Double) -> Thresholds {
        if speed > 22 || (kind.isFreewayKind && speed > 16) {
            return Thresholds(early: leadDistance > 5000 ? 3200 : nil, near: max(800, speed * 25), now: max(150, speed * 4))
        }
        if speed >= 11 {
            return Thresholds(early: leadDistance > 1200 ? 800 : nil, near: max(250, speed * 15), now: max(60, speed * 4))
        }
        return Thresholds(early: nil, near: max(120, speed * 12), now: max(30, speed * 4))
    }

    /// A prompt that was cut off or never spoken may be spoken again while it is still true.
    mutating func rearm(key: String) {
        let parts = key.split(separator: "-")
        guard parts.count == 2, let id = Int(parts[0]), let raw = Int(parts[1]), let tier = PromptTier(rawValue: raw) else { return }
        fired.remove(Fired(maneuverID: id, tier: tier))
    }

    mutating func update(_ input: Input) -> [Announcement] {
        let maneuvers = input.route.maneuvers
        guard maneuvers.indices.contains(input.targetIndex) else { return [] }
        let target = maneuvers[input.targetIndex]
        let level = policy.level(for: target, in: input.route)
        let distance = input.distanceToTarget
        let limits = Self.thresholds(speed: input.speed, kind: target.kind, leadDistance: target.leadDistance)
        var out: [Announcement] = []

        let isFirst = !started
        started = true
        let released = lastTarget.map { input.targetIndex > $0 } ?? false
        if let lastTarget, input.targetIndex < lastTarget {
            fired = fired.filter { $0.maneuverID < input.targetIndex }
            chained = chained.filter { $0 < input.targetIndex }
        }
        lastTarget = input.targetIndex

        // Staying on the road is not something to act on; the banner shows it and the voice stays quiet.
        guard level != .silent, target.kind != .continueOn else { return [] }

        let atStart = input.along < 150
        if isFirst, input.isRestart || !atStart { orientationPending = level == .full }
        if isFirst, !input.isRestart, atStart, level == .full, let depart = maneuvers.first {
            var body = depart.spoken
            if distance <= limits.near, distance > limits.now, target.kind != .arrive,
               let amount = SpokenText.distanceAmount(meters: distance) {
                body += ", then in \(amount) \(SpokenText.midSentence(target.spoken))"
                mark(target.id, .near)
            }
            return [Announcement(
                maneuverID: depart.id, tier: .confirmation, body: body, distanceToAlong: nil,
                validUntilAlong: input.along + 150, hapticTaps: 0
            )]
        }

        if released, level == .full, distance > Self.longStretchMeters {
            let road = input.route.road(at: input.along)
            if !road.isEmpty {
                out.append(Announcement(
                    maneuverID: target.id, tier: .confirmation,
                    body: "Continue on \(SpokenText.normalize(road)) for \(SpokenText.stretchPhrase(meters: distance))",
                    distanceToAlong: nil, validUntilAlong: input.along + 1000, hapticTaps: 0
                ))
            }
        }

        let orienting = orientationPending
        orientationPending = false
        var isOrientation = false
        var tier: PromptTier?
        if distance <= limits.now {
            tier = .now
        } else if distance <= limits.near {
            tier = .near
        } else if let early = limits.early, distance <= early {
            tier = .early
        } else if orienting {
            tier = .early
            isOrientation = true
        }
        guard let tier, !hasFired(target.id, atOrAbove: tier) else { return out }
        if tier == .now, !input.mayCallNow { return out }
        if level == .nowOnly, tier != .now { return out }

        if tier != .now {
            if chained.contains(target.id) {
                mark(target.id, tier)
                return out
            }
            if input.speed < 1, !orienting { return out }
            let tighter = tier == .early ? limits.near : limits.now
            let secondsUntilTighter = (distance - tighter) / max(input.speed, 1)
            let utterance = Double(target.spoken.count + 20) * Self.secondsPerCharacter + 2
            if secondsUntilTighter < utterance {
                if input.mayCallNow { mark(target.id, tier) }
                return out
            }
        }

        mark(target.id, tier)
        if target.kind == .arrive, tier == .now { return out }

        var body = target.kind == .arrive ? Self.arrivalAhead(target) : target.spoken
        if tier >= .near, input.targetIndex + 1 < maneuvers.count {
            let next = maneuvers[input.targetIndex + 1]
            if next.along - target.along <= Self.joinedGap(speed: input.speed) {
                body += ", then \(SpokenText.midSentence(next.spoken))"
                chained.insert(next.id)
            }
        }
        out.append(Announcement(
            maneuverID: target.id,
            tier: tier,
            body: body,
            distanceToAlong: tier == .now ? nil : target.along,
            validUntilAlong: tier == .now ? target.along + 20 : target.along - limits.now,
            hapticTaps: target.kind == .arrive ? 0 : (tier == .now ? 2 : (tier == .near ? 1 : 0)),
            namesManeuver: !isOrientation
        ))
        return out
    }

    static func arrivalAhead(_ maneuver: Maneuver) -> String {
        switch maneuver.side {
        case .left: return "Your destination is on the left"
        case .right: return "Your destination is on the right"
        case .none: return "You will arrive at your destination"
        }
    }

    private mutating func mark(_ id: Int, _ tier: PromptTier) {
        fired.insert(Fired(maneuverID: id, tier: tier))
    }

    private func hasFired(_ id: Int, atOrAbove tier: PromptTier) -> Bool {
        fired.contains { $0.maneuverID == id && $0.tier >= tier }
    }
}

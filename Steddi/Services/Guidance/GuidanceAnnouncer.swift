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
    }

    struct Thresholds {
        let early: Double?
        let near: Double
        let now: Double
    }

    static let longStretchMeters = 8000.0

    var policy: GuidancePolicy = FullGuidancePolicy()

    private struct Fired: Hashable {
        let maneuverID: Int
        let tier: PromptTier
    }

    private var fired: Set<Fired> = []
    private var chained: Set<Int> = []
    private var lastTarget: Int?
    /// The first line was given. On a drive begun partway along, that line says where the next maneuver is.
    private var started = false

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
        let released = lastTarget.map { input.targetIndex > $0 } ?? false
        if let lastTarget, input.targetIndex < lastTarget {
            fired = fired.filter { $0.maneuverID < input.targetIndex }
            chained = chained.filter { $0 < input.targetIndex }
        }
        lastTarget = input.targetIndex

        guard level != .silent else { return [] }

        let atStart = input.along < 150
        if isFirst, !input.isRestart, atStart, level == .full, let depart = maneuvers.first {
            started = true
            var body = depart.spoken
            if distance <= limits.near, distance > limits.now, target.kind != .arrive, target.kind != .continueOn,
               let amount = SpokenText.distanceAmount(meters: distance) {
                body += ", then in \(amount) \(SpokenText.midSentence(target.spoken))"
                mark(target.id, .near)
            }
            return [Announcement(
                maneuverID: depart.id, tier: .confirmation, body: body, distanceToAlong: nil,
                validUntilAlong: input.along + 150, hapticTaps: 0
            )]
        }

        // Staying on the road is not something to act on; the banner shows it and the voice stays quiet.
        guard target.kind != .continueOn else { return [] }
        started = true
        let orienting = isFirst && level == .full
        if orienting, distance > Self.longStretchMeters { return [stretch(to: target, meters: distance, input)] }

        if released, level == .full, distance > Self.longStretchMeters, !input.route.road(at: input.along).isEmpty {
            out.append(stretch(to: target, meters: distance, input))
        }

        var tier: PromptTier?
        if distance <= limits.now {
            tier = .now
        } else if distance <= limits.near {
            tier = .near
        } else if let early = limits.early, distance <= early {
            tier = .early
        } else if orienting {
            tier = .early
        }
        guard let tier, !hasFired(target.id, atOrAbove: tier) else { return out }
        if level == .nowOnly, tier != .now { return out }

        if tier != .now {
            if chained.contains(target.id) {
                mark(target.id, tier)
                return out
            }
            if input.speed < 1, !orienting { return out }
            let tighter = tier == .early ? limits.near : limits.now
            let secondsUntilTighter = (distance - tighter) / max(input.speed, 1)
            let utterance = Double(target.spoken.count + 20) * SpeechRequest.secondsPerCharacter + 2
            if secondsUntilTighter < utterance {
                mark(target.id, tier)
                return out
            }
        }

        mark(target.id, tier)
        if target.kind == .arrive, tier == .now { return out }

        var body = target.kind == .arrive ? Self.arrivalAhead(target) : target.spoken
        if tier >= .near, input.targetIndex + 1 < maneuvers.count {
            let next = maneuvers[input.targetIndex + 1]
            if next.along - target.along <= max(150, input.speed * 8) {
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
            hapticTaps: target.kind == .arrive ? 0 : (tier == .now ? 2 : (tier == .near ? 1 : 0))
        ))
        return out
    }

    /// Seconds until the target's next prompt at the present speed. Nil when stopped or nothing more is coming.
    func secondsUntilNextPrompt(_ input: Input) -> TimeInterval? {
        let maneuvers = input.route.maneuvers
        guard input.speed >= 1, maneuvers.indices.contains(input.targetIndex) else { return nil }
        let target = maneuvers[input.targetIndex]
        let level = policy.level(for: target, in: input.route)
        guard level != .silent, target.kind != .continueOn else { return nil }
        let limits = Self.thresholds(speed: input.speed, kind: target.kind, leadDistance: target.leadDistance)
        var points: [Double] = []
        if level == .full, !chained.contains(target.id) {
            if let early = limits.early, !hasFired(target.id, atOrAbove: .early) { points.append(early) }
            if !hasFired(target.id, atOrAbove: .near) { points.append(limits.near) }
        }
        if !hasFired(target.id, atOrAbove: .now) { points.append(target.kind == .arrive ? 0 : limits.now) }
        return points.map { max(0, input.distanceToTarget - $0) / input.speed }.min()
    }

    /// The next turn and how far it is, or how long to stay on the road when it is far off.
    mutating func nextTurn(_ input: Input) -> Announcement? {
        let maneuvers = input.route.maneuvers
        guard maneuvers.indices.contains(input.targetIndex),
              let target = maneuvers[input.targetIndex...].first(where: { $0.kind != .continueOn }),
              policy.level(for: target, in: input.route) != .silent else { return nil }
        let distance = target.id == maneuvers[input.targetIndex].id ? input.distanceToTarget : target.along - input.along
        if distance > Self.longStretchMeters { return stretch(to: target, meters: distance, input) }
        let limits = Self.thresholds(speed: input.speed, kind: target.kind, leadDistance: target.leadDistance)
        let tier: PromptTier
        if distance <= limits.now {
            tier = .now
        } else if distance <= limits.near {
            tier = .near
        } else if let early = limits.early, distance <= early {
            tier = .early
        } else {
            tier = .confirmation
        }
        if tier != .confirmation { mark(target.id, tier) }
        return Announcement(
            maneuverID: target.id, tier: tier,
            body: target.kind == .arrive ? Self.arrivalAhead(target) : target.spoken,
            distanceToAlong: tier == .now ? nil : target.along,
            validUntilAlong: tier == .now ? target.along + 20 : target.along - limits.now,
            hapticTaps: 0
        )
    }

    private func stretch(to target: Maneuver, meters: Double, _ input: Input) -> Announcement {
        let road = SpokenText.normalize(input.route.road(at: input.along))
        let length = SpokenText.stretchPhrase(meters: meters)
        return Announcement(
            maneuverID: target.id, tier: .confirmation,
            body: road.isEmpty ? "Continue for \(length)" : "Continue on \(road) for \(length)",
            distanceToAlong: nil, validUntilAlong: input.along + 1000, hapticTaps: 0
        )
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

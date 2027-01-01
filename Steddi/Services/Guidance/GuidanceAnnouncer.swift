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
        /// Seconds on any steady clock.
        var time: TimeInterval = 0
        /// False while the position is only worked out: then no call may say that the turn is here.
        var mayCallNow = true
    }

    struct Thresholds {
        let early: Double?
        let near: Double
        let now: Double
    }

    static let longStretchMeters = 8000.0
    static let departMeters = 150.0
    static let freewayEarlyMeters = 3200.0
    static let freewayNearMeters = 800.0
    static let freewayNowMeters = 150.0
    /// 25 mph.
    static let slowSpeed = 11.176
    /// 200 feet.
    static let slowFreewayNowMeters = 61.0
    /// A quarter mile.
    static let reminderMeters = 402.0
    static let reminderSeconds = 90.0
    /// Time to find a gap before anything is said about the road just joined.
    static let afterJoiningSeconds = 8.0
    static let afterJoiningMeters = 4828.0
    /// Half a mile.
    static let longRampMeters = 805.0
    /// 500 feet.
    static let longRampCallMeters = 152.0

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
    /// When something was last said about a maneuver.
    private var spokenAt: [Int: TimeInterval] = [:]
    private var reminded: Set<Int> = []
    /// Prompts that were read to the end.
    private var heard: Set<Fired> = []
    private var joinedAt: TimeInterval?
    /// The first line was given. On a drive begun partway along, that line says where the next maneuver is.
    private var started = false

    /// Lanes for an exit or a freeway split are chosen by distance, however slow the traffic.
    static func thresholds(
        speed: Double, kind: ManeuverKind, leadDistance: Double, isFreewayChoice: Bool = false
    ) -> Thresholds {
        if kind == .exit || isFreewayChoice {
            return Thresholds(
                early: leadDistance > 5000 ? freewayEarlyMeters : nil,
                near: max(freewayNearMeters, speed * 25),
                now: speed < slowSpeed ? slowFreewayNowMeters : max(freewayNowMeters, speed * 4)
            )
        }
        if speed > 22 || (kind.isFreewayKind && speed > 16) {
            return Thresholds(early: leadDistance > 5000 ? 3200 : nil, near: max(800, speed * 25), now: max(150, speed * 4))
        }
        if speed >= 11 {
            return Thresholds(early: leadDistance > 1200 ? 800 : nil, near: max(250, speed * 15), now: max(60, speed * 4))
        }
        return Thresholds(early: nil, near: max(120, speed * 12), now: max(30, speed * 4))
    }

    private static func thresholds(speed: Double, for target: Maneuver) -> Thresholds {
        thresholds(
            speed: speed, kind: target.kind, leadDistance: target.leadDistance, isFreewayChoice: target.isFreewayChoice
        )
    }

    private static func parse(_ key: String) -> Fired? {
        let parts = key.split(separator: "-")
        guard parts.count == 2, let id = Int(parts[0]), let raw = Int(parts[1]), let tier = PromptTier(rawValue: raw) else { return nil }
        return Fired(maneuverID: id, tier: tier)
    }

    mutating func finished(key: String) {
        if let prompt = Self.parse(key) { heard.insert(prompt) }
    }

    /// A prompt that was cut off or never spoken may be spoken again while it is still true.
    mutating func rearm(key: String) {
        guard let prompt = Self.parse(key) else { return }
        fired.remove(prompt)
    }

    mutating func update(_ input: Input) -> [Announcement] {
        let maneuvers = input.route.maneuvers
        guard maneuvers.indices.contains(input.targetIndex) else { return [] }
        let target = maneuvers[input.targetIndex]
        let level = policy.level(for: target, in: input.route)
        let distance = input.distanceToTarget
        let limits = Self.thresholds(speed: input.speed, for: target)
        var out: [Announcement] = []

        let isFirst = !started
        let released = lastTarget.map { input.targetIndex > $0 } ?? false
        if let lastTarget, input.targetIndex < lastTarget {
            fired = fired.filter { $0.maneuverID < input.targetIndex }
            chained = chained.filter { $0 < input.targetIndex }
            joinedAt = nil
        }
        if released {
            joinedAt = maneuvers[input.targetIndex - 1].trait == .onlyWay ? input.time : nil
        }
        lastTarget = input.targetIndex

        guard level != .silent else { return [] }

        if isFirst, level == .full, let line = departLine(target, limits, input) {
            started = true
            return [line]
        }

        // Staying on the road is not something to act on; the banner shows it and the voice stays quiet.
        guard target.kind != .continueOn else { return [] }
        if target.trait == .onlyWay { return longRampCall(target, input, level: level) }
        started = true
        let orienting = isFirst && level == .full
        if orienting, distance > Self.longStretchMeters { return [stretch(to: target, meters: distance, input)] }

        if orienting { joinedAt = nil }
        var joining = false
        if let joined = joinedAt, level == .full {
            guard distance <= limits.near || input.time - joined >= Self.afterJoiningSeconds else { return [] }
            joinedAt = nil
            if distance > Self.longStretchMeters { return [stretch(to: target, meters: distance, input)] }
            joining = distance <= Self.afterJoiningMeters
        } else if released, level == .full, distance > Self.longStretchMeters, !input.route.road(at: input.along).isEmpty {
            out.append(stretch(to: target, meters: distance, input))
        }

        var isOrientation = false
        var tier: PromptTier?
        if distance <= limits.now {
            tier = .now
        } else if distance <= limits.near {
            tier = .near
        } else if let early = limits.early, distance <= early {
            tier = .early
        } else if orienting || joining {
            tier = .early
            isOrientation = true
        }
        guard let tier else { return out }
        if hasFired(target.id, atOrAbove: tier) {
            if let again = reminder(target, tier, limits, input, level: level) { out.append(again) }
            return out
        }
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
            let utterance = Double(target.spoken.count + 20) * SpeechRequest.secondsPerCharacter + 2
            if secondsUntilTighter < utterance {
                if input.mayCallNow { mark(target.id, tier) }
                return out
            }
        }

        // A first line given well before the early prompt does not stand in for it.
        if tier != .early || distance <= (limits.early ?? .infinity) * 1.25 { mark(target.id, tier) }
        if target.kind == .arrive, tier == .now { return out }
        spokenAt[target.id] = input.time

        var body = target.kind == .arrive ? Self.arrivalAhead(target) : target.spoken
        if tier >= .near, input.targetIndex + 1 < maneuvers.count {
            let next = maneuvers[input.targetIndex + 1]
            if next.trait != .onlyWay, next.along - target.along <= Self.joinedGap(speed: input.speed) {
                let bothHeard = tier == .now && target.isFreewayChoice && chained.contains(next.id)
                    && heard.contains(Fired(maneuverID: target.id, tier: .near))
                if bothHeard { body = Self.withoutSign(target.spoken) }
                body += ", then \(SpokenText.midSentence(bothHeard ? Self.withoutSign(next.spoken) : next.spoken))"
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

    /// The way out of the starting place, with the first turn when it is close. Nil further along.
    private mutating func departLine(_ target: Maneuver, _ limits: Thresholds, _ input: Input) -> Announcement? {
        guard !input.isRestart, input.along < Self.departMeters, let depart = input.route.maneuvers.first else { return nil }
        let distance = input.distanceToTarget
        var body = depart.spoken
        if distance <= limits.near, distance > limits.now, target.kind != .arrive, !Self.isSilent(target),
           let amount = SpokenText.distanceAmount(meters: distance) {
            body += ", then in \(amount) \(SpokenText.midSentence(target.spoken))"
            mark(target.id, .near)
        }
        return Announcement(
            maneuverID: depart.id, tier: .confirmation, body: body, distanceToAlong: nil,
            validUntilAlong: input.along + Self.departMeters, hapticTaps: 0
        )
    }

    /// The drive's first line once more, as it reads from where the car is now.
    mutating func openingAgain(_ input: Input) -> Announcement? {
        let maneuvers = input.route.maneuvers
        guard maneuvers.indices.contains(input.targetIndex) else { return nil }
        let target = maneuvers[input.targetIndex]
        if policy.level(for: target, in: input.route) == .full,
           let line = departLine(target, Self.thresholds(speed: input.speed, for: target), input) { return line }
        return nextTurn(input)
    }

    /// The driver has been on this route for a while, so there is no first line to give.
    mutating func skipOpening() { started = true }

    /// Seconds until the target's next prompt at the present speed. Nil when stopped or nothing more is coming.
    func secondsUntilNextPrompt(_ input: Input) -> TimeInterval? {
        let maneuvers = input.route.maneuvers
        guard input.speed >= 1, maneuvers.indices.contains(input.targetIndex) else { return nil }
        let target = maneuvers[input.targetIndex]
        let level = policy.level(for: target, in: input.route)
        guard level != .silent, !Self.isSilent(target) else { return nil }
        let limits = Self.thresholds(speed: input.speed, for: target)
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
              let target = maneuvers[input.targetIndex...].first(where: { !Self.isSilent($0) }),
              policy.level(for: target, in: input.route) != .silent else { return nil }
        let distance = target.id == maneuvers[input.targetIndex].id ? input.distanceToTarget : target.along - input.along
        if distance > Self.longStretchMeters { return stretch(to: target, meters: distance, input) }
        let limits = Self.thresholds(speed: input.speed, for: target)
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
        if tier == .now, !input.mayCallNow { return nil }
        if tier != .confirmation { mark(target.id, tier) }
        spokenAt[target.id] = input.time
        joinedAt = nil
        return Announcement(
            maneuverID: target.id, tier: tier,
            body: target.kind == .arrive ? Self.arrivalAhead(target) : target.spoken,
            distanceToAlong: tier == .now ? nil : target.along,
            validUntilAlong: tier == .now ? target.along + 20 : target.along - limits.now,
            hapticTaps: 0,
            namesManeuver: tier != .confirmation
        )
    }

    /// Nothing to act on: staying on the road, or a merge with no other way to go.
    static func isSilent(_ maneuver: Maneuver) -> Bool {
        maneuver.kind == .continueOn || maneuver.trait == .onlyWay
    }

    /// The action alone: "Take exit 42B", without the road and the places on its sign.
    static func withoutSign(_ text: String) -> String {
        let end = [" to stay on ", " onto ", " toward "].compactMap { text.range(of: $0)?.lowerBound }.min()
        return end.map { String(text[..<$0]) } ?? text
    }

    /// A ramp long enough to wonder about gets one call before it joins the freeway.
    private mutating func longRampCall(_ target: Maneuver, _ input: Input, level: GuidanceLevel) -> [Announcement] {
        guard level == .full, target.leadDistance > Self.longRampMeters, input.speed >= 1,
              input.distanceToTarget <= Self.longRampCallMeters, !hasFired(target.id, atOrAbove: .near) else { return [] }
        mark(target.id, .near)
        return [Announcement(
            maneuverID: target.id, tier: .near, body: target.spoken, distanceToAlong: target.along,
            validUntilAlong: target.along, hapticTaps: 0
        )]
    }

    /// Crawling toward an exit, the half mile call is long gone by the time the lane matters. Decided once,
    /// at the quarter mile: any later it would run into the last call.
    private mutating func reminder(
        _ target: Maneuver, _ tier: PromptTier, _ limits: Thresholds, _ input: Input, level: GuidanceLevel
    ) -> Announcement? {
        guard level == .full, tier == .near, target.isFreewayChoice, !reminded.contains(target.id),
              !hasFired(target.id, atOrAbove: .now), input.speed >= 1,
              input.distanceToTarget <= Self.reminderMeters else { return nil }
        reminded.insert(target.id)
        guard input.speed < Self.slowSpeed, let last = spokenAt[target.id],
              input.time - last > Self.reminderSeconds else { return nil }
        spokenAt[target.id] = input.time
        return Announcement(
            maneuverID: target.id, tier: .near, body: target.spoken, distanceToAlong: target.along,
            validUntilAlong: target.along - limits.now, hapticTaps: 1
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

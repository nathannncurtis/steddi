import Foundation

/// Classes of spoken prompt, lowest first. A higher class may cut off a lower one; alerts never cut anything off.
enum SpeechPriority: Int, Comparable {
    case roadAlert
    case cameraAlert
    case maneuverEarly
    case arrival
    case rerouteStatus
    case maneuverNear
    case maneuverNow

    static func < (lhs: SpeechPriority, rhs: SpeechPriority) -> Bool { lhs.rawValue < rhs.rawValue }

    var isAlert: Bool { self == .roadAlert || self == .cameraAlert }
    var isSpokenWhileRinging: Bool { isTurn || self == .rerouteStatus }
    var isTurn: Bool { self == .maneuverEarly || self == .maneuverNear || self == .maneuverNow }
}

struct SpeechRequest {
    let priority: SpeechPriority
    /// What to say, without a distance.
    let body: String
    /// Route position of the maneuver; the spoken text then leads with the distance left when speech starts.
    var distanceToAlong: Double? = nil
    /// Past this route position the prompt is dropped unspoken.
    var validUntilAlong: Double? = nil
    /// Identifies a maneuver prompt so a lost one can be reported.
    var key: String? = nil
    var isSample = false
    /// Why the driver is told this, said before it.
    var lead: String? = nil

    static let secondsPerCharacter = 0.07
    static let maxLookaheadSeconds = 4.0
    /// 10 mph. Slower than this the car may be stopping, so the distance stays as measured.
    static let lookaheadMinimumSpeed = 4.47
    private static let smallestSpokenMeters = 31.0

    /// The words to speak with the car at `along`, with the distance that is left when the sentence ends.
    func text(at along: Double?, speed: Double = 0, leadIn: TimeInterval = 0) -> String {
        switch (lead, distanceAmount(at: along, speed: speed, leadIn: leadIn)) {
        case (nil, nil): return body
        case (nil, let amount?): return "In \(amount), \(SpokenText.midSentence(body))"
        case (let lead?, nil): return "\(lead), \(SpokenText.midSentence(body))"
        case (let lead?, let amount?): return "\(lead), in \(amount) \(SpokenText.midSentence(body))"
        }
    }

    private func distanceAmount(at along: Double?, speed: Double, leadIn: TimeInterval) -> String? {
        guard let distanceToAlong, let along else { return nil }
        var distance = distanceToAlong - along
        guard SpokenText.distanceAmount(meters: distance) != nil else { return nil }
        if speed >= Self.lookaheadMinimumSpeed {
            let characters = body.count + (lead?.count ?? 0) + 15
            let sentence = leadIn + Double(characters) * Self.secondsPerCharacter
            distance = max(Self.smallestSpokenMeters, distance - speed * min(Self.maxLookaheadSeconds, sentence))
        }
        return SpokenText.distanceAmount(meters: distance)
    }
}

/// Orders prompts: one speaks at a time, a higher class interrupts a lower one, and the rest wait
/// until they can speak or stop being true. One maneuver prompt waits per class.
struct SpeechArbiter {

    static let alertWaitSeconds = 3.0
    static let queueLifeSeconds = 12.0

    enum Decision: Equatable {
        case speak
        /// Speak now, cutting off the prompt in progress.
        case interrupt
        /// `replacing` is the key of a waiting prompt this one pushed out.
        case queued(replacing: String?)
    }

    private struct Waiting {
        let request: SpeechRequest
        let since: Date
    }

    private(set) var current: SpeechRequest?
    private var waiting: [Waiting] = []

    var isIdle: Bool { current == nil && waiting.isEmpty }

    mutating func reset() {
        current = nil
        waiting.removeAll()
    }

    /// Empties everything and returns the keys of the prompts that were not finished.
    mutating func drain() -> [String] {
        let keys = ([current].compactMap { $0 } + waiting.map(\.request)).compactMap(\.key)
        reset()
        return keys
    }

    /// Turns and alerts mean nothing once the drive is over. An arrival, or why the next leg did not start, still does.
    mutating func dropWaitingGuidance() {
        waiting.removeAll { $0.request.priority.isTurn || $0.request.priority.isAlert }
    }

    /// Turns and distances belong to the route they were measured on.
    mutating func dropWaitingForLastRoute() {
        waiting.removeAll { $0.request.priority.isTurn || $0.request.validUntilAlong != nil }
    }

    mutating func submit(_ request: SpeechRequest, now: Date) -> Decision {
        guard let current else {
            self.current = request
            return .speak
        }
        // Only a turn that is here now may cut off an arrival or "Rerouting".
        let isHeardOut = current.priority == .arrival || current.priority == .rerouteStatus
        let outranks = request.priority > current.priority && !request.priority.isAlert
            && (!isHeardOut || request.priority == .maneuverNow)
        if outranks || (current.isSample && request.priority.isTurn) {
            self.current = request
            return .interrupt
        }
        return .queued(replacing: hold(request, now: now))
    }

    /// Makes a prompt wait. Returns the key of one it replaced.
    mutating func hold(_ request: SpeechRequest, now: Date) -> String? {
        var replaced: String?
        waiting.removeAll { entry in
            guard entry.request.priority == request.priority else { return false }
            if request.key == nil { return entry.request.key == nil && entry.request.body == request.body }
            guard let old = entry.request.key else { return false }
            if old != request.key { replaced = old }
            return true
        }
        waiting.append(Waiting(request: request, since: now))
        return replaced
    }

    /// The prompt in progress ended. Returns the next one to speak, if any is still worth saying.
    mutating func finishCurrent(
        now: Date, along: Double?, where isAllowed: (SpeechPriority) -> Bool = { _ in true }
    ) -> (next: SpeechRequest?, dropped: [String]) {
        current = nil
        let dropped = prune(now: now, along: along)
        let ready = waiting.indices.filter { isAllowed(waiting[$0].request.priority) }
        guard let best = ready.map({ waiting[$0].request.priority }).max(),
              let index = ready.first(where: { waiting[$0].request.priority == best }) else { return (nil, dropped) }
        current = waiting.remove(at: index).request
        return (current, dropped)
    }

    /// Drops waiting prompts the car has passed or that waited too long. Returns the keys dropped.
    @discardableResult
    mutating func prune(now: Date, along: Double?) -> [String] {
        var dropped: [String] = []
        waiting.removeAll { entry in
            let limit = entry.request.priority.isAlert ? Self.alertWaitSeconds : Self.queueLifeSeconds
            var passed = false
            if let end = entry.request.validUntilAlong, let along { passed = along > end }
            guard passed || now.timeIntervalSince(entry.since) > limit else { return false }
            if let key = entry.request.key { dropped.append(key) }
            return true
        }
        return dropped
    }
}

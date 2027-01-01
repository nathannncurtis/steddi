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
    /// Why the driver is told this, said before it.
    var lead: String? = nil

    /// The words to speak with the car at `along`.
    func text(at along: Double?) -> String {
        let amount = distanceToAlong.flatMap { target in
            along.flatMap { SpokenText.distanceAmount(meters: target - $0) }
        }
        switch (lead, amount) {
        case (nil, nil): return body
        case (nil, let amount?): return "In \(amount), \(SpokenText.midSentence(body))"
        case (let lead?, nil): return "\(lead), \(SpokenText.midSentence(body))"
        case (let lead?, let amount?): return "\(lead), in \(amount) \(SpokenText.midSentence(body))"
        }
    }
}

/// Orders prompts: one speaks at a time, a higher class interrupts a lower one, and the rest wait
/// one deep per class until they can speak or stop being true.
struct SpeechArbiter {

    static let alertWaitSeconds = 3.0
    static let queueLifeSeconds = 12.0

    enum Decision: Equatable {
        case speak
        /// Speak now, cutting off the prompt in progress.
        case interrupt
        case queued
    }

    private struct Waiting {
        let request: SpeechRequest
        let since: Date
    }

    private(set) var current: SpeechRequest?
    private var waiting: [SpeechPriority: Waiting] = [:]

    var isIdle: Bool { current == nil && waiting.isEmpty }

    mutating func reset() {
        current = nil
        waiting.removeAll()
    }

    mutating func submit(_ request: SpeechRequest, now: Date) -> Decision {
        guard let current else {
            self.current = request
            return .speak
        }
        // Only a turn that is here now may cut off "Rerouting".
        let isStatusHeard = current.priority != .rerouteStatus || request.priority == .maneuverNow
        if request.priority > current.priority, !request.priority.isAlert, isStatusHeard {
            self.current = request
            return .interrupt
        }
        waiting[request.priority] = Waiting(request: request, since: now)
        return .queued
    }

    /// The prompt in progress ended. Returns the next one to speak, if any is still worth saying.
    mutating func finishCurrent(now: Date, along: Double?) -> SpeechRequest? {
        current = nil
        prune(now: now, along: along)
        guard let next = waiting.keys.max() else { return nil }
        current = waiting.removeValue(forKey: next)?.request
        return current
    }

    /// Drops waiting prompts the car has passed or that waited too long. Returns the keys dropped.
    @discardableResult
    mutating func prune(now: Date, along: Double?) -> [String] {
        var dropped: [String] = []
        for (priority, entry) in waiting {
            let age = now.timeIntervalSince(entry.since)
            let expired = age > (priority.isAlert ? Self.alertWaitSeconds : Self.queueLifeSeconds)
            var passed = false
            if let limit = entry.request.validUntilAlong, let along { passed = along > limit }
            if expired || passed {
                waiting.removeValue(forKey: priority)
                if let key = entry.request.key { dropped.append(key) }
            }
        }
        return dropped
    }
}

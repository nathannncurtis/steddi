import Foundation

/// When to ask for the live time along the route being driven, and when to say there is none.
struct LiveTimeSchedule {
    static let noticeSeconds: TimeInterval = 10
    /// Waits between the first asks, until one is answered. The last one repeats.
    static let retrySeconds: [TimeInterval] = [15, 15, 60]
    static let steadySeconds: TimeInterval = 5 * 60
    /// An ask that hangs in a dead zone counts as unanswered after this long.
    static let hangSeconds: TimeInterval = 15

    var hasLiveTime = false
    private var firstAsk: Date?
    private var lastAsk: Date?
    private var isWaiting = false
    private var unanswered = 0

    func isDue(at now: Date) -> Bool {
        guard let lastAsk else { return true }
        let waited = now.timeIntervalSince(lastAsk)
        if isWaiting, waited < Self.hangSeconds { return false }
        let wait = hasLiveTime
            ? Self.steadySeconds
            : Self.retrySeconds[min(max(unanswered - 1, 0), Self.retrySeconds.count - 1)]
        return waited >= wait
    }

    func isMissing(at now: Date) -> Bool {
        guard !hasLiveTime, let firstAsk else { return false }
        return now.timeIntervalSince(firstAsk) >= Self.noticeSeconds
    }

    mutating func asked(at now: Date) {
        firstAsk = firstAsk ?? now
        lastAsk = now
        isWaiting = true
        unanswered += 1
    }

    /// False when a later ask has replaced the one sent at `sent`.
    mutating func answered(_ sent: Date) -> Bool {
        guard isWaiting, lastAsk == sent else { return false }
        isWaiting = false
        return true
    }

    /// The next fix asks again at once, as when signal is known to be back.
    mutating func askSoon() {
        lastAsk = nil
        isWaiting = false
    }
}

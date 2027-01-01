import Foundation
import MapKit

/// Apple refuses directions for a while once a phone asks too often, and publishes no number.
/// Refusals have been reported at 50 a minute, so drive times stop short of that and leave room
/// for the routes a driver asks for.
actor AppleRequestBudget {
    static let shared = AppleRequestBudget()

    struct Spent: Error {}

    static let window: TimeInterval = 60
    static let limit = 35

    private let now: @Sendable () -> Date
    private var sent: [Date] = []
    private var restingUntil = Date.distantPast

    init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    /// Throws when a drive time has to wait.
    func spend() throws {
        let time = now()
        forgetOld(time)
        guard time >= restingUntil, sent.count < Self.limit else { throw Spent() }
        sent.append(time)
    }

    /// Counts a request the driver is waiting for, which always goes out.
    func count() {
        let time = now()
        forgetOld(time)
        sent.append(time)
    }

    /// Apple turned a request away.
    func rest() {
        restingUntil = now().addingTimeInterval(Self.window)
    }

    /// Rests when a request failed because there were too many, not for a lost connection.
    func rest(after error: Error) {
        if (error as? MKError)?.code == .loadingThrottled { rest() }
    }

    private func forgetOld(_ time: Date) {
        sent.removeAll { time.timeIntervalSince($0) >= Self.window }
    }
}

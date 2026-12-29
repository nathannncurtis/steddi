import Foundation
import CoreLocation

/// A request to start a commute, raised from outside the SwiftUI tree (Siri /
/// CarPlay / a notification action or deep link) and consumed by the drive session.
enum PendingCommuteStart: Equatable {

    /// Start a specific commute+direction (from a smart-commute alert deep link
    /// that carries the ids).
    case specific(commuteId: UUID, direction: CommuteDirection?)

    /// Start the user's first active commute, resolving direction at consume
    /// time (Siri "start my commute", the CarPlay dashboard button).
    case firstActive
}

/// Mailbox for start-commute requests raised outside the app's views (Siri,
/// CarPlay, a notification action, a deep link). The drive session drains it.
@Observable
@MainActor
final class PendingCommuteStartStore {

    static let shared = PendingCommuteStartStore()

    /// The queued request, or nil when there's nothing to consume.
    private(set) var pending: PendingCommuteStart?

    /// Bumped on every `request` so an Observation-tracking view re-runs even
    /// when two consecutive requests carry the same payload.
    private(set) var version: Int = 0

    init() {}

    /// A request older than this was never picked up and is not started late.
    static let maxAge: TimeInterval = 120

    private var requestedAt: Date?

    /// Queue a start request. The most recent request wins.
    func request(_ action: PendingCommuteStart, at now: Date = Date()) {
        pending = action
        requestedAt = now
        version &+= 1
    }

    /// Take the pending request unless it has gone stale.
    func consume(now: Date) -> PendingCommuteStart? {
        let age = requestedAt.map { now.timeIntervalSince($0) } ?? 0
        guard let action = consume(), age <= Self.maxAge else { return nil }
        return action
    }

    /// Take and clear the pending request, if any. Returns nil when empty.
    func consume() -> PendingCommuteStart? {
        defer { pending = nil }
        return pending
    }
}

// MARK: - UI / Navigation Routes

/// A UI/navigation route raised from outside the SwiftUI tree (CarPlay, the
/// dashboard, a deep link). The sibling of
/// `PendingCommuteStart` for intents that aren't "start a saved commute".
enum PendingUIRoute: Equatable {

    /// Surface the Places tab so the driver can pick a destination (CarPlay
    /// dashboard "Recent Places").
    case showPlaces

    /// Begin navigation to an arbitrary coordinate (CarPlay route-preview
    /// "Start Navigation", `steddi://navigate?lat=&lng=&name=`).
    case navigate(name: String, coordinate: CLLocationCoordinate2D)

    /// Open the in-app destination search pre-seeded with a query
    /// (`steddi://search?q=`).
    case search(query: String)

    static func == (lhs: PendingUIRoute, rhs: PendingUIRoute) -> Bool {
        switch (lhs, rhs) {
        case (.showPlaces, .showPlaces):
            return true
        case let (.navigate(ln, lc), .navigate(rn, rc)):
            return ln == rn
                && lc.latitude == rc.latitude
                && lc.longitude == rc.longitude
        case let (.search(lq), .search(rq)):
            return lq == rq
        default:
            return false
        }
    }
}

/// Mailbox for UI and navigation routes raised outside the app's views. The
/// drive session takes `.navigate`; HomeView takes the rest.
@Observable
@MainActor
final class PendingUIRouteStore {

    static let shared = PendingUIRouteStore()

    /// The queued route, or nil when there's nothing to consume.
    private(set) var pending: PendingUIRoute?

    /// Bumped on every `request` so an Observation-tracking view re-runs even
    /// when two consecutive requests carry the same payload.
    private(set) var version: Int = 0

    init() {}

    static let maxAge: TimeInterval = 120

    private var requestedAt: Date?

    /// Queue a route. The most recent route wins.
    func request(_ route: PendingUIRoute, at now: Date = Date()) {
        pending = route
        requestedAt = now
        version &+= 1
    }

    /// Take a pending `.navigate` unless it has gone stale. Other routes stay.
    func consumeNavigation(now: Date) -> (name: String, coordinate: CLLocationCoordinate2D)? {
        guard case .navigate(let name, let coordinate) = pending else { return nil }
        let age = requestedAt.map { now.timeIntervalSince($0) } ?? 0
        pending = nil
        return age <= Self.maxAge ? (name, coordinate) : nil
    }

    /// Take a pending route that only changes what the phone shows.
    func consumePresentation() -> PendingUIRoute? {
        switch pending {
        case .showPlaces, .search:
            return consume()
        case .navigate, .none:
            return nil
        }
    }

    /// Take and clear the pending route, if any. Returns nil when empty.
    func consume() -> PendingUIRoute? {
        defer { pending = nil }
        return pending
    }
}

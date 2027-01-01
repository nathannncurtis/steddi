import CoreLocation
import SwiftUI

/// One card in the home panel.
enum HomeCard: Hashable {
    case commute(UUID), place(UUID), trip(UUID)

    var id: UUID {
        switch self {
        case .commute(let id), .place(let id), .trip(let id): return id
        }
    }

    var tab: HomeView.SheetTab {
        switch self {
        case .commute: return .commutes
        case .place: return .places
        case .trip: return .trips
        }
    }

    /// Whether the card asked for this drive.
    func started(_ request: DriveStartRequest, place: PinnedLocation? = nil) -> Bool {
        switch (self, request) {
        case (.commute(let id), .commute(let asked, _)): return id == asked
        case (.trip(let id), .trip(let asked)): return id == asked
        case (.place, .place(let name, let coordinate, _)):
            guard let place else { return false }
            return place.name == name && place.latitude == coordinate.latitude
                && place.longitude == coordinate.longitude
        default: return false
        }
    }
}

/// The cards there are, to tell which one was just saved.
struct HomeCards: Equatable {
    /// How long a new card keeps its outline.
    static let outlineSeconds: TimeInterval = 1.5

    var commutes: Set<UUID> = []
    var places: Set<UUID> = []
    var trips: Set<UUID> = []

    /// Nil when several came at once, as a restored backup does. A new commute or trip may bring its
    /// places along, so those are asked about first.
    func added(to old: HomeCards) -> HomeCard? {
        let newTrips = trips.subtracting(old.trips)
        let newCommutes = commutes.subtracting(old.commutes)
        let newPlaces = places.subtracting(old.places)
        if !newTrips.isEmpty { return newTrips.count == 1 ? newTrips.first.map { .trip($0) } : nil }
        if !newCommutes.isEmpty { return newCommutes.count == 1 ? newCommutes.first.map { .commute($0) } : nil }
        return newPlaces.count == 1 ? newPlaces.first.map { .place($0) } : nil
    }
}

/// Around a list: brings the card that was just saved into view.
struct ScrollsToNewCard: ViewModifier {
    let card: HomeCard?

    func body(content: Content) -> some View {
        ScrollViewReader { scroller in
            content
                .onAppear { show(card, in: scroller) }
                .onChange(of: card) { _, card in show(card, in: scroller) }
        }
    }

    private func show(_ card: HomeCard?, in scroller: ScrollViewProxy) {
        guard let card else { return }
        // The row is not in the list yet while this update runs.
        Task { withAnimation(TransitionKit.standardEntrance) { scroller.scrollTo(card.id, anchor: .center) } }
    }
}

extension View {
    func outlined(_ isNew: Bool) -> some View {
        overlay {
            RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium)
                .strokeBorder(SteddiTheme.accent, lineWidth: 2)
                .opacity(isNew ? 1 : 0)
                .allowsHitTesting(false)
        }
        .animation(TransitionKit.quickFade, value: isNew)
    }
}

/// The box that says a route is being looked for.
enum RouteWait {
    /// Most answers come sooner than this, so the box stays away.
    static let boxDelay: TimeInterval = 0.5
    static let boxShortest: TimeInterval = 0.7

    /// How much longer a box that is up has to stay.
    static func remaining(shownAt: Date, now: Date) -> TimeInterval {
        max(0, boxShortest - now.timeIntervalSince(shownAt))
    }
}

/// What was open on Home when the app left the screen is of no use hours later.
enum HomeAbsence {
    static let longSeconds: TimeInterval = 30 * 60

    static func startsFresh(
        leftAt: Date?, now: Date, phase: DrivePhase, isAsking: Bool, hasStartWaiting: Bool
    ) -> Bool {
        guard let leftAt, phase == .idle, !isAsking, !hasStartWaiting else { return false }
        return now.timeIntervalSince(leftAt) >= longSeconds
    }
}

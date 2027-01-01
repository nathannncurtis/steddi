import SwiftUI

struct WayAroundQuestion: ViewModifier {
    @Environment(DriveSession.self) private var session
    @Environment(\.modelContext) private var modelContext
    /// While true the question is kept for later.
    var isHidden: @MainActor () -> Bool
    var answered: @MainActor () -> Void

    func body(content: Content) -> some View {
        content.alert(
            "Make the way you go around part of your route?",
            isPresented: Binding(get: { session.wayAroundOffer != nil && !isHidden() }, set: { _ in }),
            presenting: session.wayAroundOffer
        ) { _ in
            Button("Yes") { answer(true) }
            Button("No", role: .cancel) { answer(false) }
        } message: { offer in
            Text("You went around the same part of your route to \(offer.destinationName) on \(WayAround.askAfterDays) days. Only that part changes.")
        }
    }

    private func answer(_ takesIt: Bool) {
        let routeID = session.wayAroundOffer?.routeID
        session.answerWayAround(takesIt)
        if takesIt, let routeID, let route = NavigationStateManager.fetchLiveRoute(id: routeID, in: modelContext) {
            Task { await SavedRouteTurns.live.update(route) }
        }
        answered()
    }
}

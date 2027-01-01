import CoreLocation
import Foundation
import SwiftData
import Testing
@testable import Steddi

@Suite("Home cards")
@MainActor
struct HomeCardTests {

    private let a = UUID(), b = UUID(), c = UUID()

    @Test("A new place, commute or trip is the card to show")
    func newCard() {
        #expect(HomeCards(places: [a, b]).added(to: HomeCards(places: [a])) == .place(b))
        #expect(HomeCards(trips: [c]).added(to: HomeCards()) == .trip(c))
        #expect(HomeCard.place(a).tab == .places)
    }

    @Test("A commute saved together with its places shows the commute")
    func commuteBringsPlaces() {
        #expect(HomeCards(commutes: [a], places: [b, c]).added(to: HomeCards()) == .commute(a))
    }

    @Test("Nothing to show when cards went away, or many came back from a backup")
    func nothingNew() {
        #expect(HomeCards(places: [a]).added(to: HomeCards(places: [a, b])) == nil)
        #expect(HomeCards(places: [a, b]).added(to: HomeCards()) == nil)
        #expect(HomeCards(commutes: [a, b], places: [c]).added(to: HomeCards()) == nil)
    }

    @Test("Only the card that asked for the drive shows that it is working")
    func workingCard() {
        let gym = PinnedLocation(name: "Gym", latitude: 1, longitude: 2)
        let other = PinnedLocation(name: "Gym", latitude: 1, longitude: 3)
        let asked = DriveStartRequest.place(name: "Gym", coordinate: gym.coordinate, address: nil)
        #expect(HomeCard.place(gym.id).started(asked, place: gym))
        #expect(!HomeCard.place(other.id).started(asked, place: other))
        #expect(HomeCard.commute(a).started(.commute(id: a, direction: nil)))
        #expect(!HomeCard.commute(a).started(.commute(id: b, direction: nil)))
        #expect(!HomeCard.trip(a).started(.commute(id: a, direction: nil)))
    }

    @Test("The route box stays up for at least 0.7 seconds once it is there")
    func routeBox() {
        let shown = Date(timeIntervalSince1970: 1_000)
        #expect(abs(RouteWait.remaining(shownAt: shown, now: shown.addingTimeInterval(0.2)) - 0.5) < 0.001)
        #expect(RouteWait.remaining(shownAt: shown, now: shown.addingTimeInterval(3)) == 0)
    }

    @Test("Home opens fresh after half an hour away, and never over a drive, a question or a start")
    func longAway() {
        let left = Date(timeIntervalSince1970: 1_000)
        func fresh(
            after seconds: TimeInterval, phase: DrivePhase = .idle, isAsking: Bool = false, waiting: Bool = false
        ) -> Bool {
            HomeAbsence.startsFresh(
                leftAt: left, now: left.addingTimeInterval(seconds), phase: phase,
                isAsking: isAsking, hasStartWaiting: waiting
            )
        }
        #expect(fresh(after: 30 * 60))
        #expect(!fresh(after: 30 * 60 - 1))
        #expect(!fresh(after: 3_600, phase: .active))
        #expect(!fresh(after: 3_600, phase: .routing))
        #expect(!fresh(after: 3_600, isAsking: true))
        #expect(!fresh(after: 3_600, waiting: true))
        #expect(!HomeAbsence.startsFresh(leftAt: nil, now: left, phase: .idle, isAsking: false, hasStartWaiting: false))
    }

    @Test("Near its start the commute card shows today's minutes, then the usual ones, and elsewhere miles")
    func commuteMinutes() throws {
        let container = try ModelContainer(
            for: ModelStoreLocator.schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        func place(_ name: String, east: Double) -> PinnedLocation {
            let at = DriveTestRoad.point(east: east)
            return PinnedLocation(name: name, latitude: at.latitude, longitude: at.longitude)
        }
        let commute = Commute(name: "Work run", origin: place("Home", east: 0), destination: place("Work", east: 20_000))
        container.mainContext.insert(commute)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let checked = CheckedCommute()
        func text(east: Double, after seconds: TimeInterval = 0) -> String? {
            CommuteCardTime.text(
                for: commute, .originToDestination, from: DriveTestRoad.fix(east: east, at: now),
                checked: checked, now: now.addingTimeInterval(seconds)
            )
        }
        #expect(text(east: 0) == nil)
        checked.note(commute: "Work run", destination: "Home", minutes: 30, at: now)
        #expect(text(east: 0) == nil)
        checked.note(commute: "Work run", destination: "Work", minutes: 34, at: now)
        #expect(text(east: 0) == "34 min")
        #expect(text(east: 0, after: 30 * 60) == "34 min")
        #expect(text(east: 0, after: 30 * 60 + 1) == nil)
        #expect(text(east: 2_500) == nil)
        withExtendedLifetime(container) {}
    }

    @Test("The address fills in the name, and the first letter typed replaces it")
    func filledInName() {
        var draft = PlaceDraft()
        draft.fill(name: "14 Cedar Way")
        #expect(draft.name == "14 Cedar Way")
        draft.type("14 Cedar WayT")
        #expect(draft.name == "T")
        draft.type("Tr")
        #expect(draft.name == "Tr")
        draft.fill(name: "14 Cedar Way")
        #expect(draft.name == "Tr")
    }

    @Test("A name that was typed or came with a search result is added to, not replaced")
    func keptName() {
        var draft = PlaceDraft(name: "Juniper Lake")
        draft.type("Juniper Lake ")
        #expect(draft.name == "Juniper Lake ")
        var cleared = PlaceDraft()
        cleared.type("T")
        cleared.type("")
        cleared.fill(name: "14 Cedar Way")
        #expect(cleared.name.isEmpty)
    }

    @Test("A spot low on an upright screen moves above the form; sideways nothing moves")
    func spotAboveForm() {
        let upright = CGSize(width: 400, height: 900)
        #expect(SteddiMapContainer.heightAboveForm(of: 700, in: upright) == 360)
        #expect(SteddiMapContainer.heightAboveForm(of: 300, in: upright) == 300)
        #expect(SteddiMapContainer.heightAboveForm(of: 350, in: CGSize(width: 900, height: 400)) == 350)
    }
}

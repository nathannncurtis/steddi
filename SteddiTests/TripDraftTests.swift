import CoreLocation
import Foundation
import Testing
@testable import Steddi

@Suite("Planning a trip")
struct TripDraftTests {
    private func draft(stops: Int) -> TripDraft {
        var draft = TripDraft()
        for index in 0..<stops { draft.add(DriveTestRoad.point(east: Double(index) * 1_000)) }
        return draft
    }

    private let cafe = PlaceLookup.Found(name: "1 Main St, Springfield", address: "1 Main St, Springfield, KS 67000")

    @Test("The trip's own choices start the way Settings has them, and stay as they are changed")
    func ownPreferences() {
        var draft = draft(stops: 1)
        draft.setOwnPreferences(true, defaults: RoutePreferences(avoidsTolls: true, avoidsHighways: false))
        #expect(draft.avoidsTolls)
        #expect(!draft.avoidsHighways)
        draft.avoidsTolls = false
        draft.setOwnPreferences(true, defaults: RoutePreferences(avoidsTolls: true, avoidsHighways: true))
        #expect(!draft.avoidsTolls)
        let made = draft.makeTrip()
        #expect(made.trip.avoidsTolls == false)
        #expect(made.trip.avoidsHighways == false)
    }

    @Test("A trip without its own choices keeps following Settings")
    func followsSettings() {
        let made = draft(stops: 1).makeTrip()
        #expect(made.trip.avoidsTolls == nil)
        #expect(made.trip.avoidsHighways == nil)
    }

    @Test("A tapped stop takes the name of its place, and a typed name is never replaced")
    func names() throws {
        var draft = draft(stops: 2)
        let first = try #require(draft.unnamed)
        #expect(first.id == draft.stops[0].id)
        draft.answer(cafe, for: first.id)
        #expect(draft.name(at: 0) == cafe.name)
        #expect(draft.unnamed?.id == draft.stops[1].id)
        let second = draft.stops[1].id
        draft.type("Grandma", for: second)
        #expect(draft.unnamed == nil)
        draft.answer(cafe, for: second)
        #expect(draft.name(at: 1) == "Grandma")
        let made = draft.makeTrip()
        #expect(made.stops.map(\.name) == [cafe.name, "Grandma"])
        #expect(made.stops[0].address == cafe.address)
        #expect(made.stops.allSatisfy { $0.needsName == nil })
    }

    @Test("A stop without an answer is called by its place in the list, also after the list changes")
    func placeholders() {
        var draft = draft(stops: 3)
        for stop in draft.stops { draft.answer(nil, for: stop.id) }
        #expect(draft.unnamed == nil)
        let last = draft.stops[2].id
        draft.move(from: IndexSet(integer: 2), to: 0)
        #expect(draft.stops[0].id == last)
        #expect(draft.name(at: 0) == "Stop 1")
        draft.remove(last)
        #expect(draft.stops.indices.map(draft.name(at:)) == ["Stop 1", "Stop 2"])

        let made = draft.makeTrip()
        #expect(made.stops.allSatisfy { $0.needsName == true })
        made.stops[0].take(cafe)
        #expect(made.stops[0].name == cafe.name)
        made.stops[1].rename(to: "Grandma")
        made.stops[1].take(cafe)
        #expect(made.stops[1].name == "Grandma")
    }

    @Test("Moving stops down the list keeps their order")
    func moving() {
        var draft = draft(stops: 4)
        let ids = draft.stops.map(\.id)
        draft.move(from: IndexSet([0, 1]), to: 3)
        #expect(draft.stops.map(\.id) == [ids[2], ids[0], ids[1], ids[3]])
    }

    @Test("Two stops are asked about before they are thrown away")
    func discarding() {
        let one = draft(stops: 1), two = draft(stops: 2)
        #expect(!one.isWorthKeeping)
        #expect(two.isWorthKeeping)
        #expect(!two.canSave)
    }

    @Test("Ending a trip early asks when two or more stops are left")
    @MainActor
    func asksBeforeEnding() {
        #expect(!TripArrivalPromptSheet.asksBeforeEnding(stopsLeft: 1))
        #expect(TripArrivalPromptSheet.asksBeforeEnding(stopsLeft: 2))
    }
}

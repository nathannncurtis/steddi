import CoreLocation
import Foundation
import SwiftData
import Testing
@testable import Steddi

@Suite("Home search stays where the driver left it")
@MainActor
struct HomeSearchTests {

    private let clock = TestClock()
    private let lake = GeocodingResult(name: "Juniper Lake", address: "", coordinate: DriveTestRoad.point(east: 9_000))

    private func makeSearch() -> HomeSearch {
        let clock = self.clock, lake = self.lake
        return HomeSearch(places: PlaceSearch { text, _ in text == "nothing" ? [] : [lake] }, now: { clock.now })
    }

    private func typed(_ text: String, in search: HomeSearch) async {
        search.type(text, near: nil) { [] }
        await search.places.task?.value
    }

    @Test("Back from the route screen: the words, the results and the tapped place are there, without the keyboard")
    func keptOverRouteScreen() async {
        let search = makeSearch()
        search.open()
        #expect(search.takesKeyboard())
        await typed("juniper", in: search)
        search.pick(lake)
        // The view is built again when the route screen closes, and when the phone turns.
        #expect(!search.takesKeyboard())
        #expect(search.isOpen)
        #expect(search.query == "juniper")
        #expect(search.places.results.map(\.name) == ["Juniper Lake"])
        #expect(search.picked == lake)
    }

    @Test("Typing or clearing the box closes the old place's card")
    func typingClosesCard() async {
        let search = makeSearch()
        search.open()
        await typed("juniper", in: search)
        search.pick(lake)
        search.type("juniper", near: nil) { [] }
        #expect(search.picked == lake)
        await typed("nothing", in: search)
        #expect(search.picked == nil)
        #expect(search.places.status == .empty)
        search.pick(lake)
        search.type("", near: nil) { [] }
        #expect(search.picked == nil)
        #expect(search.places.status == .idle)
    }

    @Test("Untouched for ten minutes it closes, and a touch starts the ten minutes again")
    func closesUntouched() async {
        let search = makeSearch()
        search.open()
        await typed("juniper", in: search)
        clock.advance(HomeSearch.keepSeconds - 1)
        search.closeIfUntouched()
        #expect(search.isOpen)
        search.touch()
        clock.advance(HomeSearch.keepSeconds - 1)
        search.closeIfUntouched()
        #expect(search.isOpen)
        clock.advance(1)
        search.closeIfUntouched()
        #expect(!search.isOpen)
        #expect(search.query.isEmpty)
        #expect(search.places.results.isEmpty)
    }

    @Test("A second search link while search is open replaces the words")
    func secondLink() async {
        let search = makeSearch()
        search.open(asking: "juniper", near: nil) { [] }
        await search.places.task?.value
        search.pick(lake)
        search.open(asking: "nothing", near: nil) { [] }
        await search.places.task?.value
        #expect(search.query == "nothing")
        #expect(search.picked == nil)
        #expect(search.places.status == .empty)
    }

    private func spot(_ name: String, east: Double) -> GeocodingResult {
        GeocodingResult(name: name, address: "", coordinate: DriveTestRoad.point(east: east))
    }

    /// Two answers in a row, the second one putting a new place on top.
    private func searchWithTwoAnswers(between: (HomeSearch) -> Void = { _ in }) async -> HomeSearch {
        let first = [spot("Cedar Cafe", east: 100), spot("Cedar Books", east: 200)]
        let second = [spot("Cedar Park", east: 300)] + first
        let clock = self.clock
        let search = HomeSearch(places: PlaceSearch { text, _ in text == "ced" ? first : second }, now: { clock.now })
        search.open()
        await typed("ced", in: search)
        clock.advance(5)
        between(search)
        await typed("ceda", in: search)
        return search
    }

    @Test("A tap as the rows change gets the place that was there; a moment later it gets the new one")
    func tapAsRowsChange() async {
        let search = await searchWithTwoAnswers()
        #expect(search.rows.map(\.name) == ["Cedar Park", "Cedar Cafe", "Cedar Books"])
        #expect(search.place(at: 1, tapped: search.rows[1]).name == "Cedar Books")
        #expect(search.place(at: 2, tapped: search.rows[2]).name == "Cedar Books")
        clock.advance(HomeSearch.settleSeconds)
        #expect(search.place(at: 1, tapped: search.rows[1]).name == "Cedar Cafe")
    }

    @Test("The rows stay put under a finger and change when it lifts")
    func rowsHeldUnderFinger() async {
        let search = await searchWithTwoAnswers { $0.listTouched(true) }
        #expect(search.rows.map(\.name) == ["Cedar Cafe", "Cedar Books"])
        search.listTouched(false)
        #expect(search.rows.first?.name == "Cedar Park")
    }

    @Test("A finger that rests on the list does not hold the rows for good")
    func restingFinger() async {
        let search = await searchWithTwoAnswers {
            $0.listTouched(true)
            clock.advance(HomeSearch.longestHold)
        }
        #expect(search.rows.first?.name == "Cedar Park")
    }

    @Test("A place found by both answers is the same row")
    func sameRow() {
        #expect(spot("Cedar Cafe", east: 100).id == spot("Cedar Cafe", east: 100).id)
        #expect(spot("Cedar Cafe", east: 100).id != spot("Cedar Cafe", east: 900).id)
    }

    @Test("Saved places come first by the start of a word, and their address counts from three letters")
    func savedPlacesFirst() {
        func place(_ name: String, _ address: String?) -> PinnedLocation {
            PinnedLocation(name: name, latitude: 1, longitude: 1, address: address)
        }
        let places = [
            place("Gym", "12 Cedar Way"), place("Old Gym", nil), place("Analog Gymnasium", nil),
            place("Gymkhana", nil), place("Work", "9 Juniper Road"), place("Cabin", nil),
        ]
        func names(_ text: String) -> [String] { HomeSearch.savedPlaces(for: text, in: places).map(\.name) }
        #expect(names("gym") == ["Gym", "Old Gym", "Analog Gymnasium"])
        #expect(names("ym").isEmpty)
        #expect(names("old g") == ["Old Gym"])
        #expect(names("ce").isEmpty)
        #expect(names("ced") == ["Gym"])
        #expect(names(" ") == ["Gym", "Old Gym", "Analog Gymnasium", "Gymkhana", "Work"])
    }

    @Test("Search opened to save a place forgets that when it closes")
    func openedToSave() {
        let search = makeSearch()
        search.open(toSave: true)
        #expect(search.isForSaving)
        search.close()
        search.open()
        #expect(!search.isForSaving)
    }

    @Test("The save form opens only when no drive is running, starting or being looked at")
    func placeForm() {
        #expect(HomeView.opensPlaceForm(phase: .idle, isPreviewing: false))
        #expect(!HomeView.opensPlaceForm(phase: .idle, isPreviewing: true))
        for phase in [DrivePhase.routing, .active, .arrived, .betweenLegs] {
            #expect(!HomeView.opensPlaceForm(phase: phase, isPreviewing: false))
        }
    }
}

@Suite("Commute cards on Home")
@MainActor
struct CommuteCardStateTests {

    private let container: ModelContainer
    private let commute: Commute
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        container = try ModelContainer(
            for: ModelStoreLocator.schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        func place(_ name: String, east: Double) -> PinnedLocation {
            let at = DriveTestRoad.point(east: east)
            return PinnedLocation(name: name, latitude: at.latitude, longitude: at.longitude)
        }
        let home = place("Home", east: 0), work = place("Work", east: 20_000)
        commute = Commute(name: "Work run", origin: home, destination: work)
        container.mainContext.insert(commute)
    }

    private func state(_ fix: CLLocation?, canBePlaced: Bool = true) -> CommuteCardState {
        CommuteCardState.of(commute, at: fix, cameToFront: now, canBePlaced: canBePlaced, now: now)
    }

    @Test("This morning's position does not point the card the wrong way")
    func oldPosition() {
        let atHome = DriveTestRoad.fix(east: 0, at: now.addingTimeInterval(-8 * 3_600))
        #expect(state(atHome) == .checking)
        #expect(state(nil) == .checking)
        #expect(state(DriveTestRoad.fix(east: 20_000, at: now.addingTimeInterval(1))) == .going(.destinationToOrigin))
        #expect(state(DriveTestRoad.fix(east: 0, at: now.addingTimeInterval(-60))) == .going(.originToDestination))
    }

    @Test("With location off there is nothing to wait for, so the card asks")
    func noPositionComing() {
        #expect(state(nil, canBePlaced: false) == .ask)
    }

    @Test("Near neither end the card asks")
    func nearNeitherEnd() {
        #expect(state(DriveTestRoad.fix(east: 10_000, at: now)) == .ask)
    }

    @Test("A commute that lost a place says so instead of offering a direction")
    func missingPlace() {
        commute.destination = nil
        #expect(state(DriveTestRoad.fix(east: 0, at: now)) == .missingPlace)
        #expect(state(nil) == .missingPlace)
    }

    @Test("A tap right after the card turned starts nothing; one a moment later does")
    func tapAsCardTurns() {
        let turns = CommuteCardTurns(), id = UUID()
        #expect(turns.isSettled(id, at: now))
        turns.note(id, from: .checking, to: .going(.originToDestination), at: now)
        #expect(turns.isSettled(id, at: now))
        turns.note(id, from: .going(.originToDestination), to: .going(.destinationToOrigin), at: now)
        #expect(!turns.isSettled(id, at: now.addingTimeInterval(0.3)))
        #expect(turns.isSettled(id, at: now.addingTimeInterval(0.5)))
    }
}

@Suite("Saving a place")
@MainActor
struct PlaceDraftTests {

    private let container: ModelContainer
    private let spot = DriveTestRoad.point(east: 500)

    init() throws {
        container = try ModelContainer(
            for: ModelStoreLocator.schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
    }

    private var saved: [PinnedLocation] {
        (try? container.mainContext.fetch(FetchDescriptor<PinnedLocation>(sortBy: PinnedLocation.listOrder))) ?? []
    }

    @Test("An icon the driver picked stays when the category changes; otherwise it follows the category")
    func icon() {
        var draft = PlaceDraft(name: "Depot")
        draft.choose(.home)
        #expect(draft.icon == PlaceCategory.home.symbol)
        draft.pick(icon: "star.fill")
        draft.choose(.other)
        #expect(draft.icon == "star.fill")
        #expect(draft.category == .other)
    }

    @Test("A place that could not be saved is not left in the list, and a second try makes one")
    func failedSave() throws {
        let draft = PlaceDraft(name: "Depot")
        #expect(throws: TestFetchError.self) {
            try draft.save(at: spot, address: nil, in: container.mainContext) { _ in throw TestFetchError() }
        }
        #expect(saved.isEmpty)
        try draft.save(at: spot, address: nil, in: container.mainContext)
        #expect(saved.map(\.name) == ["Depot"])
    }

    @Test("A new place goes to the end of the driver's list")
    func newPlaceIsLast() throws {
        for name in ["First", "Second", "Third"] {
            try PlaceDraft(name: name).save(at: spot, address: nil, in: container.mainContext)
        }
        #expect(saved.map(\.name) == ["First", "Second", "Third"])
        #expect(saved.map(\.sortOrder) == [0, 1, 2])
    }
}

@Suite("Coming back from Settings")
@MainActor
struct SettingsReturnTests {

    private func locationOff() async throws -> (DriveHarness, FailedStart) {
        let h = DriveHarness()
        h.useSavedCommute()
        h.location.accessProblem = .off
        _ = await h.session.start(.commute(id: nil, direction: .originToDestination))
        return (h, try #require(h.session.failedStart))
    }

    @Test("Location off: a saved commute says so instead of opening a driving screen that cannot follow the car",
          arguments: [LocationProblem.off, .restricted, .approximate])
    func savedCommuteChecksFirst(_ problem: LocationProblem) async {
        let h = DriveHarness()
        h.useSavedCommute()
        h.location.accessProblem = problem
        let outcome = await h.session.start(.commute(id: nil, direction: .originToDestination))
        #expect(!outcome.didStart)
        #expect(h.session.failedStart?.failure == .noLocation)
        #expect(h.session.drive == nil)
        #expect(h.store.loggedStarts == 0)
    }

    @Test("Location turned on within five minutes: the drive that was asked for carries on, once")
    func carriesOn() async throws {
        let (h, failed) = try await locationOff()
        h.session.leaveForSettings(failed)
        h.session.dismissFailedStart()
        h.clock.advance(60)
        #expect(h.session.startAfterSettings()?.request == nil)
        h.location.accessProblem = nil
        h.clock.advance(DriveSession.settingsReturnSeconds - 60)
        let again = try #require(h.session.startAfterSettings()?.request)
        #expect(h.session.startAfterSettings()?.request == nil)
        #expect(await h.session.start(again).didStart)
    }

    @Test("After five minutes nothing starts by itself")
    func tooLate() async throws {
        let (h, failed) = try await locationOff()
        h.session.leaveForSettings(failed)
        h.location.accessProblem = nil
        h.clock.advance(DriveSession.settingsReturnSeconds + 1)
        #expect(h.session.startAfterSettings()?.request == nil)
    }

    @Test("Retry is offered only where it can work")
    func remedies() {
        typealias Failure = DriveStartFailure
        #expect(Failure.noLocation.remedy(cause: .off) == .settings)
        #expect(Failure.noLocation.remedy(cause: .approximate) == .settings)
        #expect(Failure.noLocation.remedy(cause: .restricted) == .none)
        #expect(Failure.noLocation.remedy(cause: .waiting) == .retry)
        #expect(Failure.notFound.remedy(cause: .waiting) == .none)
        #expect(Failure.noRoute(.noRoadsHere, .offline, to: "Depot").remedy(cause: .waiting) == .retry)
        #expect(Failure.noRoute(.notJoined, .nothingFound, to: "Depot").remedy(cause: .waiting) == .none)
    }
}

@Suite("The arrow on the home map")
struct PuckCourseTests {

    private func fix(course: Double, speed: Double) -> CLLocation {
        DriveTestRoad.fix(east: 0, speed: speed, course: course, at: Date(timeIntervalSince1970: 1_800_000_000))
    }

    @Test("It points up until the car moves, then the way the car last moved, whichever way the map is turned")
    func pointsTheWayTheCarMoved() {
        var puck = PuckCourse()
        puck.note(fix(course: 90, speed: 0.5))
        #expect(puck.turn(mapHeading: 30) == 0)
        puck.note(fix(course: 90, speed: 5))
        #expect(abs(puck.turn(mapHeading: 0) - .pi / 2) < 0.001)
        #expect(abs(puck.turn(mapHeading: 90)) < 0.001)
        puck.note(fix(course: 200, speed: 0.3))
        puck.note(fix(course: -1, speed: 5))
        #expect(puck.degrees == 90)
    }
}

import Testing
import Foundation
import CoreLocation
import MapKit
import SwiftData
@testable import Steddi

@Suite("Roads fetched ahead of time")
@MainActor
struct TripRoadTests {

    private final class World {
        let directory = temporaryDirectory()
        var needs: TripRoadNeeds
        var allowed = true
        var answers = true
        var asksServers = true
        var hasRoom = true
        var line: [CLLocationCoordinate2D]? = DriveTestRoad.line(lengthMeters: 20_000)
        var now = Date()
        var onKeep: () -> Void = {}
        private(set) var kept: [Set<RoadTile>] = []
        private(set) var lineRequests = 0
        private(set) var serverRequests = 0
        private(set) var rests: [TimeInterval] = []

        init(_ needs: TripRoadNeeds) { self.needs = needs }

        @MainActor
        func keeper() -> TripRoadKeeper {
            TripRoadKeeper(.init(
                needs: { self.needs },
                isAllowed: { self.allowed },
                findLine: { _ in
                    self.lineRequests += 1
                    return self.line
                },
                keep: { tiles in
                    if self.asksServers { self.serverRequests += 1 }
                    self.onKeep()
                    guard self.answers else { return false }
                    self.kept.append(tiles)
                    return true
                },
                makeRoom: { _ in self.hasRoom },
                serverRequests: { self.serverRequests },
                directory: directory,
                now: { self.now },
                rest: { self.rests.append($0) }
            ))
        }
    }

    private let home = DriveTestRoad.point(east: 0)
    private let work = DriveTestRoad.point(east: 20_000)

    private func commute() -> TripRoadNeeds {
        TripRoadNeeds(savedRoutes: [], places: [home, work], links: [.init(from: home, to: work)])
    }

    @Test("A place gets the side streets around it and the main roads farther out")
    func aroundAPlace() {
        let tiles = TripRoadPlan.tiles(around: home)
        #expect(tiles.isSuperset(of: RoadBand.tiles(near: home)))
        #expect(tiles.isSuperset(of: RoadBand.tiles(around: DriveTestRoad.point(east: 9_000), meters: 0, tier: .arterial)))
        #expect(tiles.isDisjoint(with: RoadBand.tiles(around: DriveTestRoad.point(east: 9_000), meters: 0, tier: .local)))
    }

    @Test("Saved routes come first, then places, then the ways between; nothing is asked for twice")
    func order() throws {
        let needs = TripRoadNeeds(
            savedRoutes: [DriveTestRoad.line(lengthMeters: 12_000, north: 40_000)], places: [home], links: []
        )
        let line = DriveTestRoad.line(lengthMeters: 20_000)
        let plan = TripRoadPlan(needs, lines: [line])
        let first = try #require(plan.pieces.first)
        #expect(first.isSubset(of: plan.kept.savedRoutes))
        #expect(plan.kept.savedRoutes.isDisjoint(with: plan.kept.ahead))
        let all = plan.pieces.reduce(into: Set<RoadTile>()) { $0.formUnion($1) }
        #expect(all.count == plan.pieces.map(\.count).reduce(0, +))
        #expect(all.isSuperset(of: RoadBand.tiles(along: line, withEnds: true)))
    }

    @Test("Commutes, trips and saved places are all read, and a way with no saved route is looked up")
    func fromTheStore() throws {
        let container = try ModelContainer(
            for: ModelStoreLocator.schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let from = PinnedLocation(name: "Home", latitude: 40.0, longitude: -100.0)
        let to = PinnedLocation(name: "Office", latitude: 40.2, longitude: -100.0)
        let gym = PinnedLocation(name: "Gym", latitude: 40.1, longitude: -100.1)
        for place in [from, to, gym] { context.insert(place) }
        context.insert(Commute(name: "Work", origin: from, destination: to))
        try context.save()

        let needs = TripRoadNeeds(in: context)
        #expect(needs.places.count == 3)
        #expect(needs.savedRoutes.isEmpty)
        // Both ways of the commute, and the gym with each end.
        #expect(needs.links.count == 4)
    }

    @Test("The roads kept for a leg are looked up with that leg's own toll and highway choices")
    func ownPreferences() throws {
        let container = try ModelContainer(
            for: ModelStoreLocator.schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let trip = Trip(name: "Coast")
        trip.avoidsTolls = true
        trip.avoidsHighways = false
        context.insert(trip)
        for index in 0..<2 {
            let stop = TripStop(
                order: index, name: "Stop \(index)", latitude: 40 + Double(index) * 0.2, longitude: -100
            )
            context.insert(stop)
            stop.trip = trip
        }
        try context.save()
        let link = try #require(TripRoadNeeds(in: context).links.first)
        #expect(link.preferences.avoidsTolls)
        #expect(!link.preferences.avoidsHighways)
        #expect(link.key != TripRoadNeeds.Link(from: link.from, to: link.to).key)
    }

    @Test("Every piece is fetched once, with a rest after each server request, and Apple is asked once a way")
    func run() async {
        let world = World(commute())
        defer { try? FileManager.default.removeItem(at: world.directory) }
        let keeper = world.keeper()
        keeper.wake()
        await keeper.work?.value
        #expect(world.lineRequests == 1)
        #expect(world.kept.count >= 4)
        #expect(world.rests.count == world.kept.count + 1)
        #expect(!RoadShelf.Kept.read(in: world.directory).ahead.isEmpty)

        let next = world.keeper()
        next.wake()
        await next.work?.value
        #expect(world.lineRequests == 1)
    }

    @Test("No work on a metered connection or during a drive, and it stops when one begins")
    func notAllowed() async {
        let world = World(commute())
        defer { try? FileManager.default.removeItem(at: world.directory) }
        world.allowed = false
        let keeper = world.keeper()
        keeper.wake()
        #expect(keeper.work == nil)

        world.allowed = true
        world.onKeep = { world.allowed = false }
        keeper.wake()
        await keeper.work?.value
        #expect(world.kept.count == 1)
    }

    @Test("The day's requests to the map servers are limited, and the next day carries on")
    func dailyLimit() async {
        let world = World(TripRoadNeeds(
            savedRoutes: [DriveTestRoad.line(lengthMeters: 600_000, spacing: 1_000)], places: [], links: []
        ))
        defer { try? FileManager.default.removeItem(at: world.directory) }
        let keeper = world.keeper()
        keeper.wake()
        await keeper.work?.value
        #expect(world.kept.count == TripRoadKeeper.requestsPerDay)
        keeper.wake()
        await keeper.work?.value
        #expect(world.kept.count == TripRoadKeeper.requestsPerDay)
        world.now = world.now.addingTimeInterval(86_400)
        keeper.wake()
        await keeper.work?.value
        #expect(world.kept.count > TripRoadKeeper.requestsPerDay)
    }

    @Test("Hosted road files are fetched with no waiting and no daily limit")
    func hosted() async {
        let world = World(TripRoadNeeds(
            savedRoutes: [DriveTestRoad.line(lengthMeters: 600_000, spacing: 1_000)], places: [], links: []
        ))
        defer { try? FileManager.default.removeItem(at: world.directory) }
        world.asksServers = false
        let keeper = world.keeper()
        keeper.wake()
        await keeper.work?.value
        #expect(world.kept.count > TripRoadKeeper.requestsPerDay)
        #expect(world.rests.isEmpty)
    }

    @Test("A server that refuses is left alone for a while; a full shelf ends the work")
    func refusedOrFull() async {
        let world = World(commute())
        defer { try? FileManager.default.removeItem(at: world.directory) }
        world.answers = false
        let keeper = world.keeper()
        keeper.wake()
        await keeper.work?.value
        #expect(world.serverRequests == 1)
        keeper.wake()
        #expect(keeper.work == nil)

        world.now = world.now.addingTimeInterval(TripRoadKeeper.waitAfterFailure + 1)
        world.hasRoom = false
        keeper.wake()
        await keeper.work?.value
        #expect(world.serverRequests == 1)
    }

    // MARK: - What is given up

    @Test("Over the limit, unplanned roads go first, saved routes last, and the drive's own never")
    func shelf() {
        func tile(_ row: Int) -> RoadTile { RoadTile(tier: 2, row: row, column: 0) }
        func file(_ row: Int, age: TimeInterval) -> RoadDataCache.SavedFile {
            RoadDataCache.SavedFile(
                url: URL(fileURLWithPath: "/roads/\(row)-\(Int(age))"),
                fetchedAt: Date(timeIntervalSince1970: 1_000_000 - age), tiles: [tile(row)], bytes: 100
            )
        }
        let files = [file(1, age: 50), file(2, age: 40), file(3, age: 30), file(4, age: 10), file(4, age: 60)]
        let kept = RoadShelf.Kept(savedRoutes: [tile(2)], ahead: [tile(3)])
        func removed(_ limit: Int, _ most: RoadShelf.Need) -> [String] {
            RoadShelf.removals(from: files, limit: limit, driving: [tile(1)], kept: kept, givingUp: most)
                .map(\.url.lastPathComponent)
        }
        #expect(removed(500, .savedRoutes).isEmpty)
        #expect(removed(400, .savedRoutes) == ["4-60"])
        #expect(removed(0, .savedRoutes) == ["4-60", "4-10", "3-30", "2-40"])
        #expect(removed(0, .unplanned) == ["4-60", "4-10"])
    }

    // MARK: - Search

    private func place(_ name: String) -> GeocodingResult {
        GeocodingResult(name: name, address: "", coordinate: home)
    }

    @Test("Search with no connection says so and offers matching saved places")
    func searchOffline() async {
        let search = PlaceSearch { _, _ in throw URLError(.notConnectedToInternet) }
        search.search("lib", near: nil) { [self.place("City Library"), self.place("Gym")] }
        #expect(search.status == .searching)
        #expect(search.message == nil)
        await search.task?.value
        #expect(search.status == .unreachable)
        #expect(search.results.map(\.name) == ["City Library"])
        #expect(search.message?.contains("needs a connection") == true)
    }

    @Test("Search that Apple answers with nothing says there are no results")
    func searchEmpty() async {
        let search = PlaceSearch { _, _ in throw MKError(.placemarkNotFound) }
        search.search("zzzz", near: nil) { [self.place("zzzz")] }
        await search.task?.value
        #expect(search.status == .empty)
        #expect(search.results.isEmpty)
        #expect(search.message == "No results. Try the street address.")
    }

    @Test("Apple's search being busy is not blamed on the connection", arguments: [
        MKError.Code.loadingThrottled, .serverFailure,
    ])
    func searchBusy(_ code: MKError.Code) async {
        let search = PlaceSearch(ask: { _, _ in throw MKError(code) }, isOnline: { true })
        search.search("lib", near: nil) { [self.place("City Library"), self.place("Gym")] }
        await search.task?.value
        #expect(search.status == .busy)
        #expect(search.results.map(\.name) == ["City Library"])
        #expect(search.message?.contains("connection") == false)
        #expect(search.message?.contains("Try again in a moment") == true)
    }

    @Test("A connection that carries nothing ends the search too")
    func searchHangs() async {
        let search = PlaceSearch(ask: { _, _ in
            try await Task.sleep(for: .seconds(60))
            return []
        }, isOnline: { false })
        search.search("lib", near: nil)
        await search.task?.value
        #expect(search.status == .unreachable)
    }
}

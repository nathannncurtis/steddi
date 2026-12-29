import CoreLocation
import Foundation
import SwiftData
import Testing
@testable import Steddi

@Suite("Delete All Data")
@MainActor
struct DataEraserTests {

    @MainActor
    private struct Fixture {
        let directory: URL
        let container: ModelContainer
        let defaults: UserDefaults
        let widgetDefaults: UserDefaults
        let vault = MemoryVault()

        var downloads: URL { directory.appending(path: "DownloadedRoutes") }

        init() throws {
            directory = FileManager.default.temporaryDirectory.appending(path: "DataEraserTests-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            container = try ModelContainer(
                for: ModelStoreLocator.schema,
                configurations: [ModelConfiguration(url: directory.appending(path: "Test.store"))]
            )
            defaults = try #require(UserDefaults(suiteName: "eraser.\(UUID().uuidString)"))
            widgetDefaults = try #require(UserDefaults(suiteName: "eraser.widget.\(UUID().uuidString)"))
        }

        func eraser(files: [URL] = []) -> DataEraser {
            DataEraser(
                context: container.mainContext, folders: [downloads], files: files,
                defaults: defaults, widgetDefaults: widgetDefaults,
                emergencyContact: EmergencyContactStore(vault: vault, defaults: defaults), clearLiveState: {}
            )
        }
    }

    /// One of every model, linked the way the app links them.
    private func seed(_ context: ModelContext) throws -> Commute {
        let home = PinnedLocation(name: "Home", latitude: 40.0, longitude: -100.0)
        let office = PinnedLocation(name: "Office", latitude: 40.2, longitude: -100.0)
        let commute = Commute(name: "Work", origin: home, destination: office)
        context.insert(commute)
        let route = Route(rank: 0, encodedPolyline: "abc")
        context.insert(route)
        commute.routes = [route]
        context.insert(CommuteTrip(commute: commute, direction: .originToDestination))
        let drive = DriveRecord()
        context.insert(drive)
        drive.associatedCommute = commute
        context.insert(NoGoZone(latitude: 40.1, longitude: -100.0))
        context.insert(Report(type: "crash", latitude: 40.1, longitude: -100.0))
        context.insert(RoadCondition(
            kind: .pothole, coordinate: CLLocationCoordinate2D(latitude: 40.1, longitude: -100.0), route: route
        ))
        context.insert(CameraReport(
            kind: .speedCamera, coordinate: CLLocationCoordinate2D(latitude: 40.1, longitude: -100.0)
        ))
        context.insert(CommuteAnalyticsAggregate(weekStart: Date()))
        let trip = Trip(name: "Errands")
        context.insert(trip)
        let stop = TripStop(order: 0, name: "Library", latitude: 40.1, longitude: -100.0)
        context.insert(stop)
        stop.trip = trip
        try context.save()
        return commute
    }

    private func rows<Model: PersistentModel>(_ type: Model.Type, in context: ModelContext) throws -> Int {
        try context.fetchCount(FetchDescriptor<Model>())
    }

    @Test("Every saved row is gone when a fresh context looks")
    func deletesEveryModel() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        _ = try seed(fixture.container.mainContext)
        let before = ModelContext(fixture.container)
        for type in SteddiSchema.models {
            let count = try rows(type, in: before)
            #expect(count == 1 || (type == PinnedLocation.self && count == 2), "\(type) isn't seeded")
        }

        let failures = await fixture.eraser().eraseAll()

        #expect(failures.isEmpty)
        let after = ModelContext(fixture.container)
        for type in SteddiSchema.models {
            let count = try rows(type, in: after)
            #expect(count == 0, "\(type) is still stored")
        }
    }

    @Test("An emergency contact that can't be deleted is reported")
    func reportsContactLeftBehind() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        fixture.vault.value = "555-010-0199"
        fixture.vault.refusesChanges = true
        let failures = await fixture.eraser().eraseAll()
        #expect(failures == [.emergencyContact])
    }

    @Test("Downloads, the emergency contact and learned numbers go; settings stay")
    func deletesWhatIsOutsideTheStore() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let commute = try seed(fixture.container.mainContext)
        try FileManager.default.createDirectory(at: fixture.downloads, withIntermediateDirectories: true)
        try Data("route".utf8).write(to: fixture.downloads.appending(path: "a.json"))
        let oldStore = fixture.directory.appending(path: "old.store")
        try Data("old".utf8).write(to: oldStore)

        let personal = [
            CommuteNotificationCenter.cooldownKey(commuteId: commute.id),
            CommuteETABaseline.key(commuteId: commute.id, direction: .originToDestination),
            PendingRouteSaveStore.key
        ]
        personal.forEach { fixture.defaults.set("value", forKey: $0) }
        fixture.vault.value = "555-010-0199"
        fixture.defaults.set("kilometers", forKey: "steddi.units")
        fixture.widgetDefaults.set("Work", forKey: NavigationStateManager.kCommuteName)

        let failures = await fixture.eraser(files: [oldStore]).eraseAll()

        #expect(failures.isEmpty)
        let left = try FileManager.default.contentsOfDirectory(atPath: fixture.downloads.path)
        #expect(left.isEmpty)
        #expect(fixture.vault.value == nil)
        #expect(!FileManager.default.fileExists(atPath: oldStore.path))
        for key in personal { #expect(fixture.defaults.object(forKey: key) == nil, "\(key) is still stored") }
        #expect(fixture.widgetDefaults.object(forKey: NavigationStateManager.kCommuteName) == nil)
        #expect(fixture.defaults.string(forKey: "steddi.units") == "kilometers")
    }

    @Test("The recording and the route of a drive the app was killed in are on the list to delete")
    func coversTheUnfinishedDrive() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let support = URL.applicationSupportDirectory
        let paths = Set(DataEraser.live(context: fixture.container.mainContext).folders.map(\.path))
        #expect(paths.contains(support.appending(path: "ActiveDrive").path))
        #expect(paths.contains(support.appending(path: "DriveTraces").path))
    }
}

@Suite("Commute editing")
@MainActor
struct CommuteEditingTests {

    private func commute(in context: ModelContext) throws -> Commute {
        let commute = Commute(
            name: "Work",
            origin: PinnedLocation(name: "Home", latitude: 40.0, longitude: -100.0),
            destination: PinnedLocation(name: "Office", latitude: 40.2, longitude: -100.0)
        )
        context.insert(commute)
        let routes = [
            Route(rank: 0, encodedPolyline: "a", name: "Out 1", direction: .originToDestination),
            Route(rank: 1, encodedPolyline: "b", name: "Out 2", direction: .originToDestination),
            Route(rank: 0, encodedPolyline: "c", name: "Back 1", direction: .destinationToOrigin),
            Route(rank: 1, encodedPolyline: "d", name: "Back 2", direction: .destinationToOrigin)
        ]
        routes.forEach { context.insert($0) }
        commute.routes = routes
        try context.save()
        return commute
    }

    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(
            for: ModelStoreLocator.schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
    }

    private func names(_ commute: Commute, _ direction: CommuteDirection) -> [String?] {
        commute.orderedRoutes(for: direction).map(\.name)
    }

    @Test("Reordering the drive home leaves the drive to work alone")
    func reorderOneDirection() throws {
        let container = try makeContainer()
        let work = try commute(in: container.mainContext)
        CommuteEditing.moveRoutes(in: work, direction: .destinationToOrigin, from: IndexSet(integer: 1), to: 0)
        #expect(names(work, .destinationToOrigin) == ["Back 2", "Back 1"])
        #expect(names(work, .originToDestination) == ["Out 1", "Out 2"])
    }

    @Test("Deleting the preferred route promotes the next one in that direction")
    func deletePromotes() throws {
        let container = try makeContainer()
        let work = try commute(in: container.mainContext)
        CommuteEditing.deleteRoutes(
            in: work, direction: .originToDestination, at: IndexSet(integer: 0), context: container.mainContext
        )
        try container.mainContext.save()
        #expect(names(work, .originToDestination) == ["Out 2"])
        #expect(work.preferredRoute(for: .originToDestination)?.rank == 0)
        #expect(names(work, .destinationToOrigin) == ["Back 1", "Back 2"])
    }

    @Test("A new job across town flags the saved routes; a corrected pin does not")
    func movedPlace() throws {
        let container = try makeContainer()
        let work = try commute(in: container.mainContext)
        let newJob = PinnedLocation(name: "New Office", latitude: 40.4, longitude: -100.0)
        let samePlace = PinnedLocation(name: "Office Garage", latitude: 40.2005, longitude: -100.0)
        #expect(CommuteEditing.routesLeftBehind(by: newJob, replacing: work.destination, in: work).count == 4)
        #expect(CommuteEditing.routesLeftBehind(by: samePlace, replacing: work.destination, in: work).isEmpty)
    }

    @Test("Schedule days round-trip, and no days stays no days")
    func days() {
        #expect(CommuteEditing.stored([6, 2, 3]) == "2,3,6")
        #expect(CommuteEditing.days(from: "2,3,6") == [2, 3, 6])
        #expect(CommuteEditing.stored([]) == "")
        #expect(CommuteEditing.days(from: nil).isEmpty)
    }
}

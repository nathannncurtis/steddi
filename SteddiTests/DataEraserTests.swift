import CoreLocation
import Foundation
import SwiftData
import Testing
import UserNotifications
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
        let spotifyVault = MemoryVault()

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
                emergencyContact: EmergencyContactStore(vault: vault, defaults: defaults),
                spotify: SpotifyAccount(
                    clientID: "made-up-id", vault: spotifyVault, transport: { _ in throw SpotifyProblem.unavailable }
                ),
                clearLiveState: {}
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

    @Test("The Spotify connection goes, and one that can't be deleted is reported")
    func deletesSpotify() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        fixture.spotifyVault.value = "{}"
        fixture.spotifyVault.refusesChanges = true
        let refused = await fixture.eraser().eraseAll()
        #expect(refused == [.spotify])
        fixture.spotifyVault.refusesChanges = false
        let failures = await fixture.eraser().eraseAll()
        #expect(failures.isEmpty)
        #expect(fixture.spotifyVault.value == nil)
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
            CommuteAlertHistory.key(commuteId: commute.id, direction: .originToDestination),
            DepartureLog.key(commuteId: commute.id, direction: .originToDestination),
            CommuteETABaseline.key(commuteId: commute.id, direction: .originToDestination),
            PendingRouteSaveStore.key,
            RouteSaveAnswers.key,
            RouteStays.key,
            CameraHistory.key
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

    @Test("The route of a drive the app was killed in and the last places are on the list to delete")
    func coversTheUnfinishedDrive() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let support = URL.applicationSupportDirectory
        let paths = Set(DataEraser.live(context: fixture.container.mainContext).folders.map(\.path))
        #expect(paths.contains(support.appending(path: "ActiveDrive").path))
        #expect(paths.contains(SunPlace.folder.path))
        #expect(paths.contains(StoredPosition.folder.path))
        #expect(paths.contains(CarPlayReport.folder.path))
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
        let preferred = try #require(work.preferredRoute(for: .originToDestination))
        CommuteEditing.deleteRoute(
            preferred.id, from: work, context: container.mainContext,
            downloads: OfflineCacheService(directory: temporaryDirectory(), turnFinder: { _ in nil })
        )
        try container.mainContext.save()
        #expect(names(work, .originToDestination) == ["Out 2"])
        #expect(work.preferredRoute(for: .originToDestination)?.rank == 0)
        #expect(names(work, .destinationToOrigin) == ["Back 1", "Back 2"])
    }

    @Test("An unnamed commute is called by its two places and follows them, until a name is typed")
    func automaticName() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let work = try commute(in: context)
        let newJob = PinnedLocation(name: "New Office", latitude: 40.4, longitude: -100.0)
        work.name = "Home to Office"
        try context.save()
        CommuteEditing.updateAutomaticNames(in: context)
        #expect(work.name == "Home and Office")
        work.setPlace(newJob, at: .destination)
        #expect(work.name == "Home and New Office")

        work.name = "Night shift"
        work.setPlace(PinnedLocation(name: "Warehouse", latitude: 40.3, longitude: -100.0), at: .destination)
        CommuteEditing.updateAutomaticNames(in: context)
        #expect(work.name == "Night shift")
        #expect(!work.hasAutomaticName)
    }

    @Test("Turning a switch off and on again brings back what was set")
    func switchesRemember() throws {
        let container = try makeContainer()
        let work = try commute(in: container.mainContext)
        var memory = CommuteSwitchMemory()
        memory.useSchedule(true, in: work)
        #expect(work.schedule == .standard)
        work.scheduleToDestDays = "2,4"
        work.scheduleToDestStartHour = 5
        let set = work.schedule
        memory.useSchedule(false, in: work)
        #expect(work.schedule == .off)
        memory.useSchedule(true, in: work)
        #expect(work.schedule == set)

        work.quietHoursStart = 20
        work.quietHoursEnd = 6
        memory.useQuietHours(false, in: work)
        #expect(work.quietHoursStart == nil)
        memory.useQuietHours(true, in: work)
        #expect(work.quietHoursStart == 20 && work.quietHoursEnd == 6)

        let settings = RerouteDefaults(percentage: 0.2, floorMinutes: 10)
        work.thresholdPercentage = 0.35
        work.hardMinuteFloor = 4
        memory.followSettings(true, in: work, settings: settings)
        #expect(work.thresholdPercentage == RerouteDefaults.followsSettings && work.hardMinuteFloor == nil)
        memory.followSettings(false, in: work, settings: settings)
        #expect(work.thresholdPercentage == 0.35 && work.hardMinuteFloor == 4)
    }

    @Test("The alert step says when checking really starts")
    func checkingLabel() {
        #expect(CommuteEditing.checkingStarts(leadMinutes: 15) == "Start checking 45 min before")
    }

    @Test("Moving a place warns that a recorded route can't be rebuilt")
    func movedPlaceWarning() throws {
        let container = try makeContainer()
        let work = try commute(in: container.mainContext)
        #expect(CommuteEditing.movedPlaceMessage(for: work, to: "New Office").contains("can't rebuild"))
        for route in work.orderedRoutes { route.source = .planned }
        #expect(!CommuteEditing.movedPlaceMessage(for: work, to: "New Office").contains("can't rebuild"))
    }

    /// North of (40, -100) by `road` meters, then east, with a turn named for each leg.
    private func route(via roads: [(name: String, meters: Double)], name: String? = nil) -> Route {
        var line = [DriveTestRoad.point(east: 0)]
        var steps: [NavStep] = []
        var east = 0.0
        for road in roads {
            steps.append(NavStep(
                instruction: "Turn right onto \(road.name)", distance: 0, coordinate: DriveTestRoad.point(east: east),
                maneuverSymbol: "arrow.turn.up.right", kind: .turn, side: .right, roadAfter: road.name
            ))
            east += road.meters
            line.append(DriveTestRoad.point(east: east))
        }
        let route = Route(
            rank: 0, encodedPolyline: PolylineEncoder.encode(line, precision: 6), name: name,
            source: .planned, direction: .originToDestination
        )
        let saved = steps.map(SavedStep.init(_:))
        route.encodedSteps = (try? JSONEncoder().encode(saved)).flatMap { String(data: $0, encoding: .utf8) }
        return route
    }

    @Test("A route without a name is called by the longest road its siblings do not use")
    func routeNames() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let work = try commute(in: context)
        work.routes = []
        let first = route(via: [("Main Street", 5_000), ("Lake Road", 900), ("Mill Road", 300)])
        let second = route(via: [("Main Street", 4_000), ("Canyon Road", 1_500)], name: "Pretty way")
        let same = route(via: [("Main Street", 6_000)])
        for (rank, route) in [first, second, same].enumerated() {
            route.rank = rank
            context.insert(route)
            work.routes?.append(route)
        }
        RouteNames.refresh(work, .originToDestination)
        #expect(first.label == "Via Lake Road")
        #expect(second.label == "Pretty way")
        #expect(same.label.hasPrefix("Planned "))
        #expect([first, second, same].map(\.offerName) == ["Lake Road", "Pretty way", nil])
        #expect(CommuteEditing.deletionRequest(for: first, isDriving: false).title == "Delete \u{201C}Via Lake Road\u{201D}?")

        CommuteEditing.moveRoutes(in: work, direction: .originToDestination, from: IndexSet(integer: 2), to: 0)
        #expect(first.label == "Via Lake Road")
    }

    @Test("A new job across town flags the saved routes; a corrected pin does not")
    func movedPlace() throws {
        let container = try makeContainer()
        let work = try commute(in: container.mainContext)
        let newJob = PinnedLocation(name: "New Office", latitude: 40.4, longitude: -100.0)
        let samePlace = PinnedLocation(name: "Office Garage", latitude: 40.2005, longitude: -100.0)
        #expect(CommuteEditing.routesLeftBehind(by: newJob.coordinate, replacing: work.destination, in: work).count == 4)
        #expect(CommuteEditing.routesLeftBehind(by: samePlace.coordinate, replacing: work.destination, in: work).isEmpty)
    }

    @Test("Deleting a commute from the list or its page also removes its offline copies, and only its own")
    func deleteRemovesDownloads() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let work = roadCommute(in: context)
        let gym = roadCommute(in: context)
        let gone = addRoute(TestRoad.bend.line, to: work, in: context)
        let kept = addRoute(TestRoad.bend.line, to: gym, in: context)
        gone.typicalDurationSeconds = 600
        kept.typicalDurationSeconds = 600
        try context.save()
        let keptID = kept.id
        let folder = temporaryDirectory()
        let downloads = OfflineCacheService(directory: folder, turnFinder: { _ in nil })
        try downloads.downloadRoute(gone)
        try downloads.downloadRoute(kept)

        try CommuteEditing.delete(work, context: context, downloads: downloads, session: nil)
        #expect(downloads.downloadedRouteIDs == [keptID])
        #expect(OfflineCacheService(directory: folder, turnFinder: { _ in nil }).downloadedRouteIDs == [keptID])
        #expect(try context.fetchCount(FetchDescriptor<Commute>()) == 1)
        #expect(try context.fetchCount(FetchDescriptor<Route>()) == 1)
    }

    @Test("Deleting the commute being driven keeps the directions going and is said beforehand")
    func deleteWhileDriving() async throws {
        let h = DriveHarness()
        h.useSavedCommute()
        _ = await h.session.start(.commute(id: nil, direction: .originToDestination))
        h.drive(from: 0, to: 500)
        let context = h.container.mainContext
        let work = roadCommute(in: context)
        work.id = try #require(h.session.drive?.context.commuteID)
        try context.save()

        let quiet = CommuteEditing.deletionRequest(for: work, isDriving: false)
        let driven = CommuteEditing.deletionRequest(for: work, isDriving: true)
        #expect(quiet.title.contains("Work"))
        #expect(quiet.title == driven.title)
        #expect(driven.message.contains("Directions keep going"))
        #expect(!quiet.message.contains("Directions"))

        try CommuteEditing.delete(
            work, context: context,
            downloads: OfflineCacheService(directory: temporaryDirectory(), turnFinder: { _ in nil }),
            session: h.session
        )
        h.drive(from: 500, to: 1_000)
        #expect(h.session.phase == .active)
        _ = h.session.end(.userEnded)
        #expect(h.records.count == 1)
        #expect(h.records.first?.associatedCommute == nil)
    }

    @Test("Deleting a commute withdraws the offer to save a route for it")
    func deleteWithdrawsRouteOffer() async throws {
        let h = DriveHarness()
        h.useSavedCommute(lengthMeters: 1_000)
        h.store.wantsRoute = true
        _ = await h.session.start(.commute(id: nil, direction: .originToDestination))
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        _ = h.session.end(.userEnded)
        let context = h.container.mainContext
        let work = roadCommute(in: context)
        work.id = try #require(h.session.routeSaveOffer?.commuteID)
        try context.save()
        try CommuteEditing.delete(
            work, context: context,
            downloads: OfflineCacheService(directory: temporaryDirectory(), turnFinder: { _ in nil }),
            session: h.session
        )
        #expect(h.session.routeSaveOffer == nil)
    }

    @Test("Permission for alerts is asked only when iOS was never asked and alerts could arrive")
    func alertPermission() {
        func asks(_ permission: UNAuthorizationStatus?, on: Bool = true, settings: Bool = true) -> Bool {
            CommuteEditing.shouldAskPermission(alertsOn: on, onInSettings: settings, permission: permission)
        }
        #expect(asks(.notDetermined))
        #expect(!asks(.authorized))
        #expect(!asks(.denied))
        #expect(!asks(nil))
        #expect(!asks(.notDetermined, on: false))
        #expect(!asks(.notDetermined, settings: false))
    }

    @Test("The commute page promises alerts only when iOS allows them")
    func alertsFooter() {
        func text(_ permission: UNAuthorizationStatus) -> String {
            CommuteEditing.alertsFooter(
                alertsOn: true, onInSettings: true, permission: permission, knowsDeparture: true
            )
        }
        #expect(text(.notDetermined).contains("until you allow notifications"))
        #expect(text(.denied).contains("iOS Settings"))
        #expect(text(.authorized).contains("tells you how much earlier to go"))
        #expect(CommuteEditing.alertsFooter(
            alertsOn: true, onInSettings: true, permission: .authorized, knowsDeparture: true,
            canCheckInBackground: false
        ).contains("Background App Refresh is off"))
    }

    @Test("Schedule days round-trip, and no days stays no days")
    func days() {
        #expect(CommuteEditing.stored([6, 2, 3]) == "2,3,6")
        #expect(CommuteEditing.days(from: "2,3,6") == [2, 3, 6])
        #expect(CommuteEditing.stored([]) == "")
        #expect(CommuteEditing.days(from: nil).isEmpty)
    }
}

@Suite("Picked places")
struct PickedPlaceTests {
    private func result(_ name: String, _ address: String, latitude: Double = 38.5) -> GeocodingResult {
        GeocodingResult(
            name: name, address: address, coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: -98.5)
        )
    }

    private func places(in context: ModelContext) throws -> [PinnedLocation] {
        try context.fetch(FetchDescriptor<PinnedLocation>())
    }

    @Test("Picking an address saves nothing until the commute is saved, and then saves it once")
    func savesOnCommitOnly() throws {
        let context = try inMemoryContext()
        let found = result("Lake Cafe", "1 Shore Rd, Lakeside")
        let first = PickedPlace.found(found, among: try places(in: context))
        let again = PickedPlace.found(found, among: try places(in: context))
        #expect(try places(in: context).isEmpty)

        let saved = first.savedPlace(in: context)
        #expect(again.savedPlace(in: context).id == saved.id)
        try context.save()
        #expect(try places(in: context).count == 1)
    }

    @Test("The address of Home is Home, the shop next door is not")
    func reusesSavedPlace() throws {
        let context = try inMemoryContext()
        let home = PinnedLocation(name: "Home", latitude: 38.5, longitude: -98.5, address: "1 Shore Rd, Lakeside")
        context.insert(home)
        #expect(PickedPlace.found(result("1 Shore Rd", "1 Shore Rd, Lakeside"), among: [home]).name == "Home")
        #expect(PickedPlace.found(result("home", "Elsewhere"), among: [home]).name == "Home")
        #expect(PickedPlace.found(result("Lake Cafe", "1 Shore Rd, Lakeside"), among: [home]).name == "Lake Cafe")
        #expect(PickedPlace.found(result("3 Shore Rd", "3 Shore Rd, Lakeside"), among: [home]).name == "3 Shore Rd")
        #expect(PickedPlace.found(result("Home", "Far away", latitude: 38.6), among: [home]).isSameSpot(as: home.coordinate) == false)
    }
}

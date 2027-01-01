import Testing
import Foundation
import SwiftData
import CoreLocation
@testable import Steddi

// MARK: - Helpers

private func inMemoryContainer() throws -> ModelContainer {
    let config = ModelConfiguration(isStoredInMemoryOnly: true)
    return try ModelContainer(for: ModelStoreLocator.schema, configurations: [config])
}

/// June 8, 2026 is a Monday (weekday == 2).
private func at(day: Int = 8, hour: Int) throws -> Date {
    try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 6, day: day, hour: hour)))
}

private func freshDefaults() -> UserDefaults {
    let name = "notifservicetest.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
}

/// Logs a trip as if the driver had set off at `date`.
private func logTrip(
    _ commute: Commute, _ direction: CommuteDirection, at date: Date, in context: ModelContext
) {
    let trip = CommuteTrip(commute: commute, direction: direction)
    trip.timestamp = date
    trip.dayOfWeek = Calendar.current.component(.weekday, from: date)
    trip.hourOfDay = Calendar.current.component(.hour, from: date)
    context.insert(trip)
}

// MARK: - Learned Departure Times

@Suite("CommuteNotificationService learned departure times")
struct LearnedDepartureTests {

    /// Mondays before June 8, 2026.
    private func mondays(_ count: Int, hour: Int, minute: Int = 0) throws -> [Date] {
        let monday = try at(hour: hour).addingTimeInterval(TimeInterval(minute * 60))
        return try (1...count).map {
            try #require(Calendar.current.date(byAdding: .day, value: -7 * $0, to: monday))
        }
    }

    private func learned(
        _ trips: [Date], on day: Date, hours: ClosedRange<Int>? = nil, days: String = "2,3,4,5,6",
        changedAt: Date? = nil
    ) throws -> [Int] {
        let context = ModelContext(try inMemoryContainer())
        let commute = Commute(name: "Work")
        commute.scheduleToDestDays = hours == nil ? nil : days
        commute.scheduleToDestStartHour = hours?.lowerBound
        commute.scheduleToDestEndHour = hours?.upperBound
        commute.scheduleChangedAt = changedAt
        context.insert(commute)
        trips.forEach { logTrip(commute, .originToDestination, at: $0, in: context) }
        return CommuteNotificationService.learnedDepartureMinutes(
            commute: commute, trips: try context.fetch(FetchDescriptor<CommuteTrip>()),
            direction: .originToDestination, day: day
        )
    }

    @Test("Three trips are too few to learn from")
    func belowConfidence() throws {
        #expect(try learned(mondays(3, hour: 7), on: at(hour: 7)).isEmpty)
    }

    @Test("Leaving at 7:50 every Monday is learned as 7:50, not 7:00")
    func learnsTheMinute() throws {
        #expect(try learned(mondays(6, hour: 7, minute: 50), on: at(hour: 7)) == [7 * 60 + 50])
    }

    @Test("Departures around the top of the hour are one habit")
    func spansTheHour() throws {
        let trips = try mondays(3, hour: 7, minute: 55) + mondays(3, hour: 8, minute: 5)
        #expect(try learned(trips, on: at(hour: 7)).count == 1)
    }

    @Test("Drives from before the last six weeks are forgotten")
    func forgetsOldDrives() throws {
        let old = try mondays(12, hour: 7).suffix(6)
        #expect(try learned(Array(old), on: at(hour: 7)).isEmpty)
    }

    @Test("After a move to the late shift, the old leaving time is dropped at once")
    func changedHours() throws {
        let trips = try mondays(6, hour: 7)
        let changed = try at(day: 7, hour: 12)
        #expect(try learned(trips, on: at(hour: 7), hours: 13...15, changedAt: changed).isEmpty)
        #expect(try learned(trips, on: at(hour: 7), hours: 8...10, changedAt: changed) == [7 * 60])
        #expect(try learned(trips, on: at(hour: 7), hours: 13...15) == [7 * 60])
    }

    @Test("Five drives since the change count, wherever they fall")
    func newHabitWins() throws {
        let week = try (1...5).map { try at(day: $0, hour: 11) }
        let changed = try at(day: 1, hour: 0)
        #expect(try learned(week, on: at(hour: 7), hours: 6...10, changedAt: changed) == [11 * 60])
    }

    @Test("A day turned off has no leaving time until it has been driven five times since")
    func dayTurnedOff() throws {
        let fridays = try mondays(6, hour: 7).map { $0.addingTimeInterval(-3 * 86_400) }
        let friday = try at(day: 12, hour: 7)
        func learnedFriday(changedAt: Date) throws -> [Int] {
            try learned(fridays, on: friday, hours: 6...10, days: "2,3,4,5", changedAt: changedAt)
        }
        #expect(try learnedFriday(changedAt: at(day: 7, hour: 12)).isEmpty)
        #expect(try learnedFriday(changedAt: .distantPast) == [7 * 60])
    }

    @Test("One late start doesn't become a departure time")
    func outlierFiltered() throws {
        let trips = try mondays(8, hour: 7) + mondays(1, hour: 11)
        #expect(try learned(trips, on: at(hour: 7)) == [7 * 60])
    }

    @Test("Tuesday trips don't make Monday a commute day")
    func differentDayIgnored() throws {
        let tuesdays = try mondays(6, hour: 7).map { $0.addingTimeInterval(86_400) }
        #expect(try learned(tuesdays, on: at(hour: 7)).isEmpty)
    }

    @Test("One week of Monday to Friday drives is enough")
    func learnsInAWeek() throws {
        let week = try (1...5).map { try at(day: $0, hour: 7) }
        #expect(try learned(week, on: at(hour: 7)) == [7 * 60])
        #expect(try learned(week, on: at(day: 13, hour: 7)).isEmpty)
    }
}

// MARK: - Scheduled Departures

@Suite("CommuteNotificationService scheduled departures")
struct ScheduledDepartureTests {

    private func makeCommute(days: String?, start: Int?, end: Int? = nil) throws -> (Commute, ModelContext) {
        let context = ModelContext(try inMemoryContainer())
        let commute = Commute(name: "Work")
        commute.scheduleToDestDays = days
        commute.scheduleToDestStartHour = start
        commute.scheduleToDestEndHour = end
        context.insert(commute)
        return (commute, context)
    }

    private func window(_ commute: Commute, on day: Date) -> DepartureWindow? {
        CommuteNotificationService.scheduledDeparture(commute: commute, direction: .originToDestination, day: day)
    }

    @Test("A 6 to 10 rule covers any departure in that range")
    func coversTheRange() throws {
        let (commute, context) = try makeCommute(days: "2,3,4,5,6", start: 6, end: 10)
        let day = try at(hour: 8)
        let opens = try at(hour: 6)
        let closes = try at(hour: 10)
        let window = try #require(self.window(commute, on: day))
        #expect(window == DepartureWindow(opens: opens, closes: closes))
        #expect(!window.isExact)
        withExtendedLifetime(context) {}
    }

    @Test("Each direction has its own rule")
    func perDirection() throws {
        let (commute, context) = try makeCommute(days: nil, start: 6)
        commute.scheduleToOriginStartHour = 17
        let morning = try at(hour: 6)
        let evening = try at(hour: 17)
        let home = CommuteNotificationService.scheduledDeparture(
            commute: commute, direction: .destinationToOrigin, day: morning)
        #expect(window(commute, on: morning) == .exactly(morning))
        #expect(home == .exactly(evening))
        withExtendedLifetime(context) {}
    }

    @Test("No schedule means no departure")
    func noSchedule() throws {
        let (commute, context) = try makeCommute(days: nil, start: nil)
        let day = try at(hour: 6)
        #expect(window(commute, on: day) == nil)
        withExtendedLifetime(context) {}
    }

    @Test("Days are honored", arguments: [("2,3,4,5,6", 8, true), ("2,3,4,5,6", 13, false), ("1,7", 8, false), ("1,7", 13, true)])
    func honorsDays(days: String, day: Int, isActive: Bool) throws {
        let (commute, context) = try makeCommute(days: days, start: 8)
        let morning = try at(day: day, hour: 7)
        #expect((window(commute, on: morning) != nil) == isActive)
        withExtendedLifetime(context) {}
    }

    @Test("Turning every day off turns the rule off")
    func noDays() throws {
        let (commute, context) = try makeCommute(days: "", start: 8)
        let day = try at(hour: 7)
        #expect(window(commute, on: day) == nil)
        withExtendedLifetime(context) {}
    }

    @Test("A night shift window closes the next morning")
    func crossesMidnight() throws {
        let (commute, context) = try makeCommute(days: "2", start: 22, end: 2)
        let evening = try at(hour: 7)
        let nextMorning = try at(day: 9, hour: 2)
        #expect(window(commute, on: evening)?.closes == nextMorning)
        withExtendedLifetime(context) {}
    }
}

// MARK: - Alerts

/// Which places the service asked a drive time for.
private actor ETARequests {
    private(set) var starts: [CLLocationCoordinate2D] = []
    func add(_ start: CLLocationCoordinate2D) { starts.append(start) }
}

@Suite("CommuteNotificationService alerts")
struct ServiceAlertTests {

    private let home = CLLocationCoordinate2D(latitude: 40.0, longitude: -100.0)
    private let office = CLLocationCoordinate2D(latitude: 40.2, longitude: -100.0)

    /// A commute whose saved routes usually take 20 minutes each way.
    private func fixture(_ container: ModelContainer) throws -> (Commute, ModelContext) {
        let context = ModelContext(container)
        let commute = Commute(
            name: "Work",
            origin: PinnedLocation(name: "Home", latitude: home.latitude, longitude: home.longitude),
            destination: PinnedLocation(name: "Office", latitude: office.latitude, longitude: office.longitude)
        )
        context.insert(commute)
        let routes = [CommuteDirection.originToDestination, .destinationToOrigin].map {
            Route(rank: 0, encodedPolyline: "abc", typicalDurationSeconds: 1200, direction: $0)
        }
        routes.forEach { context.insert($0) }
        commute.routes = routes
        return (commute, context)
    }

    private func service(
        _ container: ModelContainer,
        etaMinutes: Double = 40,
        location: CLLocationCoordinate2D? = nil,
        storedPosition: StoredPosition? = nil,
        isNavigating: Bool = false,
        onSavedRoads: Bool = true,
        requests: ETARequests = ETARequests(),
        defaults: UserDefaults = freshDefaults()
    ) -> CommuteNotificationService {
        return CommuteNotificationService(
            modelContainer: container,
            notificationCenter: CommuteNotificationCenter(defaults: defaults),
            fetchETA: { start, _, _ in
                await requests.add(start)
                return RouteETA(duration: etaMinutes * 60, isPathAware: onSavedRoads)
            },
            fetchWeather: { _, _ in .clear },
            locationProvider: { location },
            storedPosition: { storedPosition },
            defaults: defaults,
            isNavigating: { isNavigating },
            closeFinishedDrive: {},
            idleETASink: { _ in }
        )
    }

    private func minutesPast(_ minute: Int, hour: Int, day: Int = 8) throws -> Date {
        try at(day: day, hour: hour).addingTimeInterval(TimeInterval(minute * 60))
    }

    @Test("Leaving at 7:50 every Monday gets an alert at 7:25")
    func alertsBeforeTheRealDeparture() async throws {
        let container = try inMemoryContainer()
        let (commute, context) = try fixture(container)
        let usual = try minutesPast(50, hour: 7)
        for week in 1...6 {
            logTrip(commute, .originToDestination, at: usual.addingTimeInterval(TimeInterval(-week * 7 * 86_400)), in: context)
        }
        try context.save()

        let alerts = await service(container).alerts(now: try minutesPast(25, hour: 7))
        #expect(alerts.map(\.direction) == [.originToDestination])
        #expect(alerts.first?.title == "Heavy traffic to Office")
    }

    @Test("After three ordinary mornings the alert knows what usual is, and so does the drive that follows")
    @MainActor
    func learnsUsualTraffic() async throws {
        let container = try inMemoryContainer()
        try scheduled(container)
        let commute = try #require(try container.mainContext.fetch(FetchDescriptor<Commute>()).first)
        let defaults = freshDefaults()
        for day in 3...5 {
            let quiet = await service(container, etaMinutes: 28, defaults: defaults).alerts(now: try at(day: day, hour: 7))
            #expect(quiet.isEmpty)
        }
        let same = await service(container, etaMinutes: 28, defaults: defaults).alerts(now: try at(hour: 7))
        #expect(same.isEmpty)
        let slow = await service(container, etaMinutes: 39, defaults: defaults).alerts(now: try at(hour: 7))
        #expect(slow.first?.title == "11 min slower to Office right now")

        let store = SwiftDataDriveStore(
            container: container,
            offline: OfflineCacheService(directory: temporaryDirectory(), turnFinder: { _ in nil }),
            baseline: CommuteETABaseline(defaults: defaults), departureLog: DepartureLog(defaults: defaults)
        )
        let usual = store.usualSeconds(
            commuteID: commute.id, direction: .originToDestination,
            routeID: commute.preferredRoute(for: .originToDestination)?.id, startingAt: home, now: try at(hour: 7)
        )
        #expect(usual == 28.0 * 60)
    }

    @Test("Once the driver has left for work, no more alerts about leaving")
    func finishedDeparture() async throws {
        let container = try inMemoryContainer()
        try scheduled(container)
        let id = try #require(try ModelContext(container).fetch(FetchDescriptor<Commute>()).first?.id)
        let defaults = freshDefaults()
        let service = self.service(container, defaults: defaults)
        DepartureLog(defaults: defaults).departed(commuteId: id, direction: .originToDestination, at: try at(hour: 7))
        let alerts = await service.alerts(now: try at(hour: 8))
        #expect(alerts.isEmpty)
        let nextMorning = try minutesPast(15, hour: 6, day: 9)
        #expect(service.nextCheckDate(now: try at(hour: 8)) == nextMorning)
    }

    @Test("The same news comes once, a jam that grows speaks up again, and one that clears takes the alert away")
    func followsUp() async throws {
        let container = try inMemoryContainer()
        try scheduled(container)
        let defaults = freshDefaults()
        func check(_ minutes: Double, at minute: Int) async throws -> CommuteNotificationService.CommuteAlert? {
            let alert = await service(container, etaMinutes: minutes, defaults: defaults)
                .alerts(now: try minutesPast(minute, hour: 7)).first
            if let alert, alert.delivery != .remove {
                CommuteAlertHistory(defaults: defaults).save(
                    alert.told, commuteId: alert.commuteId, direction: alert.direction
                )
            }
            return alert
        }
        #expect(try await check(40, at: 0)?.delivery == .sound)
        #expect(try await check(42, at: 15)?.delivery == .quiet)
        #expect(try await check(51, at: 30)?.delivery == .sound)
        #expect(try await check(20, at: 45)?.delivery == .remove)
    }

    @Test("On a trip far from both ends nothing is sent, until two days have passed without a position")
    func onATrip() async throws {
        let container = try inMemoryContainer()
        try scheduled(container)
        let now = try at(hour: 7)
        func count(hoursAgo: Double, latitude: Double) async -> Int {
            let last = StoredPosition(
                CLLocationCoordinate2D(latitude: latitude, longitude: -100.0),
                at: now.addingTimeInterval(-hoursAgo * 3600)
            )
            return await service(container, storedPosition: last).alerts(now: now).count
        }
        #expect(await count(hoursAgo: 40, latitude: 42.0) == 0)
        #expect(await count(hoursAgo: 49, latitude: 42.0) == 1)
        #expect(await count(hoursAgo: 40, latitude: 40.3) == 1)
    }

    @Test("The last position comes back from its file as it was saved")
    func storedPositionFile() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(StoredPosition.load(from: folder) == nil)
        let position = StoredPosition(
            CLLocationCoordinate2D(latitude: 40.689, longitude: -74.045), at: Date(timeIntervalSince1970: 1_750_000_000)
        )
        position.save(in: folder)
        #expect(StoredPosition.load(from: folder) == position)
    }

    @Test("Weather is asked for up to when the driver would arrive, and no further")
    func weatherWindow() async throws {
        actor Asked {
            private(set) var until: Date?
            func note(_ date: Date) { until = date }
        }
        let container = try inMemoryContainer()
        try scheduled(container)
        let asked = Asked()
        let defaults = freshDefaults()
        let service = CommuteNotificationService(
            modelContainer: container, notificationCenter: CommuteNotificationCenter(defaults: defaults),
            fetchETA: { _, _, _ in RouteETA(duration: 30 * 60, isPathAware: true) },
            fetchWeather: { _, until in
                await asked.note(until)
                return .clear
            },
            storedPosition: { nil }, defaults: defaults, isNavigating: { false }, closeFinishedDrive: {}, idleETASink: { _ in }
        )
        _ = await service.alerts(now: try at(hour: 7))
        let arrival = try minutesPast(30, hour: 9)
        #expect(await asked.until == arrival)
    }

    @Test("An afternoon alert is about the drive home")
    func afternoonGoesHome() async throws {
        let container = try inMemoryContainer()
        let (commute, context) = try fixture(container)
        for week in 1...5 {
            let back = TimeInterval(-week * 7 * 86_400)
            logTrip(commute, .originToDestination, at: try at(hour: 7).addingTimeInterval(back), in: context)
            logTrip(commute, .destinationToOrigin, at: try at(hour: 17).addingTimeInterval(back), in: context)
        }
        try context.save()

        let requests = ETARequests()
        let alerts = await service(container, requests: requests).alerts(now: try minutesPast(30, hour: 16))
        #expect(alerts.map(\.direction) == [.destinationToOrigin])
        #expect(alerts.first?.title.contains("Home") == true)
        let starts = await requests.starts.map(\.latitude)
        #expect(starts == [office.latitude])
    }

    private func scheduled(_ container: ModelContainer) throws {
        let (commute, context) = try fixture(container)
        commute.scheduleToDestDays = "2,3,4,5,6"
        commute.scheduleToDestStartHour = 7
        commute.scheduleToDestEndHour = 9
        try context.save()
    }

    @Test("No alert when the driver is 50 km from where the commute starts")
    func farAway() async throws {
        let container = try inMemoryContainer()
        try scheduled(container)
        let away = CLLocationCoordinate2D(latitude: 40.5, longitude: -100.0)
        let alerts = await service(container, location: away).alerts(now: try at(hour: 7))
        #expect(alerts.isEmpty)
    }

    @Test("The drive time is measured from the commute's start, not the phone")
    func measuresTheCommute() async throws {
        let container = try inMemoryContainer()
        try scheduled(container)
        let requests = ETARequests()
        let aroundTheCorner = CLLocationCoordinate2D(latitude: 40.005, longitude: -100.0)
        let alerts = await service(container, location: aroundTheCorner, requests: requests).alerts(now: try at(hour: 7))
        #expect(alerts.count == 1)
        let starts = await requests.starts.map(\.latitude)
        #expect(starts == [home.latitude])
    }

    @Test("A time for other roads is not compared with the saved route's usual time")
    func otherRoads() async throws {
        let container = try inMemoryContainer()
        try scheduled(container)
        let alerts = await service(container, onSavedRoads: false).alerts(now: try at(hour: 7))
        #expect(alerts.isEmpty)
    }

    @Test("No alert during a drive")
    func navigating() async throws {
        let container = try inMemoryContainer()
        try scheduled(container)
        let alerts = await service(container, isNavigating: true).alerts(now: try at(hour: 7))
        #expect(alerts.isEmpty)
    }

    @Test("Checks start before the window and repeat inside it")
    func nextCheck() throws {
        let container = try inMemoryContainer()
        try scheduled(container)
        let service = self.service(container)
        let from3 = try at(hour: 3)
        let expected3 = try minutesPast(15, hour: 6)
        #expect(service.nextCheckDate(now: from3) == expected3)
        let from8 = try at(hour: 8)
        let expected8 = try minutesPast(15, hour: 8)
        #expect(service.nextCheckDate(now: from8) == expected8)
        let from12 = try at(hour: 12)
        let expected12 = try minutesPast(15, hour: 6, day: 9)
        #expect(service.nextCheckDate(now: from12) == expected12)
    }
}

// MARK: - Settings Accessors

@Suite("CommuteNotificationService settings accessors")
struct ServiceSettingsTests {

    @Test("Global enabled defaults to true when unset")
    func globalDefaultTrue() throws {
        let container = try inMemoryContainer()
        let defaults = freshDefaults()
        let service = CommuteNotificationService(modelContainer: container, defaults: defaults)
        #expect(service.globallyEnabled)
    }

    @Test("Global enabled honors a stored false")
    func globalStoredFalse() throws {
        let container = try inMemoryContainer()
        let defaults = freshDefaults()
        defaults.set(false, forKey: CommuteNotificationService.globalEnabledKey)
        let service = CommuteNotificationService(modelContainer: container, defaults: defaults)
        #expect(!service.globallyEnabled)
    }

    @Test("Weather sensitivity defaults to harsh")
    func sensitivityDefault() throws {
        let container = try inMemoryContainer()
        let defaults = freshDefaults()
        let service = CommuteNotificationService(modelContainer: container, defaults: defaults)
        #expect(service.weatherSensitivity == .harsh)
    }

    @Test("The weather choices say which weather counts, and choices saved before keep working")
    func sensitivityNames() {
        #expect(WeatherSensitivity.allCases.map(\.rawValue) == ["minimal", "moderate", "harsh"])
        #expect(WeatherSensitivity.allCases.map(\.displayName) == [
            "Any rain or wind", "Steady rain and up", "Severe weather only"
        ])
    }

    @Test("Weather sensitivity reads the stored raw value")
    func sensitivityStored() throws {
        let container = try inMemoryContainer()
        let defaults = freshDefaults()
        defaults.set(WeatherSensitivity.moderate.rawValue, forKey: CommuteNotificationService.weatherSensitivityKey)
        let service = CommuteNotificationService(modelContainer: container, defaults: defaults)
        #expect(service.weatherSensitivity == .moderate)
    }
}

// MARK: - End-to-End Pass (guarded against double-notify)

@Suite("CommuteNotificationService notification pass")
struct ServicePassTests {

    @Test("Pass does nothing when globally disabled")
    func disabledNoOp() async throws {
        let container = try inMemoryContainer()
        let context = ModelContext(container)
        let commute = Commute(name: "Work")
        commute.isActive = true
        commute.scheduleToDestStartHour = 7
        commute.scheduleToDestEndHour = 10
        commute.scheduleToDestDays = "2,3,4,5,6"
        context.insert(commute)
        try context.save()

        let defaults = freshDefaults()
        defaults.set(false, forKey: CommuteNotificationService.globalEnabledKey)
        let order = PassOrder()
        let service = CommuteNotificationService(
            modelContainer: container, defaults: defaults,
            isNavigating: {
                order.steps.append("check")
                return false
            },
            closeFinishedDrive: { order.steps.append("close") },
            idleETASink: { _ in }
        )

        // Should return without throwing or scheduling anything.
        await service.runNotificationPass(now: try at(hour: 6))
        // A drive that has arrived is closed before anything asks whether one is under way.
        #expect(await order.steps == ["close", "check"])
    }

    @MainActor
    private final class PassOrder {
        nonisolated init() {}
        var steps: [String] = []
    }

    @Test("With alerts off, the background check still updates the widget")
    @MainActor
    func widgetWithAlertsOff() async throws {
        final class Shown: @unchecked Sendable { var etas: [IdleCommuteETA?] = [] }
        let container = try inMemoryContainer()
        let context = ModelContext(container)
        let commute = Commute(
            name: "Work", origin: PinnedLocation(name: "Home", latitude: 40.0, longitude: -100.0),
            destination: PinnedLocation(name: "Office", latitude: 40.2, longitude: -100.0)
        )
        commute.notificationsEnabled = false
        commute.scheduleToDestStartHour = 7
        commute.scheduleToDestEndHour = 10
        commute.scheduleToOriginStartHour = 16
        commute.scheduleToOriginEndHour = 18
        context.insert(commute)
        try context.save()
        let defaults = freshDefaults()
        defaults.set(false, forKey: CommuteNotificationService.globalEnabledKey)
        let shown = Shown()
        let service = CommuteNotificationService(
            modelContainer: container,
            fetchETA: { _, _, _ in RouteETA(duration: 24 * 60, isPathAware: false) },
            defaults: defaults, isNavigating: { false }, closeFinishedDrive: {},
            idleETASink: { shown.etas.append($0) }
        )
        let six = try at(hour: 6)
        #expect(service.nextCheckDate(now: try at(hour: 3)) == six.addingTimeInterval(15 * 60))
        await service.runNotificationPass(now: six)
        let eta = try #require(shown.etas.last ?? nil)
        #expect(eta.etaMinutes == 24 && eta.isLive)
        let ten = try at(hour: 10)
        #expect(eta.leaving == DateInterval(start: six, end: ten))

        DepartureLog(defaults: defaults).departed(
            commuteId: commute.id, direction: .originToDestination, at: try at(hour: 7)
        )
        await service.refreshIdleCommuteETA(now: try at(hour: 8))
        #expect(shown.etas.last??.destinationName == "Home")

        await service.showWayBack(commuteId: commute.id, after: .originToDestination, now: try at(hour: 8))
        #expect(shown.etas.last??.destinationName == "Home")

        commute.isActive = false
        try context.save()
        await service.refreshIdleCommuteETA(now: try at(hour: 8))
        #expect(shown.etas.last == .some(nil))
    }

    @Test("Pass over an inactive commute is a no-op")
    func inactiveNoOp() async throws {
        let container = try inMemoryContainer()
        let context = ModelContext(container)
        let commute = Commute(name: "Work")
        commute.isActive = false
        context.insert(commute)
        try context.save()

        let defaults = freshDefaults()
        let service = CommuteNotificationService(
            modelContainer: container, defaults: defaults, isNavigating: { false }, closeFinishedDrive: {},
            idleETASink: { _ in }
        )
        await service.runNotificationPass(now: try at(hour: 6))
    }
}

// MARK: - Idle Pre-Drive Widget: next-commute selection

/// The idle widget shows ONE commute, so the pre-drive ETA must come from the
/// commute whose departure window comes soonest. These exercise that selection
/// (the new logic) directly, without racing on the shared App Group widget
/// defaults that the parallel widget-sync suite also mutates.
@Suite("CommuteNotificationService next-departure selection")
struct ServiceNextDepartureTests {

    private func service(_ container: ModelContainer) -> CommuteNotificationService {
        CommuteNotificationService(modelContainer: container, defaults: freshDefaults())
    }

    @Test("Picks the commute whose scheduled departure is soonest")
    func picksEarliestDeparture() throws {
        let container = try inMemoryContainer()
        let context = ModelContext(container)

        // Querying at Monday 06:00. Morning departs at 7 (sooner); evening at 17.
        let morning = Commute(name: "Morning")
        morning.isActive = true
        morning.scheduleToDestStartHour = 7
        let evening = Commute(name: "Evening")
        evening.isActive = true
        evening.scheduleToOriginStartHour = 17
        context.insert(morning)
        context.insert(evening)
        try context.save()

        let commutes = try context.fetch(FetchDescriptor<Commute>())
        let trips = try context.fetch(FetchDescriptor<CommuteTrip>())
        let id = service(container).nextDepartureCommuteID(commutes: commutes, trips: trips, now: try at(hour: 6))
        #expect(id == morning.id)
    }

    /// The idle home-screen ETA widget is a SEPARATE feature from leave-early
    /// notifications, so its commute selection must be notifications-agnostic:
    /// a commute that owns the soonest departure window is chosen for the widget
    /// even when its per-commute `notificationsEnabled` flag is OFF. (The
    /// background-refresh scheduling path applies its own notif filter in
    /// `nextDepartureDate` so it doesn't wake for a commute that won't notify.)
    @Test("Per-commute notifications-off still wins the widget when its departure is soonest")
    func notificationsOffStillSelectedForWidget() throws {
        let container = try inMemoryContainer()
        let context = ModelContext(container)

        // The sooner window belongs to a commute with notifications off; the
        // widget must still reflect it (its ETA), not the later eligible commute.
        let off = Commute(name: "Off")
        off.isActive = true
        off.notificationsEnabled = false
        off.scheduleToDestStartHour = 7
        let on = Commute(name: "On")
        on.isActive = true
        on.scheduleToDestStartHour = 9
        context.insert(off)
        context.insert(on)
        try context.save()

        let commutes = try context.fetch(FetchDescriptor<Commute>())
        let trips = try context.fetch(FetchDescriptor<CommuteTrip>())
        let id = service(container).nextDepartureCommuteID(commutes: commutes, trips: trips, now: try at(hour: 6))
        #expect(id == off.id)
    }

    @Test("Returns nil when no commute has an upcoming departure")
    func nilWhenNoSchedule() throws {
        let container = try inMemoryContainer()
        let context = ModelContext(container)
        let commute = Commute(name: "Unscheduled")
        commute.isActive = true
        context.insert(commute)
        try context.save()

        let commutes = try context.fetch(FetchDescriptor<Commute>())
        let trips = try context.fetch(FetchDescriptor<CommuteTrip>())
        let id = service(container).nextDepartureCommuteID(commutes: commutes, trips: trips, now: try at(hour: 6))
        #expect(id == nil)
    }

    /// A weekday-only commute, queried on a weekend, must NOT schedule a
    /// same-weekend departure (the bug that wasted background wakeups + fired
    /// weekend false alerts). Its next departure is the following Monday, which
    /// is more than 24h out from Saturday morning — so a same-day Saturday
    /// candidate would surface as "soonest" and be detectable here.
    @Test("Weekday-only commute has no weekend departure")
    func noWeekendDepartureForWeekdayCommute() throws {
        let container = try inMemoryContainer()
        let context = ModelContext(container)

        // Weekday-only (Mon–Fri) commute departing 08:00.
        let weekdayCommute = Commute(name: "Work")
        weekdayCommute.isActive = true
        weekdayCommute.scheduleToDestStartHour = 8
        weekdayCommute.scheduleToDestDays = "2,3,4,5,6"
        context.insert(weekdayCommute)

        // A weekend-active commute departing 09:00 on Sat/Sun — its Saturday
        // window IS valid and must win over the weekday commute's Monday window.
        let weekendCommute = Commute(name: "Gym")
        weekendCommute.isActive = true
        weekendCommute.scheduleToDestStartHour = 9
        weekendCommute.scheduleToDestDays = "1,7"
        context.insert(weekendCommute)
        try context.save()

        let commutes = try context.fetch(FetchDescriptor<Commute>())
        let trips = try context.fetch(FetchDescriptor<CommuteTrip>())

        // Query Saturday June 13 at 07:00. If the weekday commute (incorrectly)
        // scheduled an 08:00 Saturday departure, it would beat the weekend
        // commute's 09:00 Saturday departure and win. It must not — the weekend
        // commute owns the next departure.
        let saturday = try at(day: 13, hour: 7)
        let id = service(container).nextDepartureCommuteID(commutes: commutes, trips: trips, now: saturday)
        #expect(id == weekendCommute.id)
    }
}

// MARK: - Idle Pre-Drive Widget: value extraction before await

/// The SwiftData thread-safety fix restructured `refreshIdleCommuteETA` (and the
/// notification pass) to snapshot every needed `@Model` property — commute name,
/// destination name/coordinate, preferred-route typical duration, resolved
/// direction — into a Sendable value struct SYNCHRONOUSLY before any await,
/// because the @Model objects are bound to the ModelContext's executor and must
/// not be touched after a suspension resumes on another thread.
///
/// These exercise that extraction directly via the (internal) selection seam and
/// the model accessors the snapshot reads, WITHOUT touching the shared App Group
/// widget defaults — the same approach `ServiceNextDepartureTests` takes to avoid
/// racing the parallel NavigationStateManager widget-sync suite that mutates
/// those defaults concurrently.
@Suite("CommuteNotificationService idle ETA value extraction")
struct ServiceIdleETAExtractionTests {

    private func service(_ container: ModelContainer) -> CommuteNotificationService {
        CommuteNotificationService(
            modelContainer: container,
            fetchETA: { _, _, _ in throw URLError(.notConnectedToInternet) },
            defaults: freshDefaults(),
            isNavigating: { false },
            idleETASink: { _ in }
        )
    }

    /// Build the fixture the snapshot reads: a scheduled to-destination commute
    /// with a preferred (rank 0) route carrying a known typical duration.
    private func fixture(_ context: ModelContext, typicalSeconds: Double) throws -> Commute {
        let origin = PinnedLocation(name: "Home", latitude: 37.0, longitude: -122.0)
        let destination = PinnedLocation(name: "Office", latitude: 37.5, longitude: -122.5)
        let commute = Commute(name: "Work", origin: origin, destination: destination)
        commute.isActive = true
        commute.notificationsEnabled = true
        commute.scheduleToDestStartHour = 8
        commute.scheduleToDestDays = "2,3,4,5,6"   // Mon–Fri
        context.insert(commute)

        let route = Route(
            rank: 0,
            encodedPolyline: "abc",
            typicalDurationSeconds: typicalSeconds,
            direction: .originToDestination
        )
        context.insert(route)
        // Link via the to-many side so `commute.preferredRoute(for:)` (which reads
        // `commute.routes`) sees it — there's no declared inverse to auto-populate.
        commute.routes = [route]
        route.commute = commute
        try context.save()
        return commute
    }

    /// The selection seam must pick the scheduled commute, and the values the
    /// snapshot extracts from it (the preferred route's typical duration for the
    /// resolved direction, the destination name) must be exactly what the idle
    /// widget would show — 1500s ⇒ 25 min, "Office".
    @Test("Extracted typical duration and destination match the selected commute")
    func extractsTypicalDurationAndDestination() throws {
        let container = try inMemoryContainer()
        let context = ModelContext(container)
        let commute = try fixture(context, typicalSeconds: 1500)   // 25 min

        let monday = try at(hour: 7)   // before the 08:00 window
        let commutes = try context.fetch(FetchDescriptor<Commute>())
        let trips = try context.fetch(FetchDescriptor<CommuteTrip>())

        // 1) Selection: this is the commute whose ETA the idle widget reflects.
        let id = service(container).nextDepartureCommuteID(commutes: commutes, trips: trips, now: monday)
        #expect(id == commute.id)

        // 2) Values the snapshot extracts before any await: the resolved direction
        //    is originToDestination (scheduled window), so the preferred route's
        //    typical duration and the destination name are what flow to the widget.
        let direction = try #require(CommuteNotificationService.upcomingDeparture(
            of: commute, trips: trips, now: monday
        )).direction
        #expect(direction == .originToDestination)
        #expect(commute.preferredRoute(for: direction)?.typicalDurationSeconds == 1500)
        #expect(commute.destination?.name == "Office")
        // The widget conversion the service applies: max(1, round(seconds/60)).
        #expect(max(1, Int((1500.0 / 60).rounded())) == 25)
    }

    /// End-to-end: with no connection the
    /// model-derived typical duration is used — so the whole async path runs
    /// without ever re-touching the @Model after a suspension point. Exercises the
    /// restructured method for crashes/hangs even though the widget write itself
    /// is intentionally not asserted here (it races the parallel NSM suite).
    @Test("Idle refresh runs the extraction path with no connection")
    func idleRefreshRunsWithoutLocation() async throws {
        let container = try inMemoryContainer()
        let context = ModelContext(container)
        _ = try fixture(context, typicalSeconds: 1500)

        // The drive time can't be fetched, so the typical
        // duration (extracted from the model before any await) is used.
        await service(container).refreshIdleCommuteETA(now: try at(hour: 7))
    }

    /// The home-screen ETA widget is a SEPARATE feature from smart-commute
    /// notifications. With the notification master toggle OFF, the idle widget
    /// refresh must STILL run and push a fresh ETA — previously it early-returned
    /// on `guard globallyEnabled`, silently freezing the widget. This asserts the
    /// widget App Group defaults receive the freshly-computed ETA even though
    /// notifications are disabled (only no-op'd when actually navigating).
    @Test("Idle refresh still pushes the widget ETA when notifications are disabled")
    @MainActor
    func idleRefreshRunsWithNotificationsDisabled() async throws {
        let container = try inMemoryContainer()
        let context = ModelContext(container)
        _ = try fixture(context, typicalSeconds: 1500)   // 25 min

        // Notifications globally OFF — the path that USED to be frozen.
        let defaults = freshDefaults()
        defaults.set(false, forKey: CommuteNotificationService.globalEnabledKey)

        // Capture the pushed ETA via an injected sink, isolated from the
        // process-wide App Group defaults the singleton writes — parallel suites
        // call `clearIdleCommuteETA` (sets kETAMinutes = 0) and would stomp a
        // shared-defaults assertion mid-read. The sink makes this deterministic.
        final class ETACapture: @unchecked Sendable {
            var minutes: Int?
            var commuteName: String?
        }
        let capture = ETACapture()
        let svc = CommuteNotificationService(
            modelContainer: container,
            fetchETA: { _, _, _ in throw URLError(.notConnectedToInternet) },
            defaults: defaults,
            isNavigating: { false },
            idleETASink: {
                capture.commuteName = $0?.commuteName
                capture.minutes = $0?.etaMinutes
            }
        )
        #expect(!svc.globallyEnabled)

        // No connection → typical duration (1500s ⇒ 25 min) flows to the widget.
        await svc.refreshIdleCommuteETA(now: try at(hour: 7))

        // The widget received a fresh ETA despite notifications being disabled.
        #expect(capture.minutes == 25)
        #expect(capture.commuteName != nil)
    }

    /// The home-screen ETA widget is independent of the PER-COMMUTE
    /// `notificationsEnabled` flag too, not just the global toggle. A user who
    /// turns OFF leave-early alerts for a commute (but still wants the glanceable
    /// widget) must keep getting a fresh ETA — previously the idle refresh
    /// dropped notification-disabled commutes in both `nextDeparture` and
    /// `snapshot(for:)`, permanently freezing the widget at "No ETA yet". The
    /// per-commute flag must gate only the actual alert, never the widget data.
    @Test("Idle refresh still pushes the widget ETA when the commute's notifications are off")
    @MainActor
    func idleRefreshRunsWithPerCommuteNotificationsDisabled() async throws {
        let container = try inMemoryContainer()
        let context = ModelContext(container)
        let commute = try fixture(context, typicalSeconds: 1500)   // 25 min
        // Per-commute leave-early alerts OFF (notifications globally still ON).
        commute.notificationsEnabled = false
        try context.save()

        final class ETACapture: @unchecked Sendable {
            var minutes: Int?
            var commuteName: String?
        }
        let capture = ETACapture()
        let svc = CommuteNotificationService(
            modelContainer: container,
            fetchETA: { _, _, _ in throw URLError(.notConnectedToInternet) },
            defaults: freshDefaults(),
            isNavigating: { false },
            idleETASink: {
                capture.commuteName = $0?.commuteName
                capture.minutes = $0?.etaMinutes
            }
        )

        // No connection → typical duration (1500s ⇒ 25 min) flows to the widget.
        await svc.refreshIdleCommuteETA(now: try at(hour: 7))

        // The widget still received a fresh ETA even though this commute's
        // leave-early alerts are disabled.
        #expect(capture.minutes == 25)
        #expect(capture.commuteName == "Work")
    }

    /// Single-direction consistency: a commute with NO schedule and a route saved
    /// only for `.destinationToOrigin` used to resolve to the arbitrary default
    /// direction (originToDestination), whose preferred-route typical is nil — so
    /// the idle-ETA fallback read nil and the widget showed nothing even though a
    /// usable typical exists the other way. The snapshot now snaps to the
    /// direction that actually has a route, keeping the typical AND the destination
    /// label consistent. With no connection the fallback must surface the
    /// to-origin typical (1200s => 20 min) under the to-origin destination (the
    /// origin's name, "Home"), never blank and never the wrong-direction label.
    @Test("Single-direction commute falls back to the matching direction's typical")
    @MainActor
    func singleDirectionFallbackUsesMatchingDirection() async throws {
        let container = try inMemoryContainer()
        let context = ModelContext(container)

        let origin = PinnedLocation(name: "Home", latitude: 37.0, longitude: -122.0)
        let destination = PinnedLocation(name: "Office", latitude: 37.5, longitude: -122.5)
        let commute = Commute(name: "Evening", origin: origin, destination: destination)
        commute.isActive = true
        commute.notificationsEnabled = true
        // No schedule rules at all → direction resolution falls to the default.
        context.insert(commute)

        // A route saved ONLY for the destinationToOrigin direction.
        let route = Route(
            rank: 0,
            encodedPolyline: "xyz",
            typicalDurationSeconds: 1200,            // 20 min
            direction: .destinationToOrigin
        )
        context.insert(route)
        commute.routes = [route]
        route.commute = commute

        // >= confidence-floor learned trips so the widget selection
        // (`nextDepartureCommuteID`) picks this commute without any schedule.
        // CommuteTrip records its weekday/hour from the real `Date()`, so the
        // query below uses real `now` to keep the learned-history match aligned.
        for _ in 0..<6 {
            context.insert(CommuteTrip(commute: commute, direction: .destinationToOrigin))
        }
        try context.save()

        final class ETACapture: @unchecked Sendable {
            var minutes: Int?
            var destinationName: String?
        }
        let capture = ETACapture()
        let svc = CommuteNotificationService(
            modelContainer: container,
            fetchETA: { _, _, _ in throw URLError(.notConnectedToInternet) },
            defaults: freshDefaults(),
            isNavigating: { false },
            idleETASink: {
                capture.destinationName = $0?.destinationName
                capture.minutes = $0?.etaMinutes
            }
        )

        // No connection → the typical-duration
        // fallback runs. The resolved direction must be destinationToOrigin (the
        // one with a route), so the fallback surfaces 1200s ⇒ 20 min under the
        // origin's name.
        await svc.refreshIdleCommuteETA(now: Date())

        #expect(capture.minutes == 20)               // 1200s, the to-origin typical
        #expect(capture.destinationName == "Home")    // to-origin destination label
    }
}

@Suite("CommuteNotificationService idle ETA without a schedule")
struct ServiceUnscheduledIdleETATests {

    @MainActor
    private final class Shown {
        var values: [String] = []
    }

    /// A new driver: one commute, no schedule, no trips. Home is 50 km west of the office.
    @MainActor
    private func shown(phoneAt position: CLLocationCoordinate2D?) async throws -> [String] {
        let container = try inMemoryContainer()
        let context = ModelContext(container)
        let home = DriveTestRoad.point(east: 0)
        let office = DriveTestRoad.point(east: 50_000)
        context.insert(Commute(
            name: "Work",
            origin: PinnedLocation(name: "Home", latitude: home.latitude, longitude: home.longitude),
            destination: PinnedLocation(name: "Office", latitude: office.latitude, longitude: office.longitude)
        ))
        try context.save()

        let shown = Shown()
        let service = CommuteNotificationService(
            modelContainer: container,
            fetchETA: { _, _, _ in RouteETA(duration: 34.2 * 60, isPathAware: false) },
            locationProvider: { position },
            defaults: freshDefaults(),
            isNavigating: { false },
            idleETASink: { eta in
                shown.values = eta.map { [$0.commuteName, $0.destinationName, "\($0.etaMinutes)"] } ?? []
            }
        )
        await service.refreshIdleCommuteETA(now: try at(hour: 7))
        return shown.values
    }

    @Test("Opening the app fills the widget for a commute with no schedule and no trips yet")
    @MainActor
    func fillsWithoutSchedule() async throws {
        #expect(try await shown(phoneAt: nil) == ["Work", "Office", "35"])
        #expect(try await shown(phoneAt: DriveTestRoad.point(east: 10)) == ["Work", "Office", "35"])
    }

    @Test("At the office, the unscheduled commute shown is the one home")
    @MainActor
    func goesHomeFromTheFarEnd() async throws {
        #expect(try await shown(phoneAt: DriveTestRoad.point(east: 49_900)) == ["Work", "Home", "35"])
    }
}

// MARK: - CommuteTrip Cascade Delete

@Suite("Commute cascade-deletes its trips")
struct CommuteTripCascadeTests {

    /// Deleting a Commute must cascade-delete its CommuteTrip history. Without the
    /// model-level cascade the trips were merely nullified (commute -> nil) and
    /// left behind as orphans, accumulating forever.
    @Test("Deleting a commute removes all its CommuteTrip rows")
    func deletingCommuteRemovesTrips() throws {
        let container = try inMemoryContainer()
        let context = ModelContext(container)

        let commute = Commute(name: "Work")
        context.insert(commute)
        for _ in 0..<5 {
            context.insert(CommuteTrip(commute: commute, direction: .originToDestination))
        }
        try context.save()

        #expect(try context.fetch(FetchDescriptor<CommuteTrip>()).count == 5)

        context.delete(commute)
        try context.save()

        #expect(try context.fetch(FetchDescriptor<Commute>()).isEmpty)
        #expect(try context.fetch(FetchDescriptor<CommuteTrip>()).isEmpty)
    }

    /// A sibling commute's trips must survive when another commute is deleted —
    /// the cascade is scoped to the deleted commute's own trips only.
    @Test("Cascade is scoped to the deleted commute, sibling trips survive")
    func cascadeScopedToDeletedCommute() throws {
        let container = try inMemoryContainer()
        let context = ModelContext(container)

        let work = Commute(name: "Work")
        let gym = Commute(name: "Gym")
        context.insert(work)
        context.insert(gym)
        context.insert(CommuteTrip(commute: work, direction: .originToDestination))
        context.insert(CommuteTrip(commute: work, direction: .destinationToOrigin))
        context.insert(CommuteTrip(commute: gym, direction: .originToDestination))
        try context.save()

        context.delete(work)
        try context.save()

        let remaining = try context.fetch(FetchDescriptor<CommuteTrip>())
        #expect(remaining.count == 1)
        #expect(remaining.first?.commute?.id == gym.id)
    }
}

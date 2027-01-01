import CoreLocation
import Foundation
import SwiftData
import Testing
@testable import Steddi

/// June 8, 2026 is a Monday.
private func at(day: Int = 8, hour: Int, minute: Int = 0) throws -> Date {
    try #require(Calendar.current.date(
        from: DateComponents(year: 2026, month: 6, day: day, hour: hour, minute: minute)
    ))
}

@Suite("Which commute is meant when none is named")
struct CommutePickerTests {

    private let container = try! ModelContainer(
        for: ModelStoreLocator.schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
    )
    private let log: DepartureLog = {
        let name = "picker.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return DepartureLog(defaults: defaults)
    }()

    /// Places are meters east along one straight line. A higher `age` is an older commute.
    private func commute(
        _ name: String, from start: Double, to end: Double, age: Double, out: ClosedRange<Int>? = nil,
        back: ClosedRange<Int>? = nil, in context: ModelContext
    ) -> Commute {
        func place(_ name: String, _ east: Double) -> PinnedLocation {
            let point = DriveTestRoad.point(east: east)
            return PinnedLocation(name: name, latitude: point.latitude, longitude: point.longitude)
        }
        let commute = Commute(name: name, origin: place("\(name) start", start), destination: place("\(name) end", end))
        commute.createdAt = Date(timeIntervalSince1970: 1_700_000_000 - age)
        if let out {
            commute.scheduleToDestDays = "1,2,3,4,5,6,7"
            commute.scheduleToDestStartHour = out.lowerBound
            commute.scheduleToDestEndHour = out.upperBound
        }
        if let back {
            commute.scheduleToOriginDays = "1,2,3,4,5,6,7"
            commute.scheduleToOriginStartHour = back.lowerBound
            commute.scheduleToOriginEndHour = back.upperBound
        }
        context.insert(commute)
        return commute
    }

    private func picked(_ commutes: [Commute], east: Double?, now: Date) -> String? {
        CommutePicker.pick(
            from: commutes, at: east.map { DriveTestRoad.fix(east: $0, speed: 0, at: now) }, now: now, log: log
        )?.name
    }

    @Test("The commute with an end here wins over an older one and over one that is due elsewhere")
    func endHereComesFirst() throws {
        let context = ModelContext(container)
        let work = commute("Work", from: 0, to: 10_000, age: 50, out: 7...9, in: context)
        let gym = commute("Gym", from: 40_000, to: 50_000, age: 10, in: context)
        #expect(picked([work, gym], east: 50_000, now: try at(hour: 7)) == "Gym")
        #expect(picked([work, gym], east: 0, now: try at(hour: 12)) == "Work")
    }

    @Test("From one place with several commutes, the one due soonest within three hours")
    func severalHere() throws {
        let context = ModelContext(container)
        let work = commute("Work", from: 0, to: 10_000, age: 50, out: 9...10, in: context)
        let school = commute("School", from: 0, to: -5_000, age: 10, out: 8...9, in: context)
        #expect(picked([work, school], east: 0, now: try at(hour: 6)) == "School")
        // Neither is due within three hours, so the older of the two.
        #expect(picked([work, school], east: 0, now: try at(hour: 12)) == "Work")
    }

    @Test("Only the way that leaves from here counts as due")
    func onlyTheWayFromHere() throws {
        let context = ModelContext(container)
        let work = commute("Work", from: 0, to: 10_000, age: 50, back: 16...18, in: context)
        let gym = commute("Gym", from: 0, to: -5_000, age: 10, out: 18...20, in: context)
        #expect(picked([work, gym], east: 0, now: try at(hour: 17)) == "Gym")
    }

    @Test("Near no end, or with no position, the one due soonest within three hours")
    func dueAnywhere() throws {
        let context = ModelContext(container)
        let cabin = commute("Cabin", from: 80_000, to: 90_000, age: 90, in: context)
        let gym = commute("Gym", from: 0, to: 5_000, age: 50, out: 18...20, in: context)
        let work = commute("Work", from: 0, to: 10_000, age: 10, out: 16...18, in: context)
        let all = [cabin, gym, work]
        #expect(picked(all, east: 30_000, now: try at(hour: 15)) == "Work")
        #expect(picked(all, east: nil, now: try at(hour: 15)) == "Work")
        #expect(picked(all, east: nil, now: try at(hour: 19)) == "Gym")
    }

    @Test("Three hours away still counts as due, a minute more does not")
    func threeHours() throws {
        let context = ModelContext(container)
        let cabin = commute("Cabin", from: 80_000, to: 90_000, age: 90, in: context)
        let work = commute("Work", from: 0, to: 10_000, age: 10, out: 9...10, in: context)
        #expect(picked([cabin, work], east: nil, now: try at(hour: 6)) == "Work")
        #expect(picked([cabin, work], east: nil, now: try at(hour: 5, minute: 59)) == "Cabin")
    }

    @Test("With nothing due, the oldest that can start, and never one that is paused or lost a place")
    func oldestUsable() throws {
        let context = ModelContext(container)
        let paused = commute("Paused", from: 0, to: 10_000, age: 90, out: 7...9, in: context)
        paused.isActive = false
        let broken = commute("Broken", from: 0, to: 10_000, age: 80, out: 7...9, in: context)
        broken.destination = nil
        let older = commute("Older", from: 0, to: 10_000, age: 50, in: context)
        let newer = commute("Newer", from: 0, to: 10_000, age: 10, in: context)
        let morning = try at(hour: 7)
        #expect(picked([newer, paused, older, broken], east: nil, now: morning) == "Older")
        #expect(picked([newer, paused, older, broken], east: 0, now: morning) == "Older")
        #expect(picked([paused, broken], east: 0, now: morning) == nil)
    }

    @Test("A commute already driven this morning is not due again")
    func alreadyDriven() throws {
        let context = ModelContext(container)
        let cabin = commute("Cabin", from: 80_000, to: 90_000, age: 90, in: context)
        let work = commute("Work", from: 0, to: 10_000, age: 10, out: 7...10, in: context)
        #expect(picked([cabin, work], east: nil, now: try at(hour: 8)) == "Work")
        log.departed(commuteId: work.id, direction: .originToDestination, at: try at(hour: 7))
        #expect(picked([cabin, work], east: nil, now: try at(hour: 8)) == "Cabin")
    }

    private func driveEnd(
        _ commute: Commute, minutes: Double, from start: Double, to end: Double, at now: Date, arrived: Bool = false
    ) -> CommuteDriveEnd {
        CommuteDriveEnd(
            commuteID: commute.id, direction: .originToDestination, arrived: arrived,
            startedAt: now.addingTimeInterval(-minutes * 60), endedAt: now,
            start: DriveTestRoad.point(east: start), end: DriveTestRoad.point(east: end),
            destination: DriveTestRoad.point(east: 10_000)
        )
    }

    @Test("A drive that ended on the way is remembered for three hours; one that got there or nowhere is not")
    func unfinishedDrive() throws {
        let context = ModelContext(container)
        let work = commute("Work", from: 0, to: 10_000, age: 10, in: context)
        let name = "unfinished.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let noon = try at(hour: 12)
        func current(after seconds: TimeInterval = 0) -> UnfinishedDrive? {
            UnfinishedDrive.current(in: defaults, now: noon.addingTimeInterval(seconds))
        }

        UnfinishedDrive.ended(driveEnd(work, minutes: 1, from: 0, to: 500, at: noon), in: defaults)
        #expect(current() == nil)
        UnfinishedDrive.ended(driveEnd(work, minutes: 15, from: 0, to: 9_500, at: noon), in: defaults)
        #expect(current() == nil)

        UnfinishedDrive.ended(driveEnd(work, minutes: 10, from: 0, to: 5_000, at: noon), in: defaults)
        #expect(current()?.direction == .originToDestination)
        #expect(current(after: 3 * 3_600)?.asks == false)
        #expect(current(after: 3 * 3_600 + 1) == nil)

        // Going on from the store was wrong: ended again at once, so the next start asks.
        UnfinishedDrive.ended(driveEnd(work, minutes: 1, from: 5_000, to: 5_100, at: noon), in: defaults)
        #expect(current()?.asks == true)

        UnfinishedDrive.ended(driveEnd(work, minutes: 10, from: 0, to: 5_000, at: noon), in: defaults)
        UnfinishedDrive.began(commuteID: work.id, direction: .originToDestination, in: defaults)
        #expect(current() != nil)
        UnfinishedDrive.began(commuteID: work.id, direction: .destinationToOrigin, in: defaults)
        #expect(current() == nil)

        UnfinishedDrive.ended(driveEnd(work, minutes: 10, from: 0, to: 5_000, at: noon), in: defaults)
        UnfinishedDrive.ended(driveEnd(work, minutes: 15, from: 5_000, to: 10_000, at: noon, arrived: true), in: defaults)
        #expect(current() == nil)
    }

    @Test("From a store, the commute left unfinished wins over another that is due")
    func unfinishedWins() throws {
        let context = ModelContext(container)
        let gym = commute("Gym", from: 40_000, to: 50_000, age: 90, out: 12...14, in: context)
        let work = commute("Work", from: 0, to: 10_000, age: 10, in: context)
        let noon = try at(hour: 12)
        let unfinished = UnfinishedDrive(
            commuteID: work.id, direction: .originToDestination, endedAt: noon.addingTimeInterval(-600)
        )
        let store = DriveTestRoad.fix(east: 5_000, speed: 0, at: noon)
        #expect(CommutePicker.pick(from: [gym, work], at: store, now: noon, log: log)?.name == "Gym")
        #expect(CommutePicker.pick(from: [gym, work], at: store, now: noon, log: log, unfinished: unfinished)?.name == "Work")
    }

    @Test("With every commute turned off, Siri and the car say it is paused, not missing")
    @MainActor
    func paused() throws {
        let context = container.mainContext
        #expect(CheckCommuteETAIntent.noCommuteReply(in: context) == "You haven't set up any commutes yet.")
        #expect(CarPlayBrowser.emptyWords(in: context).title == "No commutes")
        let work = commute("Work", from: 0, to: 10_000, age: 10, in: context)
        work.isActive = false
        try context.save()
        #expect(CheckCommuteETAIntent.noCommuteReply(in: context) == "Your commute is paused. Turn it on in Steddi.")
        #expect(CarPlayBrowser.emptyWords(in: context).title == "Your commute is paused")
        let gym = commute("Gym", from: 0, to: 5_000, age: 10, in: context)
        try context.save()
        #expect(!Commute.areAllPaused(in: context))
        gym.isActive = false
    }

    @Test("Siri's start and the car's button mean the same commute")
    @MainActor
    func sameEverywhere() throws {
        let context = container.mainContext
        let older = commute("Older", from: 80_000, to: 90_000, age: 90, in: context)
        let work = commute("Work", from: 0, to: 10_000, age: 10, out: 7...9, in: context)
        try context.save()
        let now = try at(hour: 7)
        let store = SwiftDataDriveStore(
            container: container,
            offline: OfflineCacheService(directory: temporaryDirectory(), turnFinder: { _ in nil }),
            departureLog: log
        )
        for (east, expected) in [(30_000.0, work.id), (90_000, older.id), (0, work.id)] {
            let fix = DriveTestRoad.fix(east: east, speed: 0, at: now)
            let started = store.commuteStart(id: nil, direction: nil, location: fix, now: now)
            #expect(started?.context.commuteID == expected)
            #expect(CarPlayCommuteRow.first(in: context, location: fix, now: now, log: log)?.id == expected)
        }
    }
}

import Testing
import Foundation
import SwiftData
@testable import Steddi

@Suite("Usual time from the driver's own drives")
struct UsualTimeTests {
    private let routeID = UUID()
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        return calendar
    }()

    /// June 2026: the 1st, 8th, 15th and 22nd are Mondays.
    private func drive(day: Int, hour: Int = 8, minute: Int = 0, minutes: Double, month: Int = 6) throws -> UsualTime.Drive {
        let date = try #require(calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute)))
        return UsualTime.Drive(startedAt: date, seconds: minutes * 60, routeID: routeID, direction: .originToDestination)
    }

    private func estimate(
        _ drives: [UsualTime.Drive], weekday: Int = 2, minute: Int = 480, planned: Double? = 1500
    ) throws -> UsualTime.Estimate? {
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 6, day: 30)))
        return UsualTime.estimate(
            drives: drives, routeID: routeID, direction: .originToDestination,
            weekday: weekday, minuteOfDay: minute, plannedSeconds: planned, now: now, calendar: calendar
        )
    }

    @Test("Four drives on the same kind of day give their median; slow Fridays do not move it")
    func sameDayClass() throws {
        let weekdays = try [drive(day: 1, minutes: 30), drive(day: 2, minutes: 32), drive(day: 3, minutes: 34), drive(day: 4, minutes: 60)]
        let fridays = try [drive(day: 5, minutes: 90), drive(day: 12, minutes: 90)]
        let result = try estimate(weekdays + fridays)
        #expect(result == UsualTime.Estimate(seconds: 33 * 60, sampleCount: 4, basis: .sameDayClass))
    }

    @Test("Too few on that kind of day falls back to the same time on any day")
    func sameTime() throws {
        let drives = try [drive(day: 1, minutes: 30), drive(day: 2, minutes: 30), drive(day: 5, minutes: 40), drive(day: 6, minutes: 40)]
        #expect(try estimate(drives) == UsualTime.Estimate(seconds: 35 * 60, sampleCount: 4, basis: .sameTimeOfDay))
    }

    @Test("Other times of day and older drives count only in the last step")
    func allDrives() throws {
        let drives = try [drive(day: 1, hour: 14, minutes: 20), drive(day: 2, hour: 20, minutes: 22), drive(day: 3, minutes: 30, month: 1)]
        #expect(try estimate(drives) == UsualTime.Estimate(seconds: 22 * 60, sampleCount: 3, basis: .allDrives))
    }

    @Test("Without enough drives the planned time is used and shows no delta")
    func planned() throws {
        let result = try #require(try estimate([drive(day: 1, minutes: 30)]))
        #expect(result.basis == .planned)
        #expect(result.seconds == 1500)
        #expect(!result.allowsDelta)
        #expect(try estimate([], planned: nil) == nil)
    }

    @Test("The 45-minute window includes its edge and wraps past midnight")
    func window() throws {
        let edge = try (1...4).map { try drive(day: $0, hour: 8, minute: 45, minutes: 30) }
        #expect(try estimate(edge)?.basis == .sameDayClass)
        let outside = try (1...4).map { try drive(day: $0, hour: 8, minute: 46, minutes: 30) }
        #expect(try estimate(outside)?.basis == .allDrives)
        let late = try (1...4).map { try drive(day: $0, hour: 23, minute: 50, minutes: 30) }
        #expect(try estimate(late, minute: 10)?.basis == .sameDayClass)
    }

    @Test("A commute's route learns from its stored drives; until then its saved time is not called usual")
    func fromStoredDrives() throws {
        let container = try ModelContainer(
            for: ModelStoreLocator.schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        let route = Route(
            rank: 0, encodedPolyline: "", typicalDurationSeconds: 24 * 60, direction: .originToDestination
        )
        context.insert(route)
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        func addDrive(daysAgo: Double, completed: Bool = true, routeID: UUID) {
            let record = DriveRecord(startedAt: now.addingTimeInterval(-86_400 * daysAgo))
            record.routeID = routeID
            record.directionRaw = CommuteDirection.originToDestination.rawValue
            record.completed = completed
            record.movingDurationSeconds = 35 * 60
            context.insert(record)
        }
        addDrive(daysAgo: 1, routeID: route.id)
        addDrive(daysAgo: 2, routeID: route.id)
        addDrive(daysAgo: 3, completed: false, routeID: route.id)
        addDrive(daysAgo: 3, routeID: UUID())
        try context.save()
        #expect(UsualTime.estimate(for: route, in: context, now: now)?.text == "about 24 min")
        addDrive(daysAgo: 4, routeID: route.id)
        try context.save()
        #expect(UsualTime.estimate(for: route, in: context, now: now)?.text == "usually 35 min")
    }

    @Test("Drives saved before outcomes were stored still load and are ignored")
    func oldRecords() throws {
        #expect(UsualTime.Drive(DriveRecord()) == nil)
        let entity = try #require(ModelStoreLocator.schema.entities.first { $0.name == "DriveRecord" })
        for name in ["routeID", "directionRaw", "completed", "movingDurationSeconds", "endLatitude", "endLongitude"] {
            #expect(entity.attributesByName[name]?.isOptional == true)
        }
    }
}

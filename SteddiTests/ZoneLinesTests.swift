import CoreLocation
import Foundation
import Testing
@testable import Steddi

@Suite("What is said about no-go zones")
struct ZoneLinesTests {
    private let commute = UUID()
    private let memory = ZoneLineMemory(defaults: UserDefaults(suiteName: "zone-lines-\(UUID().uuidString)")!)

    private func around(_ zone: UUID, minutes: Double?) -> ZoneNote {
        ZoneNote(isAvoided: true, zoneIDs: [zone], names: "School zone", extraSeconds: minutes.map { $0 * 60 })
    }

    @Test("Minutes are said only when there are enough of them")
    func minutes() {
        let id = UUID()
        #expect(around(id, minutes: 6).spoken == "Going around School zone, about 6 minutes longer")
        #expect(around(id, minutes: 2).spoken == "Going around School zone")
        #expect(around(id, minutes: nil).spoken == "Going around School zone")
    }

    @Test("The way around is said once per commute and direction, and again when it got much longer")
    func aroundOnce() {
        let id = UUID()
        func says(_ minutes: Double?, _ direction: CommuteDirection = .originToDestination) -> Bool {
            memory.saysAround(around(id, minutes: minutes), commuteID: commute, direction: direction)
        }
        let first = [says(4), says(4), says(8), says(13)]
        #expect(first == [true, false, false, true])
        let other = [says(4, .destinationToOrigin), says(nil, .destinationToOrigin), says(5, .destinationToOrigin)]
        #expect(other == [true, false, false])
    }

    @Test("A way around first met without a time stays quiet when its time is known")
    func unknownMinutes() {
        let id = UUID()
        let said = [nil, 9.0].map {
            memory.saysAround(around(id, minutes: $0), commuteID: commute, direction: .originToDestination)
        }
        #expect(said == [true, false])
    }

    @Test("A zone that is closed when the car gets there is not announced")
    func closedZone() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let noon = calendar.date(from: DateComponents(year: 2024, month: 1, day: 1, hour: 12))!
        func announced(from start: Int, to end: Int) -> Bool {
            let zone = ZoneSnapshot(
                id: UUID(), name: "School zone",
                geometry: .circle(center: DriveTestRoad.point(east: 2_000), radiusMeters: 200),
                timeWindow: TimeWindow(daysOfWeek: Set(1...7), startHour: start, endHour: end)
            )
            var lines = ZoneLines()
            lines.follow(
                ZoneCandidate(coordinates: DriveTestRoad.line(lengthMeters: 5_000), duration: 400),
                zones: ZoneAvoidanceService(zones: [zone])
            )
            return lines.approach(along: 1_000, speed: 13, now: noon, calendar: calendar) != nil
        }
        #expect(announced(from: 11, to: 14))
        #expect(!announced(from: 7, to: 9))
    }

    @Test("Once under way, a clear road is taken only when it parts from this one well ahead")
    func roomToTurn() {
        let current = DriveTestRoad.line(lengthMeters: 10_000)
        let clear = DriveTestRoad.line(lengthMeters: 3_000)
            + [DriveTestRoad.point(east: 3_000, north: 1_500), DriveTestRoad.point(east: 10_000)]
        let search = WayAroundSearch(
            answer: Task { WayAroundSearch.Answer(choice: nil) },
            startedAt: DriveTestRoad.point(east: 0), decideBy: 5_000
        )
        func canTake(east: Double, speed: Double) -> Bool {
            search.canTake(
                clear, insteadOf: current, at: DriveTestRoad.point(east: east), along: east, speed: speed
            )
        }
        #expect(canTake(east: 20, speed: 0))
        #expect(canTake(east: 2_000, speed: 13))
        #expect(!canTake(east: 2_000, speed: 35))
        #expect(!canTake(east: 2_500, speed: 13))
    }
}

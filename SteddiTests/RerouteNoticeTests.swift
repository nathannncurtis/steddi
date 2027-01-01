import Testing
import Foundation
@testable import Steddi

@Suite("The first words of a new route")
struct RerouteNoticeTests {

    private let back = RerouteNotice(line: DriveSession.rejoinLine, reason: DriveSession.rejoinReason)

    @Test("The reason ends the sentence, and a turn that is here is said alone")
    func sentence() {
        let turn = "Turn right onto Oak Street, then turn left onto Elm Street"
        #expect(back.sentence(for: turn, isNow: false, secondsAway: 15) == turn + ", to get back to your route")
        #expect(back.sentence(for: turn, isNow: true, secondsAway: 5) == turn)
        #expect(back.sentence(for: turn, isNow: true, secondsAway: 3) == "Turn right")
        #expect(RerouteNotice().sentence(for: turn, isNow: false, secondsAway: 15) == turn)
    }

    @Test("The line stands in only when no turn is coming soon", arguments: [
        (0.0, 5_000.0, true, false, false), (8, 5_000, true, false, true), (20, 200, true, false, false),
        (0, 200, false, false, true), (2, 200, true, true, false), (3, 200, true, true, true),
    ])
    func overdue(seconds: Double, meters: Double, isTurn: Bool, isOffLine: Bool, expected: Bool) {
        #expect(RerouteNotice.isOverdue(
            seconds: seconds, metersToTurn: meters, isTurnSpoken: isTurn, isOffLine: isOffLine
        ) == expected)
    }

    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("The same detour lasts two minutes, unless a turn is taken or the line followed for 90 seconds")
    func detour() {
        var left = Detour(firstTurn: 2, at: start)
        left.update(target: 2, isOnRoute: true, now: start.addingTimeInterval(20))
        #expect(left.isSame(at: start.addingTimeInterval(119)))
        #expect(!left.isSame(at: start.addingTimeInterval(121)))

        var taken = Detour(firstTurn: 2, at: start)
        taken.update(target: 3, isOnRoute: true, now: start.addingTimeInterval(20))
        #expect(!taken.isSame(at: start.addingTimeInterval(21)))

        var followed = Detour(firstTurn: 2, at: start)
        followed.update(target: 2, isOnRoute: true, now: start)
        followed.update(target: 2, isOnRoute: true, now: start.addingTimeInterval(90))
        #expect(!followed.isSame(at: start.addingTimeInterval(91)))
    }

    @Test("A driver who passed up the last turns gets a way straight on if it costs two minutes or less")
    func straightOn() {
        let line = [DriveTestRoad.point(east: 0), DriveTestRoad.point(east: 8_000)]
        func goesStraight(turnAt meters: Double, speed: Double) -> Bool {
            let turn = NavStep(
                instruction: "Turn right onto Oak Street", distance: meters,
                coordinate: DriveTestRoad.point(east: meters), maneuverSymbol: "arrow.turn.up.right"
            )
            return RecoveryRules.goesStraight(steps: [turn], polyline: line, car: line[0], speedMPS: speed)
        }
        #expect(!goesStraight(turnAt: 300, speed: 14))
        #expect(goesStraight(turnAt: 410, speed: 14))
        #expect(goesStraight(turnAt: 300, speed: 9))

        let soon = DriveTestRoad.fetched(from: line[0], to: line[1], seconds: 600)
        for (later, expected) in [(700.0, 700.0), (790, 600)] {
            let onward = DriveTestRoad.fetched(from: line[0], to: line[1], seconds: later)
            let best = DriveRouteChoice.forReroute(
                [soon, onward], zones: ZoneAvoidanceService(zones: []),
                ends: ZoneTripEnds(origin: line[0], destination: line[1]),
                goesStraight: { $0.expectedTravelTime != 600 }
            )
            #expect(best?.expectedTravelTime == expected)
        }
    }
}

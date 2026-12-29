import Testing
import Foundation
import CoreLocation
import SwiftData
@testable import Steddi

@Suite("Saving a recorded drive as a route")
struct RecordedRouteSaverTests {
    private let road = TestRoad.bend

    private func matched(_ line: [CLLocationCoordinate2D]) -> MatchedRoute {
        MatchedRoute(encodedPolyline: PolylineEncoder.encode(line, precision: 6), coordinates: line, distanceMeters: 10_000)
    }

    @Test("The route gets the driven time and becomes preferred, and the stored drive is reused")
    func savesTimeOnce() throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        let old = addRoute(road.line, to: commute, in: context)
        let points = road.drive()
        let drive = DriveRecord(startedAt: points[0].timestamp)
        drive.rawGPSPoints = points
        context.insert(drive)
        try context.save()

        let route = try RecordedRouteSaver.save(
            matched(road.line), points: points, commute: commute, direction: .originToDestination, name: "Mine", in: context
        )
        #expect(abs((route.typicalDurationSeconds ?? 0) - 10_000 / 15) < 15)
        #expect(commute.preferredRoute(for: .originToDestination)?.id == route.id)
        #expect(old.rank == 1)
        #expect(try context.fetchCount(FetchDescriptor<DriveRecord>()) == 1)
        #expect(drive.wasConverted)
        #expect(drive.routeID == route.id)
        #expect(drive.completed == true)
        #expect(UsualTime.Drive(drive) != nil)
    }

    @Test("A drive that ended early is refused and changes nothing")
    func refusesEarlyEnd() throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        #expect(throws: RecordedRouteSaver.Refused.self) {
            try RecordedRouteSaver.save(
                matched(road.slice(0, 4000)), points: road.drive(to: 4000), commute: commute,
                direction: .originToDestination, name: nil, in: context
            )
        }
        #expect(commute.orderedRoutes.isEmpty)
        #expect(try context.fetchCount(FetchDescriptor<DriveRecord>()) == 0)
    }

    @Test("A line with an uncertain part is not saved or preferred until the driver confirms it")
    func uncertainLineNeedsConfirmation() throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        let old = addRoute(road.line, to: commute, in: context)
        for (unmatched, gap) in [(1000.0, 0.0), (0.0, 3000.0)] {
            var line = matched(road.line)
            line.unmatchedMeters = unmatched
            line.gapMeters = gap
            #expect(throws: RecordedRouteSaver.Unconfirmed.self) {
                try RecordedRouteSaver.save(
                    line, points: road.drive(), commute: commute, direction: .originToDestination, name: nil, in: context
                )
            }
        }
        #expect(commute.preferredRoute(for: .originToDestination)?.id == old.id)
        #expect(commute.orderedRoutes.count == 1)

        var line = matched(road.line)
        line.gapMeters = 3000
        let confirmed = try RecordedRouteSaver.save(
            line, points: road.drive(), commute: commute, direction: .originToDestination,
            name: nil, lineConfirmed: true, in: context
        )
        #expect(commute.preferredRoute(for: .originToDestination)?.id == confirmed.id)
    }

    @Test("A long errand is left out of the driving time; a red light is not")
    func movingTime() {
        let first = road.drive(to: 3000)
        let parked = first[first.count - 1].timestamp
        let afterErrand = first + road.drive(from: 3030, to: 6000, startingAt: parked.addingTimeInterval(1200))
        let afterLight = first + road.drive(from: 3030, to: 6000, startingAt: parked.addingTimeInterval(90))
        #expect(abs(DriveRecord.movingDuration(of: afterErrand) - 400) < 20)
        #expect(abs(DriveRecord.movingDuration(of: afterLight) - 488) < 20)
    }

    @Test("Each failure says what happened, and only a dead server offers Retry")
    func problems() throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        let early = RecordedRouteProblem(points: road.drive(to: 4000), commute: commute, direction: .originToDestination)
        #expect(early?.title == "This drive ended before Work")
        #expect(early?.canRetry == false)
        #expect(RecordedRouteProblem(points: road.drive(), commute: commute, direction: .originToDestination) == nil)
        #expect(RecordedRouteProblem(MapMatchingError.serverUnavailable).canRetry)
        #expect(!RecordedRouteProblem(MapMatchingError.noMatch).canRetry)
    }
}

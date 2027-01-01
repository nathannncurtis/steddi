import Testing
import Foundation
import CoreLocation
import SwiftData
@testable import Steddi

@Suite("Which drives and lines fit a commute")
struct CommuteRouteCheckTests {
    private let road = TestRoad.bend

    @Test("Settings says what saved routes change, and each line goes away once it is no longer true")
    @MainActor
    func savedRouteNotes() throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        #expect(SavedRouteNotes.avoidance([commute]) == nil)
        #expect(SavedRouteNotes.suggestions([commute]) != nil)

        addRoute(road.line, to: commute, in: context)
        #expect(SavedRouteNotes.avoidance([commute]) == "Routes you saved are driven as saved.")
        #expect(SavedRouteNotes.suggestions([commute]) != nil)

        addRoute([road.line[0], road.line[2]], to: commute, rank: 1, in: context)
        #expect(SavedRouteNotes.suggestions([commute]) == nil)
    }

    @Test("A drive ended at a petrol stop is never offered")
    func endedEarly() throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        let points = road.drive(to: 4000)
        #expect(!CommuteRouteCheck.shouldOfferSave(points: points, commute: commute, direction: .originToDestination))
        guard case .endsShort(let place, _) = CommuteRouteCheck.verdict(
            points: points, commute: commute, direction: .originToDestination
        ) else { Issue.record("Expected an early end"); return }
        #expect(place == "Work")
    }

    @Test("A full drive is offered, and not again once that route is saved")
    func offerOnce() throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        #expect(CommuteRouteCheck.shouldOfferSave(points: road.drive(), commute: commute, direction: .originToDestination))
        addRoute(road.line, to: commute, in: context)
        #expect(!CommuteRouteCheck.shouldOfferSave(points: road.drive(), commute: commute, direction: .originToDestination))
    }

    @Test("A drive on other roads than the saved route is offered")
    func offerDifferentRoute() throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        addRoute([road.line[0], road.line[2]], to: commute, in: context)
        #expect(CommuteRouteCheck.shouldOfferSave(points: road.drive(), commute: commute, direction: .originToDestination))
    }

    @Test("Aborted, backward and foreign lines already saved are skipped for the next good one")
    func preferredSkipsUnusable() throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        addRoute(road.slice(0, 4000), to: commute, rank: 0, in: context)
        addRoute(road.line.reversed(), to: commute, rank: 1, in: context)
        addRoute(road.line.map { RouteGeometry.offsetCoordinate($0, distanceMeters: 40_000, bearingDegrees: 0) },
                 to: commute, rank: 2, in: context)
        let good = addRoute(road.line, to: commute, rank: 3, in: context)
        #expect(commute.preferredRoute(for: .originToDestination)?.id == good.id)
        #expect(commute.preferredRoute?.id == good.id)
        #expect(commute.outdatedRoutes.count == 3)
    }

    @Test("Moving a commute's destination retires its old routes")
    func movedDestination() throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        addRoute(road.line, to: commute, in: context)
        #expect(commute.preferredRoute(for: .originToDestination) != nil)
        let moved = RouteGeometry.offsetCoordinate(road.at(road.length), distanceMeters: 3000, bearingDegrees: 0)
        commute.destination = PinnedLocation(name: "New job", latitude: moved.latitude, longitude: moved.longitude)
        #expect(commute.preferredRoute(for: .originToDestination) == nil)
        #expect(commute.outdatedRoutes.count == 1)
    }

    @Test("Driving on after arrival is cut off")
    func trimsAfterArrival() {
        let out = road.drive()
        let onward = TestRoad([road.at(road.length), RouteGeometry.offsetCoordinate(road.at(road.length), distanceMeters: 3000, bearingDegrees: 90)])
            .drive(startingAt: out[out.count - 1].timestamp.addingTimeInterval(60))
        let kept = CommuteRouteCheck.trimmed(out + onward, target: road.at(road.length))
        #expect(kept.last.map { RouteGeometry.haversineDistance(from: $0.coordinate, to: road.at(road.length)) < 50 } == true)
    }

    @Test("Deleting a place names the commutes it would stop")
    func deletionWarning() throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        try context.save()
        #expect(commute.destination?.deletionWarning?.contains("Work") == true)
        #expect(PinnedLocation(name: "Spare", latitude: 38, longitude: -98).deletionWarning == nil)
        commute.destination = nil
        #expect(commute.needsPlace)
    }
}

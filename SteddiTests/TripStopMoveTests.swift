import Testing
import Foundation
import CoreLocation
import SwiftData
@testable import Steddi

@Suite("Moving a trip stop")
struct TripStopMoveTests {
    @Test("The new address is where navigation goes, and legs to the old spot are gone")
    func movesPinAndLegs() throws {
        let context = try inMemoryContext()
        let trip = Trip(name: "Weekend")
        context.insert(trip)
        let stops = (0..<4).map { TripStop(order: $0, name: "Stop \($0)", latitude: 38.5, longitude: -98.5 + Double($0) / 10) }
        trip.stops = stops
        for stop in stops {
            let leg = Route(rank: 0, encodedPolyline: "abc")
            context.insert(leg)
            stop.savedRoute = leg
        }
        try context.save()

        stops[1].move(to: "Lake", address: "1 Shore Rd", coordinate: CLLocationCoordinate2D(latitude: 39, longitude: -97))
        #expect(stops[1].name == "Lake")
        #expect(stops[1].address == "1 Shore Rd")
        #expect(stops[1].coordinate.latitude == 39)
        #expect(stops[1].savedRoute == nil)
        #expect(stops[2].savedRoute == nil)
        #expect(stops[0].savedRoute != nil)
        #expect(stops[3].savedRoute != nil)
    }
}

@Suite("Ending a trip at a stop")
@MainActor
struct TripEndTests {
    @Test("End Trip Here leaves nothing to resume, and the trip can be driven again")
    func endsForGood() throws {
        let context = try inMemoryContext()
        let trip = Trip(name: "Weekend")
        context.insert(trip)
        trip.stops = (0..<3).map {
            TripStop(order: $0, name: "Stop \($0)", latitude: 38.5, longitude: -98.5 + Double($0) / 10)
        }
        trip.start()
        trip.advanceAfterArrival()
        #expect(trip.isInProgress)
        trip.endHere()
        try context.save()
        #expect(!trip.isInProgress)
        #expect(trip.isArchived)
        #expect(trip.completedAt == nil)
        trip.start()
        #expect(trip.isInProgress)
        #expect(!trip.isArchived)
        #expect(trip.currentStopIndex == 0)
    }
}

@Suite("Deleting a place")
@MainActor
struct PlaceDeletionTests {
    @Test("A place no commute uses is asked about too, and a commute that loses it is named")
    func question() throws {
        let context = try inMemoryContext()
        let gym = PinnedLocation(name: "Gym", latitude: 38.5, longitude: -98.5)
        let work = PinnedLocation(name: "Work", latitude: 38.6, longitude: -98.5)
        context.insert(gym)
        context.insert(work)
        #expect(gym.deletionRequest.id == gym.id)
        #expect(gym.deletionRequest.title.contains("Gym"))
        #expect(gym.deletionRequest.message.contains("No commute uses it"))

        context.insert(Commute(name: "Work run", origin: gym, destination: work))
        try context.save()
        #expect(gym.deletionRequest.message.contains("Work run"))
    }
}

@Suite("Deleting a trip")
@MainActor
struct TripDeletionTests {
    private func makeTrip(stops: Int, in context: ModelContext) throws -> Trip {
        let trip = Trip(name: "Weekend")
        context.insert(trip)
        trip.stops = (0..<stops).map {
            TripStop(order: $0, name: "Stop \($0)", latitude: 38.5, longitude: -98.5 + Double($0) / 10)
        }
        try context.save()
        return trip
    }

    @Test("The question matches the trip: not started, paused, or being driven")
    func question() throws {
        let context = try inMemoryContext()
        let trip = try makeTrip(stops: 3, in: context)
        #expect(TripEditing.deletionRequest(for: trip, isDriving: false).message == "Its stops are deleted too.")
        trip.start()
        trip.advanceAfterArrival()
        let paused = TripEditing.deletionRequest(for: trip, isDriving: false).message
        #expect(paused.contains("paused on the way to stop 2 of 3"))
        #expect(!paused.contains("directions"))
        #expect(TripEditing.deletionRequest(for: trip, isDriving: true).message.contains("ends the directions"))
    }

    @Test("The stop being driven to and the only stop left stay")
    func stopsThatStay() throws {
        let context = try inMemoryContext()
        let trip = try makeTrip(stops: 2, in: context)
        trip.start()
        let stops = trip.orderedStops
        #expect(!TripEditing.canDelete(stops[0], from: trip, isDriving: true))
        #expect(TripEditing.canDelete(stops[1], from: trip, isDriving: true))
        #expect(TripEditing.canDelete(stops[0], from: trip, isDriving: false))
        let short = try makeTrip(stops: 1, in: context)
        #expect(!TripEditing.canDelete(short.orderedStops[0], from: short, isDriving: false))
    }

    @Test("Deleting a trip that waits between legs ends its session")
    func deleteBetweenLegs() async throws {
        let h = DriveHarness()
        let context = h.container.mainContext
        let trip = try makeTrip(stops: 2, in: context)
        h.store.legs = (1...2).map { index in
            TripLeg(
                context: DriveContext(
                    commuteID: nil, direction: nil, tripID: trip.id,
                    leg: TripLegInfo(tripName: "Weekend", legIndex: index, totalLegs: 2),
                    destinationName: "Stop \(index)", destination: DriveTestRoad.point(east: 1_000),
                    origin: nil, preferences: nil
                ),
                address: nil,
                savedPlan: DriveTestRoad.savedPlan(lengthMeters: 1_000),
                preferences: RoutePreferences(avoidsTolls: false, avoidsHighways: false),
                isContinuous: false
            )
        }
        _ = await h.session.start(.trip(id: trip.id))
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        #expect(h.session.phase == .betweenLegs)

        try TripEditing.delete(trip, context: context, session: h.session)
        #expect(h.session.phase == .idle)
        #expect(h.session.activeTripID == nil)
        #expect(try context.fetchCount(FetchDescriptor<Trip>()) == 0)
        #expect(try context.fetchCount(FetchDescriptor<TripStop>()) == 0)
    }
}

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

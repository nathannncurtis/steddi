import Testing
import Foundation
import CoreLocation
import SwiftData
@testable import Steddi

@MainActor
@Suite("Drive store over SwiftData")
struct SwiftDataDriveStoreTests {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(
            for: ModelStoreLocator.schema,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
    }

    private func pin(_ name: String, east: Double) -> PinnedLocation {
        let point = DriveTestRoad.point(east: east)
        return PinnedLocation(name: name, latitude: point.latitude, longitude: point.longitude)
    }

    private func makeCommute(in container: ModelContainer, savedOutbound: Bool) throws -> Commute {
        let context = container.mainContext
        let home = pin("Home", east: 0)
        let work = pin("Work", east: 10_000)
        context.insert(home)
        context.insert(work)
        let commute = Commute(name: "Work run", origin: home, destination: work)
        context.insert(commute)
        if savedOutbound {
            let route = Route(
                rank: 0,
                encodedPolyline: PolylineEncoder.encode(DriveTestRoad.line(lengthMeters: 10_000), precision: 6),
                typicalDurationSeconds: 900,
                direction: .originToDestination
            )
            context.insert(route)
            route.commute = commute
        }
        try context.save()
        return commute
    }

    private func points(_ count: Int) -> [GPSPoint] {
        (0..<count).map {
            GPSPoint(from: DriveTestRoad.fix(east: Double($0) * 13, at: now.addingTimeInterval(Double($0))))
        }
    }

    private func ended(id: UUID = UUID(), commuteID: UUID?, points: [GPSPoint]) -> EndedDrive {
        EndedDrive(
            id: id, points: points, commuteID: commuteID, direction: .originToDestination,
            routeID: nil, completed: true,
            startedAt: points.first?.timestamp ?? now, endedAt: points.last?.timestamp ?? now,
            movingDurationSeconds: 0, endCoordinate: points.last?.coordinate,
            recordID: nil, offersRouteSave: false
        )
    }

    @Test("A commute with a saved route starts on it, toward the named end")
    func savedRouteStart() throws {
        let container = try makeContainer()
        let commute = try makeCommute(in: container, savedOutbound: true)
        let store = SwiftDataDriveStore(container: container)

        let start = store.commuteStart(id: commute.id, direction: .originToDestination, location: nil, now: now)
        #expect(start?.context.destinationName == "Work")
        #expect(start?.context.commuteID == commute.id)
        #expect(start?.savedPlan?.polyline.count == 101)
        #expect(start?.savedPlan?.isSaved == true)
        #expect(store.hasPreferredRoute(commuteID: commute.id, direction: .originToDestination))

        let back = store.commuteStart(id: commute.id, direction: .destinationToOrigin, location: nil, now: now)
        #expect(back?.context.destinationName == "Home")
        #expect(back?.savedPlan == nil)
        #expect(!store.hasPreferredRoute(commuteID: commute.id, direction: .destinationToOrigin))
    }

    @Test("No id means the first active commute; an unknown id means nothing")
    func firstActiveCommute() throws {
        let container = try makeContainer()
        let commute = try makeCommute(in: container, savedOutbound: false)
        let store = SwiftDataDriveStore(container: container)
        #expect(store.commuteStart(id: nil, direction: .originToDestination, location: nil, now: now)?
            .context.commuteID == commute.id)
        #expect(store.commuteStart(id: UUID(), direction: nil, location: nil, now: now) == nil)
    }

    @Test("At work with no direction given, the commute heads home")
    func directionFromPosition() throws {
        let container = try makeContainer()
        let commute = try makeCommute(in: container, savedOutbound: false)
        let atWork = DriveTestRoad.fix(east: 10_000, speed: 0, at: now)
        #expect(SwiftDataDriveStore.startDirection(commute: commute, location: atWork, now: now) == .destinationToOrigin)
        let atHome = DriveTestRoad.fix(east: 0, speed: 0, at: now)
        #expect(SwiftDataDriveStore.startDirection(commute: commute, location: atHome, now: now) == .originToDestination)
    }

    @Test("No fix yet: the schedule decides, and with no schedule the commute heads out")
    func directionWithoutAFix() throws {
        let container = try makeContainer()
        let commute = try makeCommute(in: container, savedOutbound: false)
        #expect(SwiftDataDriveStore.startDirection(commute: commute, location: nil, now: now) == .originToDestination)

        commute.scheduleToOriginDays = "1,2,3,4,5,6,7"
        commute.scheduleToOriginStartHour = 0
        commute.scheduleToOriginEndHour = 24
        #expect(SwiftDataDriveStore.startDirection(commute: commute, location: nil, now: now) == .destinationToOrigin)
    }

    @Test("A deleted or unknown route gives no plan")
    func missingRouteHasNoPlan() throws {
        let container = try makeContainer()
        let commute = try makeCommute(in: container, savedOutbound: true)
        let store = SwiftDataDriveStore(container: container)
        let route = try #require(commute.preferredRoute(for: .originToDestination))
        let routeID = route.id
        #expect(store.savedPlan(routeID: routeID)?.savedRouteID == routeID)

        container.mainContext.delete(route)
        try container.mainContext.save()
        #expect(store.savedPlan(routeID: routeID) == nil)
        #expect(store.savedPlan(routeID: UUID()) == nil)
    }

    @Test("A trip walks its stops in order and completes at the last")
    func tripProgress() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let trip = Trip(name: "Errands", flowMode: .manual)
        context.insert(trip)
        for (index, name) in ["Bakery", "Depot"].enumerated() {
            let point = DriveTestRoad.point(east: Double(index + 1) * 2_000)
            let stop = TripStop(order: index, name: name, latitude: point.latitude, longitude: point.longitude)
            context.insert(stop)
            stop.trip = trip
        }
        try context.save()
        let store = SwiftDataDriveStore(container: container)

        let first = store.beginTrip(id: trip.id, now: now)
        #expect(first?.context.destinationName == "Bakery")
        #expect(first?.context.leg == TripLegInfo(tripName: "Errands", legIndex: 1, totalLegs: 2))
        #expect(first?.isContinuous == false)
        #expect(first?.savedPlan == nil)

        guard case .nextLeg(let arrived, let next) = store.arriveAtTripStop(tripID: trip.id, now: now) else {
            Issue.record("expected a next leg")
            return
        }
        #expect(arrived == "Bakery")
        #expect(next.context.destinationName == "Depot")
        #expect(store.currentTripLeg(id: trip.id)?.context.leg?.legIndex == 2)

        guard case .completed(let last) = store.arriveAtTripStop(tripID: trip.id, now: now) else {
            Issue.record("expected the trip to complete")
            return
        }
        #expect(last == "Depot")
        #expect(store.currentTripLeg(id: trip.id) == nil)
        if case .tripMissing = store.arriveAtTripStop(tripID: UUID(), now: now) {} else {
            Issue.record("expected a missing trip")
        }
    }

    @Test("A drive is saved once, attached to its commute; a trace of one point is not a drive")
    func driveIsSavedOnce() throws {
        let container = try makeContainer()
        let commute = try makeCommute(in: container, savedOutbound: false)
        let store = SwiftDataDriveStore(container: container)
        let drive = ended(commuteID: commute.id, points: points(40))

        let recordID = store.saveDrive(drive)
        #expect(recordID == drive.id)
        #expect(store.saveDrive(drive) == drive.id)
        #expect(store.saveDrive(ended(commuteID: nil, points: points(1))) == nil)

        let records = try container.mainContext.fetch(FetchDescriptor<DriveRecord>())
        #expect(records.count == 1)
        #expect(records.first?.associatedCommute?.id == commute.id)
        #expect(records.first?.rawGPSPoints.count == 40)
        #expect(records.first?.startedAt == drive.startedAt)
    }

    @Test("Starting a commute is logged for learning")
    func commuteStartIsLogged() throws {
        let container = try makeContainer()
        let commute = try makeCommute(in: container, savedOutbound: false)
        let store = SwiftDataDriveStore(container: container)
        store.logCommuteStart(commuteID: commute.id, direction: .destinationToOrigin)
        let trips = try container.mainContext.fetch(FetchDescriptor<CommuteTrip>())
        #expect(trips.count == 1)
    }
}

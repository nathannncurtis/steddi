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
            commute.routes = [route]
        }
        try context.save()
        return commute
    }

    private func makeStore(_ container: ModelContainer) -> SwiftDataDriveStore {
        SwiftDataDriveStore(
            container: container,
            offline: OfflineCacheService(directory: temporaryDirectory(), turnFinder: { _ in nil }),
            answers: RouteSaveAnswers(defaults: UserDefaults(suiteName: "store.\(UUID().uuidString)") ?? .standard)
        )
    }

    @Test("A commute with a saved route starts on it, toward the named end")
    func savedRouteStart() throws {
        let container = try makeContainer()
        let commute = try makeCommute(in: container, savedOutbound: true)
        let store = makeStore(container)

        let start = store.commuteStart(id: commute.id, direction: .originToDestination, location: nil, now: now)
        #expect(start?.context.destinationName == "Work")
        #expect(start?.context.commuteID == commute.id)
        #expect(start?.savedPlan?.polyline.count == 101)
        #expect(start?.savedPlan?.isSaved == true)

        let back = store.commuteStart(id: commute.id, direction: .destinationToOrigin, location: nil, now: now)
        #expect(back?.context.destinationName == "Home")
        #expect(back?.savedPlan == nil)
    }

    @Test("No id means the first active commute; an unknown id means nothing")
    func firstActiveCommute() throws {
        let container = try makeContainer()
        let commute = try makeCommute(in: container, savedOutbound: false)
        let store = makeStore(container)
        #expect(store.commuteStart(id: nil, direction: .originToDestination, location: nil, now: now)?
            .context.commuteID == commute.id)
        #expect(store.commuteStart(id: UUID(), direction: nil, location: nil, now: now) == nil)
    }

    @Test("At work with no direction given, the commute heads home")
    func directionFromPosition() throws {
        let container = try makeContainer()
        let commute = try makeCommute(in: container, savedOutbound: false)
        let store = makeStore(container)
        func heading(from east: Double) -> CommuteDirection? {
            let fix = DriveTestRoad.fix(east: east, speed: 0, at: now)
            return store.commuteStart(id: commute.id, direction: nil, location: fix, now: now)?.context.direction
        }
        #expect(heading(from: 10_000) == .destinationToOrigin)
        #expect(heading(from: 0) == .originToDestination)
    }

    @Test("No fix yet: the schedule decides, and with no schedule the driver is asked")
    func directionWithoutAFix() throws {
        let container = try makeContainer()
        let commute = try makeCommute(in: container, savedOutbound: false)
        let store = makeStore(container)
        func start() -> CommuteStart? {
            store.commuteStart(id: commute.id, direction: nil, location: nil, now: now)
        }
        #expect(start()?.question?.choices.map(\.destinationName) == ["Work", "Home"])

        commute.scheduleToOriginDays = "1,2,3,4,5,6,7"
        commute.scheduleToOriginStartHour = 0
        commute.scheduleToOriginEndHour = 23
        #expect(start()?.question == nil)
        #expect(start()?.context.direction == .destinationToOrigin)
    }

    @Test("The usual time needs three days and a start near the usual one")
    func usualTime() throws {
        let suite = "usual-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let baseline = CommuteETABaseline(defaults: defaults)
        let container = try makeContainer()
        let commute = try makeCommute(in: container, savedOutbound: false)
        let store = SwiftDataDriveStore(
            container: container,
            offline: OfflineCacheService(directory: temporaryDirectory(), turnFinder: { _ in nil }),
            baseline: baseline
        )
        func record(daysAgo: Int, route: UUID? = nil) {
            baseline.record(
                seconds: 900, commuteId: commute.id, direction: .originToDestination, route: route,
                from: DriveTestRoad.point(east: 0), to: DriveTestRoad.point(east: 10_000),
                now: now.addingTimeInterval(-86_400 * Double(daysAgo))
            )
        }
        func usual(from east: Double, route: UUID? = nil) -> TimeInterval? {
            store.usualSeconds(
                commuteID: commute.id, direction: .originToDestination, routeID: route,
                startingAt: DriveTestRoad.point(east: east), now: now
            )
        }

        record(daysAgo: 3)
        record(daysAgo: 2)
        #expect(usual(from: 0) == nil)
        record(daysAgo: 1)
        #expect(usual(from: 0) == 900)
        #expect(usual(from: 5_000) == nil)

        let saved = UUID()
        for day in 1...3 { record(daysAgo: day, route: saved) }
        #expect(usual(from: 0, route: saved) == 900)
        #expect(usual(from: 0) == nil)
    }

    @Test("Only a drive that went the whole way is offered as the commute's route")
    func routeSaveOffer() throws {
        let container = try makeContainer()
        let commute = try makeCommute(in: container, savedOutbound: false)
        let store = makeStore(container)
        func offered(to end: Double) -> Bool {
            let points = stride(from: 0, through: end, by: 26).enumerated().map { index, east in
                GPSPoint(from: DriveTestRoad.fix(east: east, at: now.addingTimeInterval(Double(index) * 2)))
            }
            return store.offersRouteSave(
                points: points, recordID: UUID(), commuteID: commute.id, direction: .originToDestination,
                detour: nil, now: now
            )
        }
        #expect(!offered(to: 3_000))
        #expect(offered(to: 10_000))
        #expect(!store.offersRouteSave(
            points: [], recordID: UUID(), commuteID: UUID(), direction: .originToDestination, detour: nil, now: now
        ))
    }

    @Test("A drive gets the zones everywhere rule and its own route's zones, unless the route opts out")
    func zonesForADrive() throws {
        let container = try makeContainer()
        let commute = try makeCommute(in: container, savedOutbound: true)
        let route = try #require(commute.preferredRoute(for: .originToDestination))
        container.mainContext.insert(NoGoZone(
            latitude: 40, longitude: -99.95, radiusMeters: 150, name: "School", isGlobal: true
        ))
        try container.mainContext.save()
        let store = makeStore(container)
        let context = DriveContext.place(name: "Work", coordinate: nil)
        #expect(store.zones(for: context, routeID: route.id).zones.map(\.name) == ["School"])
        route.overridesGlobalNoGoZones = true
        #expect(store.zones(for: context, routeID: route.id).zones.isEmpty)
    }

    @Test("A deleted or unknown route gives no plan")
    func missingRouteHasNoPlan() throws {
        let container = try makeContainer()
        let commute = try makeCommute(in: container, savedOutbound: true)
        let store = makeStore(container)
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
        let store = makeStore(container)

        let first = store.nextTripLeg(id: trip.id)
        #expect(!trip.isInProgress)
        store.tripLegStarted(id: trip.id, now: now)
        #expect(trip.isInProgress)
        #expect(first?.context.destinationName == "Bakery")
        #expect(first?.context.leg == TripLegInfo(tripName: "Errands", legIndex: 1, totalLegs: 2))
        #expect(first?.isContinuous == false)
        #expect(first?.savedPlan == nil)
        #expect(store.followingTripLeg(id: trip.id)?.context.destinationName == "Depot")

        guard case .nextLeg(let arrived, let next) = store.arriveAtTripStop(tripID: trip.id, now: now) else {
            Issue.record("expected a next leg")
            return
        }
        #expect(arrived == "Bakery")
        #expect(next.context.destinationName == "Depot")
        #expect(store.currentTripLeg(id: trip.id)?.context.leg?.legIndex == 2)
        #expect(store.followingTripLeg(id: trip.id)?.context.destinationName == nil)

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

    @Test("A departure is logged at its start, and a coffee stop on the way is not a second one")
    func departureIsLogged() throws {
        let container = try makeContainer()
        let commute = try makeCommute(in: container, savedOutbound: false)
        let store = makeStore(container)
        func leave(_ direction: CommuteDirection, after hours: Double) {
            store.logDeparture(
                commuteID: commute.id, direction: direction, startedAt: now.addingTimeInterval(hours * 3600)
            )
        }
        func starts() throws -> [Date] {
            try container.mainContext.fetch(
                FetchDescriptor<CommuteTrip>(sortBy: [SortDescriptor(\.timestamp)])
            ).map(\.timestamp)
        }
        leave(.originToDestination, after: 0)
        leave(.originToDestination, after: 0.3)
        #expect(try starts() == [now])
        leave(.destinationToOrigin, after: 1)
        leave(.originToDestination, after: 3.5)
        #expect(try starts().count == 3)
    }
}

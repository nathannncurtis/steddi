import Foundation
import CoreLocation
import SwiftData

/// The session's view of the model store. Everything goes through the main
/// context, the one the phone UI reads, and callers hold ids, never models.
@MainActor
final class SwiftDataDriveStore: DriveDataStore {

    private let context: ModelContext

    init(container: ModelContainer) {
        context = container.mainContext
    }

    // MARK: - Commutes

    func commuteStart(
        id: UUID?,
        direction: CommuteDirection?,
        location: CLLocation?,
        now: Date
    ) -> CommuteStart? {
        let found: Commute?
        if let id {
            found = commute(id: id)
        } else {
            found = firstActiveCommute()
        }
        guard let commute = found else { return nil }
        let resolved = direction ?? Self.startDirection(commute: commute, location: location, now: now)
        let target = resolved == .originToDestination ? commute.destination : commute.origin
        let other = resolved == .originToDestination ? commute.origin : commute.destination
        guard let target else { return nil }

        let preferences = RoutePreferences.resolve(commute: commute)
        return CommuteStart(
            context: DriveContext(
                commuteID: commute.id,
                direction: resolved,
                tripID: nil,
                leg: nil,
                destinationName: target.name,
                destination: target.coordinate,
                origin: other?.coordinate,
                preferences: preferences
            ),
            address: target.address,
            savedPlan: commute.preferredRoute(for: resolved).flatMap(Self.plan(for:)),
            skipsPreview: commute.skipRoutePreview == true,
            preferences: preferences
        )
    }

    /// Where the driver is decides first, then the schedule, then the next
    /// scheduled window; with nothing to go on the commute heads out.
    static func startDirection(commute: Commute, location: CLLocation?, now: Date) -> CommuteDirection {
        if let location,
           case .confident(let direction, _) = CommuteDirectionResolver.resolve(
               commute: commute, currentLocation: location, now: now
           ) {
            return direction
        }
        return CommuteDirectionResolver.scheduledDirection(commute: commute, now: now)
            ?? CommuteDirectionResolver.nextScheduledDirection(commute: commute, now: now)
            ?? .originToDestination
    }

    func logCommuteStart(commuteID: UUID, direction: CommuteDirection) {
        guard let commute = commute(id: commuteID) else { return }
        context.insert(CommuteTrip(commute: commute, direction: direction))
        try? context.save()
    }

    func hasPreferredRoute(commuteID: UUID, direction: CommuteDirection) -> Bool {
        commute(id: commuteID)?.preferredRoute(for: direction) != nil
    }

    func commuteName(id: UUID) -> String? {
        commute(id: id)?.name
    }

    func preferences(commuteID: UUID?) -> RoutePreferences {
        RoutePreferences.resolve(commute: commuteID.flatMap { commute(id: $0) })
    }

    func savedPlan(routeID: UUID) -> RoutePlan? {
        NavigationStateManager.fetchLiveRoute(id: routeID, in: context).flatMap(Self.plan(for:))
    }

    static func plan(for route: Route) -> RoutePlan? {
        let polyline = PolylineEncoder.decode(route.encodedPolyline, precision: 6)
        guard polyline.count >= 2 else { return nil }
        return RoutePlan(
            kind: .saved(routeID: route.id),
            polyline: polyline,
            steps: route.savedNavSteps ?? CustomRouteBuilder.buildSteps(from: polyline),
            expectedTravelTime: route.typicalDurationSeconds,
            mkRoute: nil
        )
    }

    // MARK: - Trips

    func beginTrip(id: UUID, now: Date) -> TripLeg? {
        guard let trip = trip(id: id) else { return nil }
        if trip.currentStopId == nil {
            trip.start()
        } else {
            trip.lastNavigatedAt = now
        }
        try? context.save()
        return leg(of: trip)
    }

    func currentTripLeg(id: UUID) -> TripLeg? {
        trip(id: id).flatMap(leg(of:))
    }

    func arriveAtTripStop(tripID: UUID, now: Date) -> TripArrivalResult {
        guard let trip = trip(id: tripID), let arrived = trip.currentStop else { return .tripMissing }
        arrived.arrivalTime = now
        let name = arrived.name
        let result = trip.advanceAfterArrival()
        try? context.save()

        switch result {
        case .completed:
            return .completed(arrivedStopName: name)
        case .nextLeg:
            guard let next = leg(of: trip) else { return .completed(arrivedStopName: name) }
            return .nextLeg(arrivedStopName: name, next: next)
        }
    }

    func pauseTrip(id: UUID, now: Date) {
        guard let trip = trip(id: id) else { return }
        trip.lastNavigatedAt = now
        try? context.save()
    }

    private func leg(of trip: Trip) -> TripLeg? {
        guard let stop = trip.currentStop else { return nil }
        let preferences = trip.routePreferences(for: stop)
        return TripLeg(
            context: DriveContext(
                commuteID: nil,
                direction: nil,
                tripID: trip.id,
                leg: TripLegInfo(
                    tripName: trip.name,
                    legIndex: trip.currentStopIndex + 1,
                    totalLegs: trip.orderedStops.count
                ),
                destinationName: stop.name,
                destination: stop.coordinate,
                origin: nil,
                preferences: preferences
            ),
            address: stop.address,
            savedPlan: stop.savedRoute.flatMap(Self.plan(for:)),
            preferences: preferences,
            isContinuous: trip.flowMode == .continuous
        )
    }

    // MARK: - Drives

    func saveDrive(_ drive: EndedDrive) -> UUID? {
        guard drive.points.count >= 2 else { return nil }
        let driveID = drive.id
        var existing = FetchDescriptor<DriveRecord>(predicate: #Predicate { $0.id == driveID })
        existing.fetchLimit = 1
        if let record = (try? context.fetch(existing))?.first { return record.id }

        let record = DriveRecord(startedAt: drive.startedAt)
        record.id = drive.id
        record.rawGPSPoints = drive.points
        record.associatedCommute = drive.commuteID.flatMap { commute(id: $0) }
        record.endedAt = drive.endedAt
        record.finalizeSummary()
        context.insert(record)
        do {
            // End of a drive is when the app is about to be suspended; autosave can lose it.
            try context.save()
            return record.id
        } catch {
            print("[STEDDI-NAV] failed to save drive record: \(error.localizedDescription)")
            return nil
        }
    }

    func models(for context: DriveContext) -> (commute: Commute?, trip: Trip?) {
        (context.commuteID.flatMap { commute(id: $0) }, context.tripID.flatMap { trip(id: $0) })
    }

    // MARK: - Fetching

    private func commute(id: UUID) -> Commute? {
        var descriptor = FetchDescriptor<Commute>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first.flatMap { $0.isDeleted ? nil : $0 }
    }

    private func firstActiveCommute() -> Commute? {
        var descriptor = FetchDescriptor<Commute>(
            predicate: #Predicate { $0.isActive },
            sortBy: [SortDescriptor(\.createdAt)]
        )
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }

    private func trip(id: UUID) -> Trip? {
        var descriptor = FetchDescriptor<Trip>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first.flatMap { $0.isDeleted ? nil : $0 }
    }
}

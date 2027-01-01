import Foundation
import CoreLocation
import SwiftData

/// The session's view of the model store. Everything goes through the main
/// context, the one the phone UI reads, and callers hold ids, never models.
@MainActor
final class SwiftDataDriveStore: DriveDataStore {

    private let context: ModelContext
    private let offline: OfflineCacheService
    private let baseline: CommuteETABaseline
    private let answers: RouteSaveAnswers
    let zoneLines = ZoneLineMemory()

    init(
        container: ModelContainer,
        offline: OfflineCacheService,
        baseline: CommuteETABaseline = CommuteETABaseline(),
        answers: RouteSaveAnswers? = nil
    ) {
        context = container.mainContext
        self.offline = offline
        self.baseline = baseline
        self.answers = answers ?? RouteSaveAnswers.shared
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
        let known = direction
            ?? CommuteDirectionResolver.startDirection(commute: commute, currentLocation: location, now: now)
        let resolved = known ?? .originToDestination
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
            savedPlan: commute.preferredRoute(for: resolved).flatMap(plan(for:)),
            skipsPreview: commute.skipRoutePreview == true,
            preferences: preferences,
            question: known == nil ? directionQuestion(for: commute) : nil
        )
    }

    private func directionQuestion(for commute: Commute) -> DriveDirectionQuestion? {
        guard let origin = commute.origin, let destination = commute.destination else { return nil }
        return DriveDirectionQuestion(
            commuteID: commute.id,
            commuteName: commute.name,
            choices: [
                .init(direction: .originToDestination, destinationName: destination.name),
                .init(direction: .destinationToOrigin, destinationName: origin.name),
            ]
        )
    }

    func usualSeconds(
        commuteID: UUID, direction: CommuteDirection, startingAt start: CLLocationCoordinate2D, now: Date
    ) -> TimeInterval? {
        guard let commute = commute(id: commuteID),
              let origin = commute.origin, let destination = commute.destination else { return nil }
        let isOutbound = direction == .originToDestination
        let from = (isOutbound ? origin : destination).coordinate
        let to = (isOutbound ? destination : origin).coordinate
        guard NavigationEngine.haversineDistance(from: start, to: from)
            <= CommuteNotificationService.nearStartMeters else { return nil }
        return baseline.usualSeconds(commuteId: commuteID, direction: direction, from: from, to: to, now: now)
    }

    func logCommuteStart(commuteID: UUID, direction: CommuteDirection) {
        guard let commute = commute(id: commuteID) else { return }
        context.insert(CommuteTrip(commute: commute, direction: direction))
        try? context.save()
    }

    func offersRouteSave(
        points: [GPSPoint], recordID: UUID, commuteID: UUID, direction: CommuteDirection, detour: ZoneDetour?, now: Date
    ) -> Bool {
        guard let commute = commute(id: commuteID),
              CommuteRouteCheck.shouldOfferSave(points: points, commute: commute, direction: direction) else { return false }
        return answers.shouldAsk(
            about: CommuteRouteCheck.trimmed(points, target: commute.targetPlace(for: direction)?.coordinate),
            driveID: recordID, commuteID: commuteID, direction: direction,
            hasSavedRoute: !commute.drivableRoutes(for: direction).isEmpty, detour: detour, now: now
        )
    }

    func commuteName(id: UUID) -> String? {
        commute(id: id)?.name
    }

    func parkingPlaces() -> [CLLocationCoordinate2D] {
        let homes = ((try? context.fetch(FetchDescriptor<PinnedLocation>())) ?? [])
            .filter { $0.resolvedCategory == .home }
        let commutes = (try? context.fetch(FetchDescriptor<Commute>())) ?? []
        let ends = commutes.compactMap(\.origin) + commutes.compactMap(\.destination)
        return (homes + ends).map(\.coordinate)
    }

    func preferences(commuteID: UUID?) -> RoutePreferences {
        RoutePreferences.resolve(commute: commuteID.flatMap { commute(id: $0) })
    }

    func savedPlan(routeID: UUID) -> RoutePlan? {
        NavigationStateManager.fetchLiveRoute(id: routeID, in: context).flatMap(plan(for:))
    }

    func otherRoutes(for drive: DriveContext, than routeID: UUID?) -> [SavedLine] {
        guard drive.tripID == nil, let direction = drive.direction,
              let commute = drive.commuteID.flatMap({ commute(id: $0) }) else { return [] }
        return commute.drivableRoutes(for: direction).filter { $0.id != routeID }.map {
            SavedLine(id: $0.id, name: $0.name, encodedPolyline: $0.encodedPolyline)
        }
    }

    func needsRoadTurns(routeID: UUID) -> Bool {
        NavigationStateManager.fetchLiveRoute(id: routeID, in: context)
            .map { $0.roadTurnsVersion != SavedStep.roadTurns } ?? false
    }

    func saveRoadTurns(_ turns: [Maneuver], routeID: UUID) {
        guard let route = NavigationStateManager.fetchLiveRoute(id: routeID, in: context) else { return }
        route.useRoadTurns(turns)
    }

    private func plan(for route: Route) -> RoutePlan? {
        guard let guidance = offline.guidance(for: route) else { return nil }
        return RoutePlan(
            kind: .saved(routeID: route.id),
            polyline: guidance.coordinates,
            steps: guidance.steps,
            expectedTravelTime: guidance.expectedTravelTime,
            mkRoute: nil
        )
    }

    func zones(for drive: DriveContext, routeID: UUID?) -> ZoneAvoidanceService {
        ZoneAvoidanceService(
            in: context,
            route: routeID.flatMap { NavigationStateManager.fetchLiveRoute(id: $0, in: context) },
            commute: drive.commuteID.flatMap { commute(id: $0) },
            direction: drive.direction
        )
    }

    // MARK: - Trips

    func nextTripLeg(id: UUID) -> TripLeg? {
        guard let trip = trip(id: id) else { return nil }
        trip.checkPassedStops()
        return trip.currentStopId == nil ? trip.orderedStops.first.map { leg(of: trip, to: $0) } : leg(of: trip)
    }

    func tripLegStarted(id: UUID, now: Date) {
        guard let trip = trip(id: id) else { return }
        if trip.currentStopId == nil { trip.start() }
        trip.lastNavigatedAt = now
        try? context.save()
    }

    func currentTripLeg(id: UUID) -> TripLeg? {
        trip(id: id).flatMap(leg(of:))
    }

    func followingTripLeg(id: UUID) -> TripLeg? {
        guard let trip = trip(id: id) else { return nil }
        return trip.remainingStops.first.map { leg(of: trip, to: $0) }
    }

    func arriveAtTripStop(tripID: UUID, now: Date) -> TripArrivalResult {
        guard let trip = trip(id: tripID), let arrived = trip.currentStop else { return .tripMissing }
        let name = arrived.name
        let result = trip.advanceAfterArrival(now: now)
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
        guard let trip = trip(id: id), trip.currentStopId != nil else { return }
        trip.lastNavigatedAt = now
        try? context.save()
    }

    func undoTripStart(id: UUID) {
        guard let trip = trip(id: id), trip.isInProgress, trip.legNumber == 1 else { return }
        trip.resetProgress()
        try? context.save()
    }

    private func leg(of trip: Trip) -> TripLeg? {
        trip.currentStop.map { leg(of: trip, to: $0) }
    }

    private func leg(of trip: Trip, to stop: TripStop) -> TripLeg {
        let preferences = trip.routePreferences(for: stop)
        return TripLeg(
            context: DriveContext(
                commuteID: nil,
                direction: nil,
                tripID: trip.id,
                leg: TripLegInfo(
                    tripName: trip.name,
                    legIndex: trip.legNumber,
                    totalLegs: trip.orderedStops.count
                ),
                destinationName: stop.name,
                destination: stop.coordinate,
                origin: nil,
                preferences: preferences
            ),
            address: stop.address,
            savedPlan: stop.savedRoute.flatMap(plan(for:)),
            preferences: preferences,
            isContinuous: trip.flowMode == .continuous
        )
    }

    // MARK: - Models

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

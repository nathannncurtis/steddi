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
    private let departureLog: DepartureLog
    private let defaults: UserDefaults
    private let answers: RouteSaveAnswers
    let zoneLines = ZoneLineMemory()

    init(
        container: ModelContainer,
        offline: OfflineCacheService,
        baseline: CommuteETABaseline = CommuteETABaseline(),
        departureLog: DepartureLog = DepartureLog(),
        defaults: UserDefaults = .standard,
        answers: RouteSaveAnswers? = nil
    ) {
        context = container.mainContext
        self.offline = offline
        self.baseline = baseline
        self.departureLog = departureLog
        self.defaults = defaults
        self.answers = answers ?? RouteSaveAnswers.shared
    }

    // MARK: - Commutes

    func commuteStart(
        id: UUID?,
        direction: CommuteDirection?,
        location: CLLocation?,
        now: Date
    ) -> CommuteStart? {
        let unfinished = UnfinishedDrive.current(in: defaults, now: now)
        let found: Commute?
        if let id {
            found = commute(id: id)
        } else {
            found = CommutePicker.pick(
                from: activeCommutes(), at: location, now: now, log: departureLog, unfinished: unfinished
            )
        }
        guard let commute = found else { return nil }
        let known = direction
            ?? CommuteDirectionResolver.startDirection(
                commute: commute, currentLocation: location, now: now, unfinished: unfinished
            )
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
        commuteID: UUID, direction: CommuteDirection, routeID: UUID?,
        startingAt start: CLLocationCoordinate2D, now: Date
    ) -> TimeInterval? {
        guard let commute = commute(id: commuteID),
              let origin = commute.origin, let destination = commute.destination else { return nil }
        let isOutbound = direction == .originToDestination
        let from = (isOutbound ? origin : destination).coordinate
        let to = (isOutbound ? destination : origin).coordinate
        guard NavigationEngine.haversineDistance(from: start, to: from)
            <= CommuteNotificationService.nearStartMeters else { return nil }
        return baseline.usualSeconds(
            commuteId: commuteID, direction: direction, route: routeID, from: from, to: to, now: now
        )
    }

    func logDeparture(commuteID: UUID, direction: CommuteDirection, startedAt start: Date) {
        guard let commute = commute(id: commuteID) else { return }
        departureLog.departed(commuteId: commuteID, direction: direction, at: start)
        let isKnown = (commute.trips ?? []).contains {
            $0.direction == direction
                && abs($0.timestamp.timeIntervalSince(start)) < DepartureLog.sameDepartureSeconds
        }
        guard !isKnown else { return }
        context.insert(CommuteTrip(commute: commute, direction: direction, startedAt: start))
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

    func commuteDriveBegan(commuteID: UUID, direction: CommuteDirection) {
        UnfinishedDrive.began(commuteID: commuteID, direction: direction, in: defaults)
    }

    func commuteDriveEnded(_ drive: CommuteDriveEnd) { UnfinishedDrive.ended(drive, in: defaults) }

    func noteWaysAround(
        routeID: UUID, points: [GPSPoint], context drive: DriveContext, now: Date, mayAsk: Bool
    ) -> WayAroundOffer? {
        guard let route = NavigationStateManager.fetchLiveRoute(id: routeID, in: context) else { return nil }
        let line = PolylineEncoder.decode(route.encodedPolyline, precision: 6)
        let zones = zones(for: drive, routeID: routeID)
        let cumulative = RouteGeometry.cumulativeDistances(line)
        let trace = WayAroundTrace(
            points: CommuteRouteCheck.trimmed(points, target: drive.destination), line: line
        ) { from, to in
            // A zone on the route explains the way around, and it goes when the zone does.
            let stretch = zip(line, cumulative).filter { $0.1 >= from && $0.1 <= to }.map(\.0)
            return stretch.count < 2 || zones.validate(ZoneCandidate(coordinates: stretch, duration: 0)).isValid
        }
        let ways = WayAround.updated(route.waysAround, with: trace, on: now)
        if ways != route.waysAround {
            route.waysAround = ways
            try? context.save()
        }
        guard mayAsk, let way = ways.first(where: { !$0.wasAsked && $0.days.count >= WayAround.askAfterDays }) else {
            return nil
        }
        return WayAroundOffer(routeID: routeID, wayID: way.id, destinationName: drive.destinationName)
    }

    func planAround(
        routeID: UUID, event: OffRouteEvent, context drive: DriveContext, now: Date, except followed: Set<UUID>
    ) -> (plan: RoutePlan, wayID: UUID)? {
        guard let route = NavigationStateManager.fetchLiveRoute(id: routeID, in: context),
              let saved = plan(for: route) else { return nil }
        let today = Calendar.current.startOfDay(for: now)
        guard let way = route.waysAround.first(where: { way in
            !followed.contains(way.id) && way.days.contains { $0 < today } && way.isBeingDriven(event)
        }), let new = way.splice(
            into: saved.polyline, steps: saved.steps, seconds: saved.expectedTravelTime, from: event.coordinate
        ) else { return nil }
        let plan = RoutePlan(
            kind: saved.kind, polyline: new.polyline, steps: new.steps, expectedTravelTime: new.seconds, mkRoute: nil
        )
        return zones(for: drive, routeID: routeID).validate(plan.zoneCandidate).isValid ? (plan, way.id) : nil
    }

    func answerWayAround(_ offer: WayAroundOffer, takesIt: Bool) {
        guard let route = NavigationStateManager.fetchLiveRoute(id: offer.routeID, in: context),
              let index = route.waysAround.firstIndex(where: { $0.id == offer.wayID }) else { return }
        if takesIt, route.take(route.waysAround[index]) {
            if offline.downloadedRouteIDs.contains(route.id) { try? offline.downloadRoute(route) }
        } else {
            route.waysAround[index].wasAsked = true
        }
        try? context.save()
    }

    func areCommutesPaused() -> Bool { Commute.areAllPaused(in: context) }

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
            SavedLine(id: $0.id, name: $0.label, encodedPolyline: $0.encodedPolyline)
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

    private func activeCommutes() -> [Commute] {
        (try? context.fetch(FetchDescriptor<Commute>(predicate: #Predicate { $0.isActive }))) ?? []
    }

    private func trip(id: UUID) -> Trip? {
        var descriptor = FetchDescriptor<Trip>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first.flatMap { $0.isDeleted ? nil : $0 }
    }
}

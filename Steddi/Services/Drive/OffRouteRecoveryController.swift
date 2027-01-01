import Foundation
import CoreLocation

/// Decides what to do about a confirmed deviation. It never touches the engine
/// or a view: the session applies the outcome.
@MainActor
final class OffRouteRecoveryController {

    struct Input {
        let event: OffRouteEvent
        let plan: RoutePlan
        let steps: [NavStep]
        let expectedTravelTime: TimeInterval
        let preferences: RoutePreferences
        let zones: ZoneAvoidanceService
        let position: () -> CLLocationCoordinate2D?
        let isLive: () -> Bool
        let isOffRoute: () -> Bool
        /// The way back from the roads on the phone; nil when they do not reach.
        let wayBack: () async -> WayBack?
    }

    enum Outcome {
        case spliced(RoutePlan, abandonedRouteID: UUID?)
        case rerouted(RoutePlan)
        case directToDestination(RoutePlan)
        /// From the roads on the phone, so without traffic.
        case foundOnPhone(RoutePlan, abandonedRouteID: UUID?)
        case failed
        case dropped
    }

    static let retryBackoff: [TimeInterval] = [30, 60, 120, 240]
    /// Apple's answer is waited for this long before the roads on the phone are used.
    static let liveAnswerSeconds: Double = 3
    static let leadSeconds: Double = 4
    static let leadMinimumSpeedMPS: Double = 5
    /// Routes that all start by turning the car around are asked for once more from here.
    static let farLeadSeconds: Double = 8
    static let farLeadMinimumMeters: Double = 40
    static let failureLine = "Off route. Still looking for a way back."

    private let fetcher: RouteFetching
    private let speak: (String) -> Void
    private let haptic: (HapticEvent) -> Void
    private let now: () -> Date

    private(set) var pendingEvent: OffRouteEvent?
    private(set) var isInFlight = false
    private(set) var failedAttempts = 0
    private(set) var rejoinTimes: [Date] = []
    private var nextAttemptAt: Date?
    private var announcedFailure = false

    init(
        fetcher: RouteFetching,
        speak: @escaping (String) -> Void,
        haptic: @escaping (HapticEvent) -> Void,
        now: @escaping () -> Date
    ) {
        self.fetcher = fetcher
        self.speak = speak
        self.haptic = haptic
        self.now = now
    }

    /// A new engine: nothing pending, no backoff. `keepingBudget` holds the
    /// rejoin count across the legs of one trip.
    func reset(keepingBudget: Bool) {
        pendingEvent = nil
        failedAttempts = 0
        nextAttemptAt = nil
        announcedFailure = false
        if !keepingBudget { rejoinTimes = [] }
    }

    func eventFired(_ event: OffRouteEvent) {
        if pendingEvent == nil {
            failedAttempts = 0
            nextAttemptAt = nil
            announcedFailure = false
        }
        pendingEvent = event
    }

    func returnedToRoute() {
        pendingEvent = nil
        failedAttempts = 0
        nextAttemptAt = nil
        announcedFailure = false
    }

    var isAttemptDue: Bool {
        guard pendingEvent != nil, !isInFlight else { return false }
        if let nextAttemptAt, now() < nextAttemptAt { return false }
        return true
    }

    /// Claims the single flight before the attempt's task starts running.
    func reserve() -> Bool {
        guard !isInFlight else { return false }
        isInFlight = true
        return true
    }

    func attempt(_ input: Input) async -> Outcome {
        isInFlight = true
        let live = Task { await self.liveOutcome(input) }
        let outcome: Outcome
        if let quick = await TimeLimit.value(within: Self.liveAnswerSeconds, of: { await live.value.unlessFailed }) {
            outcome = quick
        } else if let own = await outcomeOnPhone(input) {
            live.cancel()
            outcome = own
        } else {
            outcome = await live.value
        }
        isInFlight = false
        settle(outcome, input: input)
        return outcome
    }

    /// The same search for a drive about to start off its route: nothing is said, and no try is counted.
    /// Nil when neither Apple nor the roads on the phone answer in time.
    func wayIn(_ input: Input, within seconds: Double) async -> Outcome? {
        let asked = now()
        let live = Task { await self.liveOutcome(input) }
        let onPhone = Task { await self.outcomeOnPhone(input) }
        if let quick = await TimeLimit.value(within: seconds, of: { await live.value.unlessFailed }) {
            onPhone.cancel()
            return quick
        }
        let left = max(0.5, seconds - now().timeIntervalSince(asked))
        let found = await TimeLimit.value(within: left, of: { await onPhone.value })
        live.cancel()
        return found
    }

    private func liveOutcome(_ input: Input) async -> Outcome {
        if input.plan.isSaved { return await recoverOntoSavedRoute(input) }
        return await rerouteToDestination(input, alternates: true).map(Outcome.rerouted) ?? missing(input)
    }

    private func outcomeOnPhone(_ input: Input) async -> Outcome? {
        guard let found = await input.wayBack() else { return nil }
        guard input.isLive(), input.isOffRoute() else { return .dropped }
        return Self.plan(for: found, input: input).map {
            .foundOnPhone($0, abandonedRouteID: input.plan.savedRouteID)
        }
    }

    private func settle(_ outcome: Outcome, input: Input) {
        switch outcome {
        case .spliced:
            rejoinTimes.append(now())
            returnedToRoute()
        case .foundOnPhone(let plan, _):
            if plan.isSaved { rejoinTimes.append(now()) }
            returnedToRoute()
        case .rerouted, .directToDestination:
            returnedToRoute()
        case .failed:
            let wait = Self.retryBackoff[min(failedAttempts, Self.retryBackoff.count - 1)]
            failedAttempts += 1
            nextAttemptAt = now().addingTimeInterval(wait)
            if !announcedFailure {
                announcedFailure = true
                haptic(.rerouteSuggestion)
                speak(Self.failureLine)
            }
        case .dropped:
            if input.isLive(), !input.isOffRoute() { returnedToRoute() }
        }
    }

    private func missing(_ input: Input) -> Outcome {
        input.isLive() && input.isOffRoute() ? .failed : .dropped
    }

    // MARK: - Saved route

    private func recoverOntoSavedRoute(_ input: Input) async -> Outcome {
        await recoverOntoSavedRoute(input, from: Self.leadOrigin(event: input.event, position: input.position()))
    }

    /// - Parameter isFarther: a second look from farther ahead, which fails when it too turns the car around.
    private func recoverOntoSavedRoute(
        _ input: Input, from origin: CLLocationCoordinate2D, isFarther: Bool = false
    ) async -> Outcome {
        let saved = input.plan.polyline
        guard saved.count >= 2 else { return .failed }

        if RouteRecoveryEngine.budgetSpent(rejoinTimes: rejoinTimes, now: now()) {
            return await direct(input, prefetched: nil)
        }

        let cumulative = RouteGeometry.cumulativeDistances(saved)
        let total = cumulative.last ?? 0
        let alongs = input.steps.map {
            RouteGeometry.alongDistance(of: $0.coordinate, polyline: saved, cumulative: cumulative)
        }
        let legs = RouteRecoveryEngine.classifyLegs(steps: input.steps, alongDistances: alongs, totalDistance: total)
        let candidates = RouteRecoveryEngine.rejoinCandidates(
            event: input.event, legs: legs, steps: input.steps, alongDistances: alongs,
            polyline: saved, totalDistance: total
        )
        guard !candidates.isEmpty else { return await direct(input, prefetched: nil) }

        let fetcher = self.fetcher
        let preferences = input.preferences
        let fetched = await withTaskGroup(of: (Int, FetchedRoute)?.self) { group in
            for (index, candidate) in candidates.enumerated() {
                group.addTask { @MainActor in
                    guard let route = try? await fetcher.routes(
                        from: origin, to: candidate.coordinate, preferences: preferences, alternates: false
                    ).first else { return nil }
                    return (index, route)
                }
            }
            var collected: [(Int, FetchedRoute)] = []
            for await result in group {
                if let result { collected.append(result) }
            }
            return collected.sorted { $0.0 < $1.0 }
        }

        guard input.isLive(), input.isOffRoute() else { return .dropped }
        guard !fetched.isEmpty else { return .failed }
        if fetched.allSatisfy({ $0.1.turnsBack(from: input.event.courseDegrees) }) {
            if isFarther { return .failed }
            if let farther = Self.farOrigin(event: input.event, position: input.position()) {
                let outcome = await recoverOntoSavedRoute(input, from: farther, isFarther: true)
                if case .failed = outcome {} else { return outcome }
                guard input.isLive(), input.isOffRoute() else { return .dropped }
            }
        }

        let ends = ZoneTripEnds(origin: origin, destination: saved[saved.count - 1])
        let allowed = input.zones.leastCrossing(fetched.map { index, route in
            let along = candidates[index].alongDistance
            let tail = saved[(cumulative.firstIndex { $0 >= along } ?? saved.count - 1)...]
            return ZoneCandidate(coordinates: route.polyline + tail, duration: route.expectedTravelTime)
        }, ends: ends).map { fetched[$0.index] }

        let options = allowed.map { index, route in
            RecoveryOption(
                candidateIndex: index,
                etaSeconds: route.expectedTravelTime,
                initialBearingDegrees: RouteGeometry.bearing(
                    atDistance: 0,
                    polyline: route.polyline,
                    cumulative: RouteGeometry.cumulativeDistances(route.polyline),
                    lookAheadMeters: 75
                ),
                beginsWithUTurn: route.beginsWithUTurn
            )
        }
        let decision = RouteRecoveryEngine.choose(
            candidates: candidates, options: options, event: input.event,
            totalDistance: total, expectedTravelTime: input.expectedTravelTime
        )
        let toDestination = allowed.first { candidates[$0.0].kind == .destination }?.1

        if case .rejoin(let index) = decision,
           let route = allowed.first(where: { $0.0 == index })?.1,
           let plan = Self.splicedPlan(
               recovery: route, onto: saved, cumulative: cumulative, at: candidates[index],
               steps: input.steps, alongs: alongs,
               expectedTravelTime: input.expectedTravelTime, kind: input.plan.kind
           ) {
            return .spliced(plan, abandonedRouteID: input.plan.savedRouteID)
        }
        return await direct(input, prefetched: toDestination)
    }

    private func direct(_ input: Input, prefetched: FetchedRoute?) async -> Outcome {
        if let prefetched { return .directToDestination(prefetched.adhocPlan) }
        guard let plan = await rerouteToDestination(input, alternates: false) else { return missing(input) }
        return .directToDestination(plan)
    }

    // MARK: - Live route

    private func rerouteToDestination(_ input: Input, alternates: Bool) async -> RoutePlan? {
        let origin = Self.leadOrigin(event: input.event, position: input.position())
        guard let first = await reroute(input, from: origin, alternates: alternates) else { return nil }
        let course = input.event.courseDegrees
        guard first.turnsBack(from: course),
              let farther = Self.farOrigin(event: input.event, position: input.position()) else { return first.adhocPlan }
        let second = await reroute(input, from: farther, alternates: true)
        guard input.isLive(), input.isOffRoute() else { return nil }
        if let second, !second.turnsBack(from: course) { return second.adhocPlan }
        return first.adhocPlan
    }

    private func reroute(
        _ input: Input, from origin: CLLocationCoordinate2D, alternates: Bool
    ) async -> FetchedRoute? {
        guard let destination = input.plan.destination else { return nil }
        let routes = (try? await fetcher.routes(
            from: origin, to: destination, preferences: input.preferences,
            alternates: alternates || !input.zones.zones.isEmpty
        )) ?? []
        guard input.isLive(), input.isOffRoute() else { return nil }
        return DriveRouteChoice.forReroute(
            routes, zones: input.zones, ends: ZoneTripEnds(origin: origin, destination: destination),
            course: input.event.courseDegrees
        )
    }

    // MARK: - Pure helpers

    /// Where the car will be when the route comes back, so its first turn is
    /// still ahead.
    static func leadOrigin(event: OffRouteEvent, position: CLLocationCoordinate2D?) -> CLLocationCoordinate2D {
        let base = position ?? event.coordinate
        guard event.speedMPS > leadMinimumSpeedMPS, let course = event.courseDegrees else { return base }
        return DriveGeometry.offset(base, meters: event.speedMPS * leadSeconds, bearingDegrees: course)
    }

    /// Farther along the street the car is on, nil when which way it goes is not known.
    static func farOrigin(event: OffRouteEvent, position: CLLocationCoordinate2D?) -> CLLocationCoordinate2D? {
        guard event.speedMPS > NavigationEngine.courseMinimumSpeedMPS, let course = event.courseDegrees else { return nil }
        return DriveGeometry.offset(
            position ?? event.coordinate,
            meters: max(farLeadMinimumMeters, event.speedMPS * farLeadSeconds), bearingDegrees: course
        )
    }

    /// The whole route after a way back found on the phone. Where the cached roads stop short, the
    /// line runs on to the route, and the car leaving that line asks again with the roads loaded by then.
    static func plan(for found: WayBack, input: Input) -> RoutePlan? {
        let recovery = FetchedRoute(
            polyline: found.polyline, steps: found.steps, expectedTravelTime: found.expectedTravelTime,
            distance: found.distanceMeters, name: "", mkRoute: nil
        )
        guard recovery.polyline.count >= 2, let end = recovery.polyline.last else { return nil }
        let line = input.plan.polyline
        let cumulative = RouteGeometry.cumulativeDistances(line)
        let rejoin: Double
        switch found.reach {
        case .destination:
            return recovery.adhocPlan
        case .route(let along):
            rejoin = along
        case .towardRoute:
            guard let nearest = RouteGeometry.alongDistance(
                of: end, polyline: line, cumulative: cumulative,
                notBefore: input.event.distanceAlongRoute, expected: nil
            ) else { return nil }
            rejoin = nearest.along
        }
        guard let point = RouteGeometry.coordinate(atDistance: rejoin, polyline: line, cumulative: cumulative) else {
            return nil
        }
        return splicedPlan(
            recovery: recovery, onto: line, cumulative: cumulative,
            at: RejoinCandidate(coordinate: point, alongDistance: rejoin, kind: .lookAhead),
            steps: input.steps,
            alongs: input.steps.map {
                RouteGeometry.alongDistance(of: $0.coordinate, polyline: line, cumulative: cumulative)
            },
            expectedTravelTime: input.expectedTravelTime, kind: input.plan.kind
        )
    }

    static func splicedPlan(
        recovery: FetchedRoute,
        onto saved: [CLLocationCoordinate2D],
        cumulative: [Double],
        at candidate: RejoinCandidate,
        steps: [NavStep],
        alongs: [Double],
        expectedTravelTime: TimeInterval,
        kind: RoutePlan.Kind
    ) -> RoutePlan? {
        guard recovery.polyline.count >= 2, !saved.isEmpty else { return nil }

        let rawIndex = cumulative.firstIndex(where: { $0 >= candidate.alongDistance }) ?? (saved.count - 1)
        let rejoinIndex = min(max(0, rawIndex), saved.count - 1)
        let savedTail = Array(saved[rejoinIndex...])

        let recoverySteps = recovery.steps.filter {
            !$0.instruction.isEmpty && $0.maneuverSymbol != "flag.fill"
        }
        let savedTailSteps = zip(steps, alongs)
            .filter { $0.1 >= candidate.alongDistance }
            .map(\.0)

        let combined = recovery.polyline + savedTail
        let combinedSteps = recoverySteps + savedTailSteps
        guard combined.count >= 2, !combinedSteps.isEmpty else { return nil }

        let remaining = RouteRecoveryEngine.proratedRemainingETA(
            fromAlong: candidate.alongDistance,
            totalDistance: cumulative.last ?? 0,
            expectedTravelTime: expectedTravelTime
        )
        return RoutePlan(
            kind: kind,
            polyline: combined,
            steps: combinedSteps,
            expectedTravelTime: recovery.expectedTravelTime + remaining,
            mkRoute: nil
        )
    }
}

private extension OffRouteRecoveryController.Outcome {
    var unlessFailed: Self? {
        if case .failed = self { return nil }
        return self
    }
}

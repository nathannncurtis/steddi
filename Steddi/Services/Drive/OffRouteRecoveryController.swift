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
        /// The driver has passed up the turns given so far, so a way that goes straight on is worth a little time.
        var prefersStraight = false
        /// Pulling off at the start of a drive: nothing is said or counted.
        var isStart = false
        /// The driver chose this road just now, so earlier ways back passed up do not count against it.
        var isAskedFor = false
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
    /// Routes whose first turn comes too soon to make are asked for once more from here.
    static let lateLeadSeconds: Double = 11
    /// Extra tries, on top of the ones by the clock, come no closer together than this.
    static let extraTrySeconds: TimeInterval = 30
    static let extraTryMeters: Double = 536
    static let extraTryStandingSeconds: TimeInterval = 5
    static let failureLine = "Off route. Still looking for a way back."
    static let noSignalLine = "Off route. No signal here. Looking again when it returns."

    private let fetcher: RouteFetching
    private let speak: (String) -> Void
    private let haptic: (HapticEvent) -> Void
    private let now: () -> Date
    private let network: DriveNetwork

    private(set) var pendingEvent: OffRouteEvent?
    /// Where on the route the car last left it.
    private(set) var leftAt: Double?
    private(set) var isInFlight = false
    /// Changes with every new route, so a search for the old one cannot hold up or settle the next.
    private var flight = 0
    private(set) var failedAttempts = 0
    private(set) var rejoinTimes: [Date] = []
    private(set) var closed: [ClosedStretch] = []
    private var misses: [(place: CLLocationCoordinate2D, at: Date)] = []
    private var nextAttemptAt: Date?
    private var announcedFailure = false
    private var lastTry: (at: Date, networkReturns: Int, drivenMeters: Double?)?
    private var triedStanding = false
    private var clockSeenAt: Date?

    init(
        fetcher: RouteFetching,
        speak: @escaping (String) -> Void,
        haptic: @escaping (HapticEvent) -> Void,
        now: @escaping () -> Date,
        network: DriveNetwork = DriveNetwork()
    ) {
        self.fetcher = fetcher
        self.speak = speak
        self.haptic = haptic
        self.now = now
        self.network = network
    }

    /// A new engine: nothing pending, no backoff. `keepingBudget` holds the
    /// rejoin count across the legs of one trip.
    func reset(keepingBudget: Bool) {
        isInFlight = false
        flight += 1
        pendingEvent = nil
        failedAttempts = 0
        nextAttemptAt = nil
        announcedFailure = false
        lastTry = nil
        if !keepingBudget { rejoinTimes = [] }
    }

    /// What was closed today says nothing about the next drive.
    func forgetPlaces() {
        closed = []
        misses = []
    }

    /// After a stop, or back on the own road, earlier ways back passed up no longer count.
    func forgetMisses() {
        if !rejoinTimes.isEmpty { rejoinTimes = [] }
    }

    var hasGivenUp: Bool { RouteRecoveryEngine.budgetSpent(rejoinTimes: rejoinTimes, now: now()) }

    /// After the phone's clock is set back, the times kept so far would hold the next search until it catches up.
    private func noteClock() {
        let time = now()
        let last = clockSeenAt
        clockSeenAt = time
        guard let last, time < last else { return }
        let change = time.timeIntervalSince(last)
        nextAttemptAt = nextAttemptAt?.addingTimeInterval(change)
        if let tried = lastTry?.at { lastTry?.at = tried.addingTimeInterval(change) }
        rejoinTimes = rejoinTimes.map { $0.addingTimeInterval(change) }
        misses = misses.map { ($0.place, $0.at.addingTimeInterval(change)) }
    }

    func carMoved(to car: CLLocationCoordinate2D) {
        noteClock()
        for index in closed.indices.reversed() where closed[index].isOpened(by: car) { closed.remove(at: index) }
    }

    /// Leaving the route twice at one place means the road ahead of it is closed.
    private func noteMiss(_ event: OffRouteEvent, on route: [CLLocationCoordinate2D]) {
        let isRepeat = misses.contains {
            DriveGeometry.meters($0.place, event.coordinate) <= ClosedStretch.samePlaceMeters
                && now().timeIntervalSince($0.at) >= ClosedStretch.samePlaceSeconds
        }
        misses.append((event.coordinate, now()))
        guard isRepeat, let stretch = ClosedStretch(route: route, from: event.distanceAlongRoute) else { return }
        closed.append(stretch)
    }

    /// - Parameter route: the line that was left.
    func eventFired(_ event: OffRouteEvent, on route: [CLLocationCoordinate2D] = []) {
        noteClock()
        if pendingEvent == nil {
            noteMiss(event, on: route)
            failedAttempts = 0
            nextAttemptAt = nil
            announcedFailure = false
            lastTry = nil
        }
        pendingEvent = event
        leftAt = event.distanceAlongRoute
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

    /// Whether to look again before the clock says so: the connection is back, the car has come a
    /// good way, or it has just stopped somewhere with a signal.
    func isExtraTryDue(drivenMeters: Double, standingSeconds: TimeInterval) -> Bool {
        noteClock()
        if standingSeconds == 0 { triedStanding = false }
        guard pendingEvent != nil, !isInFlight, failedAttempts > 0, let lastTry else { return false }
        let driven = lastTry.drivenMeters ?? drivenMeters
        if lastTry.drivenMeters == nil { self.lastTry?.drivenMeters = drivenMeters }
        guard now().timeIntervalSince(lastTry.at) >= Self.extraTrySeconds else { return false }
        if network.returns() != lastTry.networkReturns || drivenMeters - driven >= Self.extraTryMeters { return true }
        guard !triedStanding, network.isConnected(), standingSeconds >= Self.extraTryStandingSeconds else { return false }
        triedStanding = true
        return true
    }

    /// Claims the single flight before the attempt's task starts running.
    func reserve() -> Bool {
        guard !isInFlight else { return false }
        isInFlight = true
        return true
    }

    func attempt(_ input: Input) async -> Outcome {
        guard input.isLive() else {
            isInFlight = false
            return .dropped
        }
        isInFlight = true
        let mine = flight
        lastTry = (now(), network.returns(), nil)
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
        guard mine == flight else { return .dropped }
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
        await search(input) { origin, isFarther in
            input.plan.isOwn
                ? await self.lookForOwnRoad(input, from: origin, isFarther: isFarther)
                : await self.lookForDestination(input, from: origin, alternates: true, as: Outcome.rerouted)
        }
    }

    private func outcomeOnPhone(_ input: Input) async -> Outcome? {
        guard let found = await input.wayBack() else { return nil }
        guard input.isLive(), input.isOffRoute() else { return .dropped }
        return Self.plan(for: found, input: input).map {
            .foundOnPhone($0, abandonedRouteID: input.plan.savedRouteID)
        }
    }

    private func settle(_ outcome: Outcome, input: Input) {
        if input.isStart { return }
        switch outcome {
        case .spliced(let plan, _), .foundOnPhone(let plan, _):
            // Passing up a turn there was hardly time for is not turning the road down.
            if plan.isOwn, !isLate(plan.steps, plan.polyline, input) { rejoinTimes.append(now()) }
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
                speak(network.isConnected() ? Self.failureLine : Self.noSignalLine)
            }
        case .dropped:
            if input.isLive(), !input.isOffRoute() { returnedToRoute() }
        }
    }

    private func missing(_ input: Input) -> Outcome {
        input.isLive() && input.isOffRoute() ? .failed : .dropped
    }

    /// The way onto another saved route, for a driver who asked for it. Nothing here counts as a
    /// deviation, and only a way that joins that route is an answer.
    func wayOver(_ input: Input) async -> RoutePlan? {
        let outcome = await search(input) { origin, isFarther in
            await self.lookForOwnRoad(input, from: origin, isFarther: isFarther)
        }
        guard case .spliced(let plan, _) = outcome else { return nil }
        return plan
    }

    private func isLate(_ steps: [NavStep], _ polyline: [CLLocationCoordinate2D], _ input: Input) -> Bool {
        RecoveryRules.isLate(
            steps: steps, polyline: polyline,
            car: input.position() ?? input.event.coordinate, speedMPS: input.event.speedMPS
        )
    }

    private func goesStraight(_ steps: [NavStep], _ polyline: [CLLocationCoordinate2D], _ input: Input) -> Bool {
        !input.prefersStraight || RecoveryRules.goesStraight(
            steps: steps, polyline: polyline,
            car: input.position() ?? input.event.coordinate, speedMPS: input.event.speedMPS
        )
    }

    // MARK: - Looking, and looking farther ahead

    private struct Look {
        let outcome: Outcome
        /// Every route that came back starts by turning the car around.
        var turnsBack = false
        /// Every route that came back has its first turn too close to make.
        var isLate = false
    }

    /// Asks from where the car is about to be. When nothing that comes back can be driven from
    /// there, asks once more from farther ahead, and waits no longer for that than for a first answer.
    private func search(
        _ input: Input, _ look: @escaping @MainActor (_ origin: CLLocationCoordinate2D, _ isFarther: Bool) async -> Look
    ) async -> Outcome {
        let near = await look(Self.leadOrigin(event: input.event, position: input.position()), false)
        guard near.turnsBack || near.isLate, let nearPlan = near.outcome.plan, let origin = Self.farOrigin(
            event: input.event, position: input.position(),
            seconds: near.isLate ? Self.lateLeadSeconds : Self.farLeadSeconds
        ) else { return near.outcome }
        let answer = await TimeLimit.value(within: Self.liveAnswerSeconds) { await look(origin, true) }
        guard input.isLive(), input.isOffRoute() else { return .dropped }
        guard let far = answer, !far.turnsBack, !far.isLate, let farPlan = far.outcome.plan else { return near.outcome }
        if !near.turnsBack, let soon = nearPlan.expectedTravelTime, let later = farPlan.expectedTravelTime,
           later > soon + RecoveryRules.latePenaltySeconds { return near.outcome }
        return far.outcome.beginning(at: input.position() ?? input.event.coordinate, course: input.event.courseDegrees)
    }

    // MARK: - The driver's own road

    private func lookForOwnRoad(
        _ input: Input, from origin: CLLocationCoordinate2D, isFarther: Bool
    ) async -> Look {
        let saved = input.plan.polyline
        guard saved.count >= 2 else { return Look(outcome: .failed) }
        func direct() async -> Look {
            await lookForDestination(input, from: origin, alternates: isFarther, as: Outcome.directToDestination)
        }
        if hasGivenUp, !input.isAskedFor { return await direct() }

        let cumulative = RouteGeometry.cumulativeDistances(saved)
        let total = cumulative.last ?? 0
        let alongs = input.steps.map {
            RouteGeometry.alongDistance(of: $0.coordinate, polyline: saved, cumulative: cumulative)
        }
        let legs = RouteRecoveryEngine.classifyLegs(steps: input.steps, alongDistances: alongs, totalDistance: total)
        let closedEnd = closedUntil(on: saved, cumulative: cumulative, after: input.event.distanceAlongRoute)
        var candidates: [RejoinCandidate] = []
        var fetched: [(Int, FetchedRoute)] = []
        for past in closedEnd == nil ? [0] : ClosedStretch.aimPastMeters {
            let aimed = RouteRecoveryEngine.rejoinCandidates(
                event: input.event, legs: legs, steps: input.steps, alongDistances: alongs,
                polyline: saved, totalDistance: total, notBefore: closedEnd.map { $0 + past } ?? 0
            )
            let answers = await routes(to: aimed, from: origin, preferences: input.preferences)
            guard input.isLive(), input.isOffRoute() else { return Look(outcome: .dropped) }
            guard !answers.isEmpty || fetched.isEmpty else { break }
            candidates = aimed
            fetched = answers
            let leadsPast = answers.contains { index, route in
                aimed[index].kind != .destination && !closed.contains { $0.isUsed(by: route.polyline) }
            }
            if leadsPast || aimed.allSatisfy({ $0.kind == .destination }) { break }
        }
        guard !candidates.isEmpty else { return await direct() }
        guard !fetched.isEmpty else { return Look(outcome: .failed) }

        let allowed = RecoveryRules.allowed(
            fetched, route: { $0.1 },
            whole: { option in
                let along = candidates[option.0].alongDistance
                let tail = saved[(cumulative.firstIndex { $0 >= along } ?? saved.count - 1)...]
                return ZoneCandidate(
                    coordinates: option.1.polyline + tail, duration: option.1.expectedTravelTime
                )
            },
            zones: input.zones, course: input.event.courseDegrees, closed: closed
        )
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
                beginsWithUTurn: route.beginsWithUTurn,
                isLate: isLate(route.steps, route.polyline, input),
                goesStraight: goesStraight(route.steps, route.polyline, input)
            )
        }
        let decision = RouteRecoveryEngine.choose(
            candidates: candidates, options: options, event: input.event,
            totalDistance: total, expectedTravelTime: input.expectedTravelTime
        )
        let outcome: Outcome
        if case .rejoin(let index) = decision,
           let route = allowed.first(where: { $0.0 == index })?.1,
           let plan = Self.splicedPlan(
               recovery: route, onto: saved, cumulative: cumulative, at: candidates[index],
               steps: input.steps, alongs: alongs,
               expectedTravelTime: input.expectedTravelTime, kind: input.plan.kind,
               lastTollMeters: input.plan.lastTollMeters
           ) {
            outcome = .spliced(plan, abandonedRouteID: input.plan.savedRouteID)
        } else if let route = allowed.first(where: { candidates[$0.0].kind == .destination })?.1 {
            outcome = .directToDestination(route.adhocPlan)
        } else {
            return await direct()
        }
        return Look(
            outcome: outcome,
            turnsBack: fetched.allSatisfy { $0.1.turnsBack(from: input.event.courseDegrees) },
            isLate: options.allSatisfy(\.isLate)
        )
    }

    private func routes(
        to candidates: [RejoinCandidate], from origin: CLLocationCoordinate2D, preferences: RoutePreferences
    ) async -> [(Int, FetchedRoute)] {
        let fetcher = self.fetcher
        return await withTaskGroup(of: (Int, FetchedRoute)?.self) { group in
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
    }

    /// Where the closed part of the road ahead ends, nil when none of it is closed or it is behind the car.
    func closedUntil(
        on line: [CLLocationCoordinate2D], cumulative: [Double], after along: Double
    ) -> Double? {
        closed.filter { $0.isUsed(by: line) }.compactMap { stretch in
            stretch.line.reversed().lazy.compactMap { point -> Double? in
                guard let spot = RouteGeometry.alongDistance(
                    of: point, polyline: line, cumulative: cumulative, notBefore: along, expected: nil
                ), spot.perpendicular <= 2 * ClosedStretch.onRoadMeters else { return nil }
                return spot.along
            }.first
        }.max()
    }

    // MARK: - The destination

    /// Back to a door the car has driven past. A turn around is taken only when nothing else is found.
    func wayToDoor(_ input: Input) async -> RoutePlan? {
        await search(input) { origin, _ in
            await self.lookForDestination(input, from: origin, alternates: true, as: Outcome.rerouted)
        }.plan
    }

    private func lookForDestination(
        _ input: Input, from origin: CLLocationCoordinate2D, alternates: Bool, as outcome: (RoutePlan) -> Outcome
    ) async -> Look {
        guard let destination = input.plan.destination else { return Look(outcome: missing(input)) }
        let routes = (try? await fetcher.routes(
            from: origin, to: destination, preferences: input.preferences,
            alternates: alternates || !input.zones.zones.isEmpty || !closed.isEmpty
        )) ?? []
        guard input.isLive(), input.isOffRoute() else { return Look(outcome: .dropped) }
        let course = input.event.courseDegrees
        guard let best = DriveRouteChoice.forReroute(
            routes, zones: input.zones, course: course, closed: closed,
            isLate: { self.isLate($0.steps, $0.polyline, input) },
            goesStraight: { self.goesStraight($0.steps, $0.polyline, input) }
        ) else { return Look(outcome: .failed) }
        return Look(
            outcome: outcome(best.adhocPlan),
            turnsBack: best.turnsBack(from: course),
            isLate: routes.allSatisfy { isLate($0.steps, $0.polyline, input) }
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
    static func farOrigin(
        event: OffRouteEvent, position: CLLocationCoordinate2D?, seconds: Double
    ) -> CLLocationCoordinate2D? {
        guard event.speedMPS > NavigationEngine.courseMinimumSpeedMPS, let course = event.courseDegrees else { return nil }
        return DriveGeometry.offset(
            position ?? event.coordinate,
            meters: max(farLeadMinimumMeters, event.speedMPS * seconds), bearingDegrees: course
        )
    }

    /// The whole route after a way back found on the phone. Where the cached roads stop short, the
    /// line runs on to the route, and the car leaving that line asks again with the roads loaded by then.
    static func plan(for found: WayBack, input: Input) -> RoutePlan? {
        let recovery = FetchedRoute(
            polyline: found.polyline, steps: found.steps, expectedTravelTime: found.expectedTravelTime,
            distance: found.distanceMeters, name: "", mkRoute: nil, lastTollMeters: found.lastTollMeters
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
            expectedTravelTime: input.expectedTravelTime, kind: input.plan.kind,
            lastTollMeters: input.plan.lastTollMeters
        )
    }

    /// - Parameter lastTollMeters: where the last toll road ends on the route being joined.
    static func splicedPlan(
        recovery: FetchedRoute,
        onto saved: [CLLocationCoordinate2D],
        cumulative: [Double],
        at candidate: RejoinCandidate,
        steps: [NavStep],
        alongs: [Double],
        expectedTravelTime: TimeInterval,
        kind: RoutePlan.Kind,
        lastTollMeters: Double? = nil
    ) -> RoutePlan? {
        guard recovery.polyline.count >= 2, !saved.isEmpty else { return nil }

        let rawIndex = cumulative.firstIndex(where: { $0 >= candidate.alongDistance }) ?? (saved.count - 1)
        let rejoinIndex = min(max(0, rawIndex), saved.count - 1)
        let savedTail = Array(saved[rejoinIndex...])

        let recoverySteps = recovery.steps.filter {
            !$0.instruction.isEmpty && $0.maneuverSymbol != "flag.fill"
        }
        let combined = recovery.polyline + savedTail
        let combinedSteps = recoverySteps + turns(
            after: candidate, on: saved, cumulative: cumulative, steps: steps, alongs: alongs,
            following: recoverySteps, line: recovery.polyline, combined: combined
        )
        guard combined.count >= 2, !combinedSteps.isEmpty else { return nil }

        let remaining = RouteRecoveryEngine.proratedRemainingETA(
            fromAlong: candidate.alongDistance,
            totalDistance: cumulative.last ?? 0,
            expectedTravelTime: expectedTravelTime
        )
        let tollAhead = lastTollMeters.flatMap {
            $0 > candidate.alongDistance
                ? (RouteGeometry.cumulativeDistances(recovery.polyline).last ?? 0) + $0 - candidate.alongDistance : nil
        }
        return RoutePlan(
            kind: kind,
            polyline: combined,
            steps: combinedSteps,
            expectedTravelTime: recovery.expectedTravelTime + remaining,
            mkRoute: nil,
            lastTollMeters: tollAhead ?? recovery.lastTollMeters
        )
    }
}

extension OffRouteRecoveryController {
    private static let joinMeters: Double = 30
    private static let joinLookMeters: Double = 60
    private static let sameCornerMeters: Double = 15
    private static let joinDegrees: Double = 45

    /// The route's turns from where a way back joins it. Its turn at that very place is right only for
    /// a car that comes along the route; one from another street gets the turn its own line makes there.
    private static func turns(
        after candidate: RejoinCandidate, on saved: [CLLocationCoordinate2D], cumulative: [Double],
        steps: [NavStep], alongs: [Double],
        following before: [NavStep], line: [CLLocationCoordinate2D], combined: [CLLocationCoordinate2D]
    ) -> [NavStep] {
        let join = candidate.alongDistance
        let tail = zip(steps, alongs).filter { $0.1 >= join }
        let asSaved = tail.map { $0.0 }
        let length = RouteGeometry.cumulativeDistances(line).last ?? 0
        let back = min(25, join)
        guard let end = line.last, DriveGeometry.meters(end, candidate.coordinate) <= joinMeters,
              back > 1, length > 1,
              let arriving = RouteGeometry.bearing(
                  atDistance: length, polyline: line, cumulative: RouteGeometry.cumulativeDistances(line),
                  lookAheadMeters: min(25, length)
              ),
              let along = RouteGeometry.bearing(
                  atDistance: join - back, polyline: saved, cumulative: cumulative, lookAheadMeters: back
              ),
              RouteGeometry.angularDifference(arriving, along) > joinDegrees else { return asSaved }

        let isArrival: (NavStep) -> Bool = { $0.maneuverSymbol == "flag.fill" }
        let replaced = tail.first { $0.1 <= join + joinMeters && !isArrival($0.0) }?.0
        let rest = tail.filter { $0.1 > join + joinMeters || isArrival($0.0) }.map { $0.0 }

        func isSaid(at place: CLLocationCoordinate2D) -> Bool {
            before.contains { DriveGeometry.meters($0.coordinate, place) <= sameCornerMeters }
        }
        if isSaid(at: end) { return rest }

        let whole = RouteGeometry.cumulativeDistances(combined)
        let from = max(0, length - joinLookMeters), to = min(whole.last ?? 0, length + joinLookMeters)
        func point(_ distance: Double) -> [CLLocationCoordinate2D] {
            RouteGeometry.coordinate(atDistance: distance, polyline: combined, cumulative: whole).map { [$0] } ?? []
        }
        let inside = zip(combined, whole).filter { $0.1 > from && $0.1 < to }.map { $0.0 }
        let corners = CustomRouteBuilder.buildSteps(from: point(from) + inside + point(to)).dropFirst().dropLast()
            .filter { DriveGeometry.meters($0.coordinate, end) <= joinMeters }
        guard let corner = corners.first(where: { !isSaid(at: $0.coordinate) }) else {
            if !corners.isEmpty { return asSaved }
            // Going straight onto a ramp still has to be said.
            let saysMore = replaced.map {
                let kind = $0.kind ?? ManeuverText.kind(of: $0.instruction, symbol: $0.maneuverSymbol)
                return [.rampOn, .merge, .exit, .fork, .roundabout].contains(kind)
            } ?? false
            return saysMore ? asSaved : rest
        }
        let road = replaced.flatMap { $0.roadAfter ?? ManeuverText.roadAfter($0.instruction) }
        let isUTurn = ManeuverText.kind(of: corner.instruction) == .uturn
        return [NavStep(
            instruction: isUTurn ? corner.instruction : road.map { "\(corner.instruction) onto \($0)" } ?? corner.instruction,
            distance: max(1, length - before.reduce(0) { $0 + $1.distance }),
            coordinate: corner.coordinate, maneuverSymbol: corner.maneuverSymbol
        )] + rest
    }
}

extension OffRouteRecoveryController.Outcome {
    fileprivate var unlessFailed: Self? {
        if case .failed = self { return nil }
        return self
    }

    /// A line from farther ahead begins seconds away from the car, which would count as off the route
    /// until it got there. The street in between is made part of it.
    fileprivate func beginning(at car: CLLocationCoordinate2D, course: Double?) -> Self {
        func led(_ plan: RoutePlan) -> RoutePlan {
            guard let first = plan.polyline.first, let course else { return plan }
            let meters = DriveGeometry.meters(car, first)
            guard meters > 1, RouteGeometry.angularDifference(
                RouteGeometry.bearing(from: car, to: first), course
            ) <= 45 else { return plan }
            var plan = plan
            plan.polyline.insert(car, at: 0)
            if let step = plan.steps.first { plan.steps[0] = step.lengthened(by: meters) }
            plan.lastTollMeters = plan.lastTollMeters.map { $0 + meters }
            return plan
        }
        switch self {
        case .spliced(let plan, let routeID): return .spliced(led(plan), abandonedRouteID: routeID)
        case .rerouted(let plan): return .rerouted(led(plan))
        case .directToDestination(let plan): return .directToDestination(led(plan))
        case .foundOnPhone, .failed, .dropped: return self
        }
    }

    var plan: RoutePlan? {
        switch self {
        case .spliced(let plan, _), .foundOnPhone(let plan, _), .rerouted(let plan), .directToDestination(let plan):
            return plan
        case .failed, .dropped:
            return nil
        }
    }
}

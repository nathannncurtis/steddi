import Foundation
import CoreLocation

struct WayBackRequest: Sendable {
    let coordinate: CLLocationCoordinate2D
    let speedMPS: Double
    let courseDegrees: Double?
    /// The matched road, when a matcher knows it. Without one the nearest road in the car's direction is used.
    var spot: RoadSpot?
    let route: [CLLocationCoordinate2D]
    let distanceAlongRoute: Double
    let expectedTravelTime: TimeInterval?
    var context = RoutingContext()
    /// Parts of the road that are closed today. Used only when nothing leads around them.
    var closed: [RoutedZone] = []
    /// The route is not joined again before this distance along it.
    var notBefore: Double = 0
    /// The driver has passed up enough ways back to the route, so the destination comes first.
    var goesDirect = false
}

struct WayBack: Sendable {
    enum Reach: Sendable, Equatable {
        /// Back on the saved route, this far along it.
        case route(distanceAlong: Double)
        case destination
        /// The cached roads run out first, this far short of the route.
        case towardRoute(metersShort: Double)
    }

    let reach: Reach
    let polyline: [CLLocationCoordinate2D]
    let steps: [NavStep]
    /// To the end of `polyline`, without traffic.
    let expectedTravelTime: TimeInterval
    let distanceMeters: Double
    let beginsWithUTurn: Bool
    /// Where the last toll road on it ends; nil when the saved roads show none.
    var lastTollMeters: Double?
}

/// Finds the way back after a missed turn from roads already on the phone.
@MainActor
final class OfflineRerouter {
    private let roads: CachedRoadProviding

    init(roads: CachedRoadProviding) {
        self.roads = roads
    }

    func wayBack(_ request: WayBackRequest) async -> WayBack? {
        guard let cached = await roads.cachedRoads(near: request.coordinate, along: request.route) else { return nil }
        let search = Task.detached(priority: .userInitiated) { WayBackSearch.find(request, in: cached) }
        return await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() }
    }
}

struct WayBackSearch {

    /// An ordinary miss takes one small search. The worst case is two small ones and three this large.
    static let maxSettledPerSearch = 50_000
    static let uTurnPenaltySeconds: Double = 600

    private static let nearHorizonMeters: Double = 4_000
    private static let farHorizonMeters: Double = 20_000
    private static let sampleMeters: Double = 40
    private static let longWayBackSeconds: Double = 240
    private static let leadSeconds: Double = 4
    /// Where the search begins when the first turn of the way back found is too close to make.
    private static let lateLeadSeconds: Double = 11
    private static let maxGoals = 32
    private static let maxFrontier = 48
    private static let movingSpeedMPS: Double = 3
    private static let unknownRoadSpeedMPS: Double = 10

    private let request: WayBackRequest
    private let roads: CachedRoads
    private let cost: SearchCost
    private let start: Start
    private let cumulative: [Double]

    private var graph: RoadGraph { roads.graph }
    private var totalDistance: Double { cumulative.last ?? 0 }

    static func find(
        _ request: WayBackRequest,
        in roads: CachedRoads,
        cost makeCost: (RoutingContext) -> SearchCost = WayBackSearch.standardCost
    ) -> WayBack? {
        guard request.route.count >= 2, !roads.graph.edges.isEmpty else { return nil }
        let near = find(request, in: roads, leadSeconds: leadSeconds, cost: makeCost)
        guard let near, !near.beginsWithUTurn, isLate(near, for: request),
              let far = find(request, in: roads, leadSeconds: lateLeadSeconds, cost: makeCost),
              !far.beginsWithUTurn, !isLate(far, for: request),
              seconds(of: far, for: request) <= seconds(of: near, for: request) + RecoveryRules.latePenaltySeconds
        else { return near }
        return far
    }

    /// Going forward through a zone comes before turning back.
    private static func find(
        _ request: WayBackRequest, in roads: CachedRoads, leadSeconds: Double,
        cost makeCost: (RoutingContext) -> SearchCost
    ) -> WayBack? {
        let cumulative = RouteGeometry.cumulativeDistances(request.route)
        let edge = carEdge(request, in: roads.graph)
        var turningBack: WayBack?
        for context in contexts(for: request, edge: edge, in: roads.graph) where !Task.isCancelled {
            let cost = makeCost(context)
            guard let start = Start(request, edge: edge, leadSeconds: leadSeconds, cost: cost, in: roads.graph) else {
                return nil
            }
            let search = WayBackSearch(
                request: request, roads: roads, cost: cost, start: start, cumulative: cumulative
            )
            guard let found = search.solve() else { continue }
            if !found.beginsWithUTurn { return found }
            turningBack = turningBack ?? found
        }
        return turningBack
    }

    private static func isLate(_ found: WayBack, for request: WayBackRequest) -> Bool {
        RecoveryRules.isLate(
            steps: found.steps, polyline: found.polyline, car: request.coordinate, speedMPS: request.speedMPS
        )
    }

    /// From the car to the destination, the part on the route at its usual speed.
    private static func seconds(of found: WayBack, for request: WayBackRequest) -> TimeInterval {
        let total = RouteGeometry.cumulativeDistances(request.route).last ?? 0
        switch found.reach {
        case .destination: return found.expectedTravelTime
        case .towardRoute(let short): return found.expectedTravelTime + short / unknownRoadSpeedMPS
        case .route(let along):
            let speed = request.expectedTravelTime.flatMap { $0 > 0 ? total / $0 : nil } ?? unknownRoadSpeedMPS
            return found.expectedTravelTime + max(0, total - along) / speed
        }
    }

    static func standardCost(_ context: RoutingContext) -> SearchCost {
        var weights = CostWeights.default
        weights.uTurnPenalty = uTurnPenaltySeconds
        return DefaultCostModel(weights: weights, context: context)
    }

    // MARK: - Where the car is

    /// The search begins a few seconds ahead of the car, on the road it will be on by then, so the
    /// first turn is one the driver can still make.
    private struct Start {
        let endpoint: SearchEndpoint
        var lead: [EdgeIndex] = []
        var startFraction: Double = 0
        var leadFraction: Double = 0

        init?(
            _ request: WayBackRequest, edge: (index: EdgeIndex, fraction: Double)?, leadSeconds: Double,
            cost: SearchCost, in graph: RoadGraph
        ) {
            guard let edge else {
                guard request.speedMPS < WayBackSearch.movingSpeedMPS else { return nil }
                endpoint = .coordinate(request.coordinate)
                return
            }
            var path = [edge.index]
            // Never the very end: an untrimmed first edge would be drawn from behind the car.
            let position = min(0.9999, max(0, edge.fraction))
            var fraction = position
            var meters = max(0, request.speedMPS) * leadSeconds
            let maxLeadEdges = 40
            while true {
                let length = graph.edges[Int(path[path.count - 1])].lengthMeters
                let left = length * (1 - fraction)
                if meters < left {
                    fraction += meters / length
                    break
                }
                meters -= left
                guard path.count < maxLeadEdges, meters > 0,
                      let next = WayBackSearch.roadAhead(of: path[path.count - 1], cost: cost, in: graph) else {
                    fraction = 1
                    break
                }
                path.append(next)
                fraction = 0
            }
            lead = path
            startFraction = position
            leadFraction = fraction
            endpoint = .continuing(edge: path[path.count - 1], fraction: fraction)
        }
    }

    private static func carEdge(_ request: WayBackRequest, in graph: RoadGraph) -> (index: EdgeIndex, fraction: Double)? {
        if let spot = request.spot, let edge = spot.edge(in: graph) { return (edge, spot.fraction) }
        guard request.speedMPS >= movingSpeedMPS, let course = request.courseDegrees,
              let snap = graph.snap(request.coordinate, heading: course, maxDistanceMeters: 40) else { return nil }
        return (snap.edge, snap.fraction)
    }

    /// The road a driver stays on through the next junction without being told anything, or nil
    /// when that is not clear.
    private static func roadAhead(of edge: EdgeIndex, cost: SearchCost, in graph: RoadGraph) -> EdgeIndex? {
        let incoming = graph.edges[Int(edge)]
        guard graph.nodes[Int(incoming.to)].barrier == .open else { return nil }
        let label = graph.label(of: edge)
        let ahead = graph.outEdgeRange(of: incoming.to).compactMap { out -> (edge: EdgeIndex, angle: Double, isSameRoad: Bool)? in
            let outgoing = graph.edges[Int(out)]
            let angle = abs(DefaultCostModel.signedTurnAngle(from: incoming, to: outgoing, in: graph))
            guard angle <= 45, !graph.isTurnBanned(from: edge, to: out),
                  cost.edgeCost(outgoing, in: graph).isFinite else { return nil }
            let other = graph.label(of: out)
            let isSameRoad = outgoing.osmWayID == incoming.osmWayID
                || (label?.name != nil && label?.name == other?.name)
                || (label?.ref != nil && label?.ref == other?.ref)
            return (edge: out, angle: angle, isSameRoad: isSameRoad)
        }
        let sameRoad = ahead.filter(\.isSameRoad)
        let choices = (sameRoad.isEmpty ? ahead : sameRoad).sorted { $0.angle < $1.angle }
        guard let straightest = choices.first else { return nil }
        if choices.count > 1, choices[1].angle - straightest.angle < 20 { return nil }
        // A ban spanning several roads is only obeyed by a search that starts before it.
        let rule = graph.restrictions.rootState(for: edge)
        guard graph.restrictions.advance(rule, from: edge, to: straightest.edge) == TurnRestrictions.noState else { return nil }
        return straightest.edge
    }

    /// The driver's zones as given, except that a zone the car is already inside becomes one to
    /// leave quickly. When the car's own road runs into a zone and nothing else leads forward, that
    /// zone too, then every zone, and last the closed parts of the road.
    private static func contexts(
        for request: WayBackRequest,
        edge: (index: EdgeIndex, fraction: Double)?,
        in graph: RoadGraph
    ) -> [RoutingContext] {
        func easing(_ context: RoutingContext, over geometry: ArraySlice<CLLocationCoordinate2D>) -> RoutingContext {
            var eased = context
            eased.softZones += context.hardZones.filter { $0.intersects(geometry) }
            eased.hardZones.removeAll { $0.intersects(geometry) }
            return eased
        }
        var shut = request.context
        shut.hardZones += request.closed
        let given = easing(shut, over: [request.coordinate])
        var steps = [given]
        if let edge { steps.append(easing(given, over: graph.geometry(of: edge.index))) }
        var through = given
        through.softZones += given.hardZones.filter { !request.closed.contains($0) }
        through.hardZones.removeAll { !request.closed.contains($0) }
        steps.append(through)
        // Slowed down by a zone, the way through it could still lose to turning back.
        through.softZones = request.context.softZones
        steps.append(through)
        var all = through
        all.softZones += through.hardZones
        all.hardZones = []
        steps.append(all)
        return steps.reduce(into: []) { kept, next in
            if !kept.contains(next) { kept.append(next) }
        }
    }

    // MARK: - Choosing

    private struct Rejoin {
        let result: SearchResult
        let distanceAlong: Double
    }

    private func solve() -> WayBack? {
        let floor = min(
            totalDistance,
            max(
                request.notBefore,
                max(0, request.distanceAlongRoute) + RouteRecoveryEngine.minForwardOffset(speedMPS: request.speedMPS)
            )
        )
        if request.goesDirect, let direct = directRoute(unlessSlowerThan: nil) {
            return wayBack(direct, reach: .destination)
        }
        let near = min(totalDistance, floor + max(Self.nearHorizonMeters, request.speedMPS * 150))
        let far = min(totalDistance, floor + Self.farHorizonMeters)

        var rejoin = bestRejoin(on: ahead(from: floor, to: near, spacing: Self.sampleMeters), attempts: 2)
        if far > near, (rejoin?.result.totalCost ?? .infinity) > Self.longWayBackSeconds {
            rejoin = bestRejoin(on: ahead(from: floor, to: far, spacing: Self.sampleMeters), attempts: 1) ?? rejoin
        }
        if let rejoin, rejoin.result.totalCost <= Self.longWayBackSeconds { return wayBack(rejoin) }

        let rest = ahead(from: floor, to: totalDistance, spacing: max(250, (totalDistance - floor) / 400))
        let viaRoute = rejoin.map { $0.result.totalCost + rest.secondsLeft(from: $0.distanceAlong) }
        if let rejoin, let viaRoute {
            let fromFloor = rest.secondsLeft(from: floor)
            let left = fromFloor * (totalDistance - max(0, request.distanceAlongRoute)) / max(1, totalDistance - floor)
            if RouteRecoveryEngine.keepsRoute(addedSeconds: viaRoute - left, left: left) { return wayBack(rejoin) }
        }
        if let direct = directRoute(unlessSlowerThan: viaRoute) {
            return wayBack(direct, reach: .destination)
        }
        if let rejoin { return wayBack(rejoin) }
        return towardRoute(rest)
    }

    private func ahead(from start: Double, to end: Double, spacing: Double) -> RouteAhead {
        let expected = request.expectedTravelTime.flatMap { $0 > 0 ? totalDistance / $0 : nil }
        return RouteAhead(
            route: request.route, cumulative: cumulative, from: start, to: end,
            spacing: spacing, expectedSpeedMPS: expected, in: graph
        )
    }

    private func search(to goal: SearchEndpoint, below ceiling: Double = .infinity) -> SearchResult? {
        let result = AStarSearch(maxSettledStates: Self.maxSettledPerSearch, maxTotalCost: ceiling)
            .search(from: start.endpoint, to: goal, in: graph, cost: cost)
        guard let result, !result.edgePath.isEmpty else { return nil }
        return result
    }

    private func bestRejoin(on ahead: RouteAhead, attempts: Int) -> Rejoin? {
        var runs: [EdgeIndex: Int] = [:]
        for (index, run) in ahead.runs.enumerated() where runs[run.edge] == nil { runs[run.edge] = index }
        var goals = Self.thinned(runs.values.sorted(), to: Self.maxGoals).compactMap { index -> SearchGoal? in
            let run = ahead.runs[index]
            return run.landings.last.map {
                SearchGoal(
                    edge: run.edge, fraction: $0.fraction, coordinate: $0.snapped, onwardCost: $0.point.secondsLeft
                )
            }
        }
        for _ in 0..<attempts {
            guard !goals.isEmpty, let found = search(to: .anyOf(goals)), let last = found.edgePath.last else { return nil }
            if let rejoin = firstLanding(of: found, on: ahead, runs: runs) { return rejoin }
            goals.removeAll { $0.edge == last }
        }
        return nil
    }

    /// Ends the way back where it first meets the route for good, rather than at the goal the
    /// search happened to finish on.
    private func firstLanding(of found: SearchResult, on ahead: RouteAhead, runs: [EdgeIndex: Int]) -> Rejoin? {
        let path = found.edgePath
        guard let last = path.last, let lastRun = runs[last],
              let goal = ahead.runs[lastRun].landings.last else { return nil }
        var first = path.count - 1
        while first > 0, let previous = runs[path[first - 1]], let current = runs[path[first]], previous < current {
            first -= 1
        }
        for index in first..<path.count {
            guard let run = runs[path[index]] else { continue }
            let entered = index == 0 ? found.startFraction : 0
            let length = graph.edges[Int(path[index])].lengthMeters
            let landings = ahead.runs[run].landings.filter { $0.fraction >= entered }
            guard let landing = landings.first(where: { ($0.fraction - entered) * length >= 25 }) ?? landings.last,
                  staysLegal(Array(path[...index]), onto: ahead.runs[run...].map(\.edge)) else { continue }
            return Rejoin(
                result: SearchResult(
                    nodePath: Array(found.nodePath.prefix(index + 2)),
                    edgePath: Array(path[...index]),
                    totalCost: max(0, found.totalCost - (landing.point.secondsLeft - goal.point.secondsLeft)),
                    startFraction: found.startFraction,
                    endFraction: landing.fraction
                ),
                distanceAlong: landing.point.distanceAlong
            )
        }
        return nil
    }

    /// A ban can span several roads, so joining the route may make its next turn illegal.
    private func staysLegal(_ path: [EdgeIndex], onto route: [EdgeIndex]) -> Bool {
        guard let joined = route.first else { return true }
        var onward: [EdgeIndex] = []
        var end = graph.edges[Int(joined)].to
        for edge in route.dropFirst().prefix(4) {
            guard graph.edges[Int(edge)].from == end else { break }
            onward.append(edge)
            end = graph.edges[Int(edge)].to
        }
        return isAllowed(path + onward) || !isAllowed([joined] + onward)
    }

    private func isAllowed(_ path: [EdgeIndex]) -> Bool {
        guard let first = path.first else { return true }
        let restrictions = graph.restrictions
        var state = restrictions.rootState(for: first)
        for (edge, next) in zip(path, path.dropFirst()) {
            guard let following = restrictions.advance(state, from: edge, to: next) else { return false }
            state = following >= 0 ? following : restrictions.rootState(for: next)
        }
        return true
    }

    private func directRoute(unlessSlowerThan seconds: Double?) -> SearchResult? {
        guard let destination = request.route.last, roads.covers(destination) else { return nil }
        return search(to: .coordinate(destination), below: seconds ?? .infinity)
    }

    // MARK: - Roads that run out

    private func towardRoute(_ rest: RouteAhead) -> WayBack? {
        let targets = Self.thinned(rest.points, to: 48)
        guard !targets.isEmpty else { return nil }
        func onward(_ coordinate: CLLocationCoordinate2D) -> Double {
            targets.map {
                RouteGeometry.haversineDistance(from: coordinate, to: $0.coordinate) / Self.unknownRoadSpeedMPS + $0.secondsLeft
            }.min() ?? .infinity
        }
        var frontier: [SearchGoal] = []
        for (index, node) in graph.nodes.enumerated() where node.edgeCount <= 1 && !roads.covers(node.coordinate) {
            frontier.append(SearchGoal(
                node: NodeIndex(index), coordinate: node.coordinate, onwardCost: onward(node.coordinate)
            ))
        }
        frontier.sort { $0.onwardCost < $1.onwardCost }
        guard !frontier.isEmpty, let found = search(to: .anyOf(Array(frontier.prefix(Self.maxFrontier)))),
              let end = found.nodePath.last else { return nil }
        let coordinate = graph.nodes[Int(end)].coordinate
        let short = targets.map { RouteGeometry.haversineDistance(from: coordinate, to: $0.coordinate) }.min() ?? 0
        return wayBack(found, reach: .towardRoute(metersShort: short))
    }

    /// All of the first half of the allowance, then an even spread of the rest, always with the last.
    private static func thinned<Item>(_ items: [Item], to limit: Int) -> [Item] {
        guard items.count > limit else { return items }
        let kept = limit / 2
        let rest = items.count - 1 - kept
        let others = limit - kept
        return Array(items.prefix(kept)) + (1...others).map { items[kept + rest * $0 / others] }
    }

    // MARK: - Result

    private func wayBack(_ rejoin: Rejoin) -> WayBack? {
        wayBack(rejoin.result, reach: .route(distanceAlong: rejoin.distanceAlong))
    }

    private func wayBack(_ found: SearchResult, reach: WayBack.Reach) -> WayBack? {
        let turnsBackMidBlock = start.leadFraction < 1 && start.lead.last.map { $0 != found.edgePath[0] } ?? false
        var full = found
        var leadLine: [CLLocationCoordinate2D] = []
        var leadSeconds = 0.0
        if let ahead = start.lead.last {
            let nodes = start.lead.map { graph.edges[Int($0)].from } + [graph.edges[Int(ahead)].to]
            if turnsBackMidBlock {
                let lead = SearchResult(
                    nodePath: nodes, edgePath: start.lead, totalCost: 0,
                    startFraction: start.startFraction, endFraction: start.leadFraction
                )
                leadLine = StepSynthesizer.stitchedPolyline(lead, in: graph)
                leadSeconds = StepSynthesizer.freeFlowSeconds(lead, in: graph) + Self.uTurnDelaySeconds
            } else {
                let joined = start.leadFraction < 1 ? Array(start.lead.dropLast()) : start.lead
                full = SearchResult(
                    nodePath: joined.map { graph.edges[Int($0)].from } + found.nodePath,
                    edgePath: joined + found.edgePath,
                    totalCost: found.totalCost,
                    startFraction: start.startFraction,
                    endFraction: found.endFraction
                )
            }
        }

        guard let synthesis = StepSynthesizer.synthesize(full, in: graph) else { return nil }
        var steps = synthesis.steps
        if reach != .destination { steps.removeAll { $0.maneuverSymbol == "flag.fill" } }
        if turnsBackMidBlock, let first = steps.first {
            let instruction = "Make a U-turn"
            steps[0] = NavStep(
                instruction: instruction, distance: RouteGeometry.cumulativeDistances(leadLine).last ?? 0,
                coordinate: first.coordinate,
                maneuverSymbol: ManeuverText.symbol(kind: .uturn, side: .none),
                kind: .uturn, side: ManeuverSide.none, roadAfter: first.roadAfter
            )
        }
        let polyline: [CLLocationCoordinate2D] = Array(leadLine.dropLast()) + synthesis.coordinates
        return WayBack(
            reach: reach,
            polyline: polyline,
            steps: Self.clearOfStart(steps, on: polyline),
            expectedTravelTime: leadSeconds + synthesis.freeFlowSeconds + LegSearch.delaySeconds([full], in: graph),
            distanceMeters: RouteGeometry.cumulativeDistances(polyline).last ?? 0,
            beginsWithUTurn: turnsBackMidBlock || steps.prefix(2).contains { $0.instruction == "Make a U-turn" },
            lastTollMeters: StepSynthesizer.lastTollMeters(full, in: graph).map {
                $0 + (RouteGeometry.cumulativeDistances(leadLine).last ?? 0)
            }
        )
    }

    private static let uTurnDelaySeconds: Double = 45
    private static let firstTurnMeters: Double = 5

    /// Guidance drops a turn on top of the route's start, which is where a stopped car's first one
    /// can be, so that turn is placed a few meters along.
    static func clearOfStart(_ steps: [NavStep], on line: [CLLocationCoordinate2D]) -> [NavStep] {
        func kind(_ step: NavStep) -> ManeuverKind {
            step.kind ?? ManeuverText.kind(of: step.instruction, symbol: step.maneuverSymbol)
        }
        guard let index = steps.firstIndex(where: { kind($0) != .depart }), kind(steps[index]) != .arrive else {
            return steps
        }
        let cumulative = RouteGeometry.cumulativeDistances(line)
        let along = steps[...index].reduce(0) { $0 + $1.distance }
        let isLast = index + 1 == steps.count
        let next = isLast ? cumulative.last ?? 0 : along + steps[index + 1].distance
        let target = min(firstTurnMeters, (along + next) / 2)
        guard target > along,
              let coordinate = RouteGeometry.coordinate(atDistance: target, polyline: line, cumulative: cumulative)
        else { return steps }
        var moved = steps
        moved[index] = steps[index].lengthened(by: target - along).moved(to: coordinate)
        if !isLast { moved[index + 1] = steps[index + 1].lengthened(by: along - target) }
        return moved
    }
}

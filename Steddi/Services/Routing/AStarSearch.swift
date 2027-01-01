import Foundation
import CoreLocation

enum SearchEndpoint: Sendable {
    case node(NodeIndex)
    case coordinate(CLLocationCoordinate2D, heading: Double?)
    /// Already driving `edge`, this fraction of the way along it.
    case continuing(edge: EdgeIndex, fraction: Double)
    /// Whichever goal makes the drive to it plus its onward cost the least.
    case anyOf([SearchGoal])

    static func coordinate(_ c: CLLocationCoordinate2D) -> SearchEndpoint {
        .coordinate(c, heading: nil)
    }
}

/// A place a search may finish: partway along `edge` in its direction, or at `node`.
struct SearchGoal: Sendable {
    var edge: EdgeIndex = -1
    var fraction: Double = 0
    var node: NodeIndex = -1
    let coordinate: CLLocationCoordinate2D
    let onwardCost: Double
}

struct SearchResult: Sendable, Equatable {
    let nodePath: [NodeIndex]
    let edgePath: [EdgeIndex]
    let totalCost: Double
    let startFraction: Double
    let endFraction: Double
}

protocol SearchCost: Sendable {
    func edgeCost(_ edge: GraphEdge, in graph: RoadGraph) -> Double
    func turnCost(from incoming: GraphEdge?, to outgoing: GraphEdge, at node: GraphNode, in graph: RoadGraph) -> Double
    func heuristic(from coordinate: CLLocationCoordinate2D, to target: CLLocationCoordinate2D, in graph: RoadGraph) -> Double
}

struct TravelTimeCost: SearchCost {
    init() {}

    func edgeCost(_ edge: GraphEdge, in graph: RoadGraph) -> Double {
        let speed = Double(edge.freeFlowSpeedMPS)
        guard speed > 0 else { return .infinity }
        return Double(edge.lengthMeters) / speed
    }

    func turnCost(from incoming: GraphEdge?, to outgoing: GraphEdge, at node: GraphNode, in graph: RoadGraph) -> Double {
        0
    }

    func heuristic(from coordinate: CLLocationCoordinate2D, to target: CLLocationCoordinate2D, in graph: RoadGraph) -> Double {
        let maxSpeed = Double(graph.graphMaxSpeedMPS)
        guard maxSpeed > 0 else { return 0 }
        return RouteGeometry.haversineDistance(from: coordinate, to: target) / maxSpeed
    }
}

protocol PathSearch {
    func search(
        from origin: SearchEndpoint,
        to destination: SearchEndpoint,
        in graph: RoadGraph,
        cost: SearchCost
    ) -> SearchResult?
}

struct AStarSearch: PathSearch {

    /// Seconds of detour worth accepting to begin or end one meter closer to the pin.
    static let endpointSecondsPerMeter: Double = 2

    var snapMaxDistanceMeters: Double = 200
    /// Past this many settled states the best arrival found so far is the answer.
    var maxSettledStates: Int
    /// Arrivals whose cost plus onward cost reaches this are not worth finding.
    var maxTotalCost: Double
    private static let settledPerCancelCheck = 1_024

    init(
        snapMaxDistanceMeters: Double = 200,
        maxSettledStates: Int = .max,
        maxTotalCost: Double = .infinity
    ) {
        self.snapMaxDistanceMeters = snapMaxDistanceMeters
        self.maxSettledStates = maxSettledStates
        self.maxTotalCost = maxTotalCost
    }

    func search(
        from origin: SearchEndpoint,
        to destination: SearchEndpoint,
        in graph: RoadGraph,
        cost: SearchCost
    ) -> SearchResult? {
        guard !graph.nodes.isEmpty else { return nil }

        let originPlaces = places(for: origin, in: graph)
        let goalPlaces = places(for: destination, in: graph)
        guard !originPlaces.isEmpty, !goalPlaces.isEmpty else { return nil }

        var costs = StepCosts(graph: graph, cost: cost, origin: originPlaces, goal: goalPlaces)
        let entries = originPlaces.flatMap { startEntries(at: $0, in: graph, cost: cost, costs: costs) }
        let arrivals = goalPlaces.compactMap { goalArrival(at: $0, in: graph, costs: costs) }
        guard !entries.isEmpty, let firstArrival = arrivals.first else { return nil }

        let target = firstArrival.coordinate
        let targetSpread = arrivals.map { cost.heuristic(from: target, to: $0.coordinate, in: graph) }.max() ?? 0
        var targets = [(coordinate: target, cost: -targetSpread)]
        if case .anyOf = destination { targets = arrivals.map { (coordinate: $0.coordinate, cost: $0.penalty) } }
        var remainingByNode = [Double](repeating: .nan, count: graph.nodes.count)
        func remaining(from node: NodeIndex) -> Double {
            let known = remainingByNode[Int(node)]
            if !known.isNaN { return known }
            let coordinate = graph.nodes[Int(node)].coordinate
            var least = Double.infinity
            for target in targets {
                least = min(least, cost.heuristic(from: coordinate, to: target.coordinate, in: graph) + target.cost)
            }
            remainingByNode[Int(node)] = max(0, least)
            return max(0, least)
        }

        var arrivalsByNode: [NodeIndex: [Arrival]] = [:]
        for arrival in arrivals { arrivalsByNode[arrival.node, default: []].append(arrival) }

        // States below edgeCount are edges; the rest are edges reached partway through a banned sequence.
        let restrictions = graph.restrictions
        let edgeCount = graph.edges.count
        let stateCount = edgeCount + restrictions.states.count
        var gScore = [Double](repeating: .infinity, count: stateCount)
        var cameFrom = [Int32](repeating: -1, count: stateCount)
        var closed = [Bool](repeating: false, count: stateCount)
        var rootEntry: [Int: Int] = [:]
        var heap = BinaryHeap<Double>(minimumCapacity: stateCount)

        func edge(of state: Int) -> EdgeIndex {
            state < edgeCount ? EdgeIndex(state) : restrictions.states[state - edgeCount].edge
        }

        /// Turn cost and following state, or nil when the move is banned or impassable.
        func move(from incoming: EdgeIndex, rule: Int32, at node: NodeIndex, to out: EdgeIndex) -> (cost: Double, state: Int)? {
            var state = Int(out)
            if incoming >= 0, rule >= 0 {
                guard let next = restrictions.advance(rule, from: incoming, to: out) else { return nil }
                if next >= 0 { state = edgeCount + Int(next) }
            }
            let turn = cost.turnCost(
                from: incoming >= 0 ? graph.edges[Int(incoming)] : nil,
                to: graph.edges[Int(out)], at: graph.nodes[Int(node)], in: graph
            )
            guard turn.isFinite else { return nil }
            return (cost: turn, state: state)
        }

        var best: Best?
        func offer(_ candidate: Best) {
            if candidate.total < (best?.total ?? .infinity) { best = candidate }
        }

        func arrive(state: Int, entry: Int, incoming: EdgeIndex, rule: Int32, g: Double, at node: NodeIndex) {
            for arrival in arrivalsByNode[node] ?? [] {
                var total = g + arrival.penalty
                if arrival.trailingEdge >= 0 {
                    guard incoming < 0 || graph.nodes[Int(node)].barrier != .blocked,
                          costs.step(from: incoming, to: arrival.trailingEdge).isFinite,
                          let turn = move(from: incoming, rule: rule, at: node, to: arrival.trailingEdge) else { continue }
                    total += arrival.trailingCost + turn.cost
                }
                offer(Best(total: total, state: state, entry: entry, arrival: arrival, isDirect: false))
            }
        }

        func relax(_ state: Int, g: Double, from previous: Int32, entry: Int?) {
            guard !closed[state], g < gScore[state] else { return }
            let priority = g + remaining(from: graph.edges[Int(edge(of: state))].to)
            guard priority < maxTotalCost else { return }
            gScore[state] = g
            cameFrom[state] = previous
            rootEntry[state] = entry
            heap.push(state, priority: priority)
        }

        func expand(from incoming: EdgeIndex, rule: Int32, at node: NodeIndex, g: Double, previous: Int32, entry: Int?) {
            let isShut = incoming >= 0 && graph.nodes[Int(node)].barrier == .blocked
            let wayBack = isShut ? CorridorValidator.reverseTwin(of: incoming, in: graph) : nil
            for out in graph.outEdgeRange(of: node) where !isShut || out == wayBack {
                let step = costs.step(from: incoming, to: out)
                guard step.isFinite, let turn = move(from: incoming, rule: rule, at: node, to: out) else { continue }
                relax(turn.state, g: g + step + turn.cost, from: previous, entry: entry)
            }
        }

        for (index, entry) in entries.enumerated() {
            if entry.viaEdge >= 0 {
                for arrival in arrivals
                where arrival.trailingEdge == entry.viaEdge && entry.startFraction <= arrival.endFraction {
                    let full = costs.open(entry.viaEdge)
                    let total = entry.base + full * (arrival.endFraction - entry.startFraction) + arrival.penalty
                    offer(Best(total: total, state: -1, entry: index, arrival: arrival, isDirect: true))
                }
                relax(Int(entry.viaEdge), g: entry.g, from: -1, entry: index)
            } else {
                let rule = entry.incoming >= 0 ? restrictions.rootState(for: entry.incoming) : TurnRestrictions.noState
                arrive(state: -1, entry: index, incoming: entry.incoming, rule: rule, g: entry.g, at: entry.node)
                expand(from: entry.incoming, rule: rule, at: entry.node, g: entry.g, previous: -1, entry: index)
            }
        }

        var settled = 0
        while settled < maxSettledStates, let popped = heap.popMin() {
            settled += 1
            if settled % Self.settledPerCancelCheck == 0, Task.isCancelled { return nil }
            if popped.priority >= (best?.total ?? .infinity) { break }
            let state = popped.id
            closed[state] = true

            let current = edge(of: state)
            let rule = state < edgeCount ? restrictions.rootState(for: current) : Int32(state - edgeCount)
            let node = graph.edges[Int(current)].to
            arrive(state: state, entry: -1, incoming: current, rule: rule, g: gScore[state], at: node)
            guard graph.nodes[Int(node)].barrier != .blocked else { continue }
            expand(from: current, rule: rule, at: node, g: gScore[state], previous: Int32(state), entry: nil)
        }

        guard let winner = best, winner.total < maxTotalCost else { return nil }
        if winner.isDirect {
            let entry = entries[winner.entry]
            let direct = graph.edges[Int(entry.viaEdge)]
            return SearchResult(
                nodePath: [direct.from, direct.to],
                edgePath: [entry.viaEdge],
                totalCost: winner.total - entry.penalty - winner.arrival.penalty,
                startFraction: entry.startFraction,
                endFraction: winner.arrival.endFraction
            )
        }

        var edgePath: [EdgeIndex] = []
        var entryIndex = winner.entry
        var state = winner.state
        while state >= 0 {
            edgePath.append(edge(of: state))
            if cameFrom[state] < 0 { entryIndex = rootEntry[state] ?? entryIndex }
            state = Int(cameFrom[state])
        }
        edgePath.reverse()
        var nodePath = edgePath.map { graph.edges[Int($0)].from }
        nodePath.append(winner.arrival.node)
        if winner.arrival.trailingEdge >= 0 {
            edgePath.append(winner.arrival.trailingEdge)
            nodePath.append(graph.edges[Int(winner.arrival.trailingEdge)].to)
        }
        let entry = entries[entryIndex]
        return SearchResult(
            nodePath: nodePath,
            edgePath: edgePath,
            totalCost: winner.total - entry.penalty - winner.arrival.penalty,
            startFraction: entry.startFraction,
            endFraction: winner.arrival.endFraction
        )
    }

    // MARK: - Endpoints

    private struct Best {
        let total: Double
        let state: Int
        let entry: Int
        let arrival: Arrival
        let isDirect: Bool
    }

    /// Somewhere on the graph a leg can begin or end. `edge` is -1 for a bare node.
    fileprivate struct Place {
        let edge: EdgeIndex
        let fraction: Double
        let node: NodeIndex
        let coordinate: CLLocationCoordinate2D
        let penalty: Double
        let isContinuing: Bool
    }

    private struct Entry {
        let node: NodeIndex
        let viaEdge: EdgeIndex
        let startFraction: Double
        let incoming: EdgeIndex
        let base: Double
        let g: Double
        let penalty: Double
    }

    private struct Arrival {
        let node: NodeIndex
        let trailingEdge: EdgeIndex
        let endFraction: Double
        let trailingCost: Double
        let penalty: Double
        let coordinate: CLLocationCoordinate2D
    }

    private static let atNodeTolerance = 1e-9

    private func places(for endpoint: SearchEndpoint, in graph: RoadGraph) -> [Place] {
        switch endpoint {
        case .node(let node):
            guard node >= 0, Int(node) < graph.nodes.count else { return [] }
            return [Place(
                edge: -1, fraction: 0, node: node, coordinate: graph.nodes[Int(node)].coordinate,
                penalty: 0, isContinuing: false
            )]
        case .coordinate(let coordinate, let heading):
            let snaps = graph.endpointCandidates(
                near: coordinate, heading: heading, maxDistanceMeters: snapMaxDistanceMeters
            )
            let nearest = snaps.first?.distanceMeters ?? 0
            return snaps.map { snap in
                Place(
                    edge: snap.edge, fraction: snap.fraction, node: graph.edges[Int(snap.edge)].from,
                    coordinate: snap.snapped,
                    penalty: (snap.distanceMeters - nearest) * Self.endpointSecondsPerMeter,
                    isContinuing: false
                )
            }
        case .continuing(let edge, let fraction):
            guard edge >= 0, Int(edge) < graph.edges.count else { return [] }
            let to = graph.edges[Int(edge)].to
            return [Place(
                edge: edge, fraction: min(1, max(0, fraction)), node: to,
                coordinate: graph.nodes[Int(to)].coordinate, penalty: 0, isContinuing: true
            )]
        case .anyOf(let goals):
            // Kept off the ends of the edge, where a goal would count as reached from any road.
            let endGap = 1e-6
            return goals.compactMap { goal in
                if goal.edge >= 0, Int(goal.edge) < graph.edges.count {
                    return Place(
                        edge: goal.edge, fraction: min(1 - endGap, max(endGap, goal.fraction)),
                        node: graph.edges[Int(goal.edge)].from, coordinate: goal.coordinate,
                        penalty: goal.onwardCost, isContinuing: false
                    )
                }
                guard goal.node >= 0, Int(goal.node) < graph.nodes.count else { return nil }
                return Place(
                    edge: -1, fraction: 0, node: goal.node, coordinate: goal.coordinate,
                    penalty: goal.onwardCost, isContinuing: false
                )
            }
        }
    }

    private func startEntries(at place: Place, in graph: RoadGraph, cost: SearchCost, costs: StepCosts) -> [Entry] {
        func atNode(_ node: NodeIndex, incoming: EdgeIndex = -1) -> Entry {
            Entry(
                node: node, viaEdge: -1, startFraction: 0, incoming: incoming,
                base: place.penalty, g: place.penalty, penalty: place.penalty
            )
        }
        func partway(_ edge: EdgeIndex, _ fraction: Double, charge: Double = 0) -> Entry? {
            let full = costs.open(edge)
            guard full.isFinite, charge.isFinite else { return nil }
            let base = place.penalty + charge
            return Entry(
                node: graph.edges[Int(edge)].to, viaEdge: edge, startFraction: fraction, incoming: -1,
                base: base, g: base + full * (1 - fraction), penalty: place.penalty
            )
        }

        guard place.edge >= 0 else { return [atNode(place.node)] }
        let edge = graph.edges[Int(place.edge)]
        if place.fraction >= 1 - Self.atNodeTolerance {
            return [atNode(edge.to, incoming: place.isContinuing ? place.edge : -1)]
        }
        if place.fraction <= Self.atNodeTolerance, !place.isContinuing { return [atNode(edge.from)] }

        var entries = [partway(place.edge, place.fraction)]
        if place.isContinuing, let reverse = CorridorValidator.reverseTwin(of: place.edge, in: graph) {
            let turn = cost.turnCost(
                from: edge, to: graph.edges[Int(reverse)], at: graph.nodes[Int(edge.to)], in: graph
            )
            entries.append(partway(reverse, 1 - place.fraction, charge: turn))
        }
        return entries.compactMap { $0 }
    }

    private func goalArrival(at place: Place, in graph: RoadGraph, costs: StepCosts) -> Arrival? {
        func atNode(_ node: NodeIndex) -> Arrival {
            Arrival(
                node: node, trailingEdge: -1, endFraction: 1, trailingCost: 0,
                penalty: place.penalty, coordinate: graph.nodes[Int(node)].coordinate
            )
        }
        guard place.edge >= 0 else { return atNode(place.node) }
        let edge = graph.edges[Int(place.edge)]
        if place.fraction <= Self.atNodeTolerance { return atNode(edge.from) }
        if place.fraction >= 1 - Self.atNodeTolerance { return atNode(edge.to) }
        let full = costs.open(place.edge)
        guard full.isFinite else { return nil }
        return Arrival(
            node: edge.from, trailingEdge: place.edge, endFraction: place.fraction,
            trailingCost: full * place.fraction, penalty: place.penalty, coordinate: place.coordinate
        )
    }

    // MARK: - Step costs

    /// Edge costs, each worked out once per search. Private and destination-only roads open up
    /// for the first stretch out of the origin and the last stretch into the destination.
    private struct StepCosts {
        let graph: RoadGraph
        let cost: SearchCost
        private var known: [Double]
        private let originStretch: Set<EdgeIndex>
        private let goalStretch: Set<EdgeIndex>

        init(graph: RoadGraph, cost: SearchCost, origin: [Place], goal: [Place]) {
            self.graph = graph
            self.cost = cost
            known = [Double](repeating: .nan, count: graph.edges.count)
            let originSeeds = Self.limitedEdges(origin, in: graph)
            let goalSeeds = Self.limitedEdges(goal, in: graph)
            if originSeeds.isEmpty && goalSeeds.isEmpty {
                originStretch = []
                goalStretch = []
            } else {
                var limitedAtNode: [NodeIndex: [EdgeIndex]] = [:]
                for (index, edge) in graph.edges.enumerated() where Self.isLimited(edge) {
                    limitedAtNode[edge.from, default: []].append(EdgeIndex(index))
                    limitedAtNode[edge.to, default: []].append(EdgeIndex(index))
                }
                originStretch = Self.connected(to: originSeeds, through: limitedAtNode, in: graph)
                goalStretch = Self.connected(to: goalSeeds, through: limitedAtNode, in: graph)
            }
        }

        private static func isLimited(_ edge: GraphEdge) -> Bool {
            !edge.attrs.isDisjoint(with: .limitedAccess)
        }

        private static func limitedEdges(_ places: [Place], in graph: RoadGraph) -> [EdgeIndex] {
            places.map(\.edge).filter { $0 >= 0 && isLimited(graph.edges[Int($0)]) }
        }

        private static func connected(
            to seeds: [EdgeIndex],
            through limitedAtNode: [NodeIndex: [EdgeIndex]],
            in graph: RoadGraph
        ) -> Set<EdgeIndex> {
            let maxEdges = 2_000
            var found = Set(seeds)
            var pending = seeds
            while let next = pending.popLast(), found.count < maxEdges {
                let edge = graph.edges[Int(next)]
                for node in [edge.from, edge.to] {
                    for neighbor in limitedAtNode[node] ?? [] where found.insert(neighbor).inserted {
                        pending.append(neighbor)
                    }
                }
            }
            return found
        }

        /// The edge's cost ignoring access limits.
        func open(_ index: EdgeIndex) -> Double {
            cost.edgeCost(graph.edges[Int(index)].withoutAccessLimits, in: graph)
        }

        mutating func step(from previous: EdgeIndex, to next: EdgeIndex) -> Double {
            if !originStretch.isEmpty || !goalStretch.isEmpty {
                if Self.isLimited(graph.edges[Int(next)]) {
                    if goalStretch.contains(next) { return open(next) }
                    if originStretch.contains(next), previous < 0 || originStretch.contains(previous) { return open(next) }
                } else if previous >= 0, goalStretch.contains(previous), !originStretch.contains(previous) {
                    return .infinity
                }
            }
            if known[Int(next)].isNaN { known[Int(next)] = cost.edgeCost(graph.edges[Int(next)], in: graph) }
            return known[Int(next)]
        }
    }
}

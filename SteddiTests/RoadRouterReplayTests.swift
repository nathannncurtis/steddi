import Testing
import Foundation
import CoreLocation
@testable import Steddi

private typealias Element = OverpassGraphResponse.Element

private func at(_ lat: Double, _ lon: Double) -> CLLocationCoordinate2D {
    CLLocationCoordinate2D(latitude: lat, longitude: lon)
}

private func node(_ id: Int64, _ lat: Double, _ lon: Double, _ tags: [String: String]? = nil) -> Element {
    Element(type: "node", id: id, tags: tags, nodes: nil, lat: lat, lon: lon)
}

private func way(_ id: Int64, _ nodes: [Int64], _ tags: [String: String] = ["highway": "residential"]) -> Element {
    Element(type: "way", id: id, tags: tags, nodes: nodes, lat: nil, lon: nil)
}

private func oneway(_ id: Int64, _ nodes: [Int64], _ highway: String = "primary") -> Element {
    way(id, nodes, ["highway": highway, "oneway": "yes"])
}

private func restriction(
    _ id: Int64, from: Int64, viaNode: Int64? = nil, viaWay: Int64? = nil, to: Int64, _ tags: [String: String]
) -> Element {
    var members = [
        OverpassGraphResponse.Member(type: "way", ref: from, role: "from"),
        OverpassGraphResponse.Member(type: "way", ref: to, role: "to")
    ]
    if let viaNode { members.append(.init(type: "node", ref: viaNode, role: "via")) }
    if let viaWay { members.append(.init(type: "way", ref: viaWay, role: "via")) }
    return Element(
        type: "relation", id: id, tags: tags.merging(["type": "restriction"]) { old, _ in old },
        nodes: nil, lat: nil, lon: nil, members: members
    )
}

private func graph(_ elements: [Element]) -> RoadGraph {
    RoadGraphBuilder.buildGraph(from: OverpassGraphResponse(elements: elements))
}

private extension RoadGraph {
    func index(_ osmID: Int64) throws -> NodeIndex {
        try #require(osmToIndex[osmID])
    }

    func edge(_ from: Int64, _ to: Int64) throws -> EdgeIndex {
        let end = try index(to)
        let match = outEdgeRange(of: try index(from)).first { edges[Int($0)].to == end }
        return try #require(match)
    }

    func path(_ from: Int64, _ to: Int64, cost: SearchCost = TravelTimeCost()) throws -> [Int64] {
        let result = try #require(route(from, to, cost: cost))
        return stops(on: result)
    }

    func stops(on result: SearchResult) -> [Int64] {
        result.nodePath.map { nodes[Int($0)].osmID }
    }

    func route(_ from: Int64, _ to: Int64, cost: SearchCost = TravelTimeCost()) -> SearchResult? {
        guard let start = osmToIndex[from], let end = osmToIndex[to] else { return nil }
        return AStarSearch().search(from: .node(start), to: .node(end), in: self, cost: cost)
    }
}

// MARK: - Turn restrictions

@Suite("Turn restrictions")
struct TurnRestrictionReplayTests {

    /// Eastbound from 1 to the junction at 5, wanting 3 to the north; 2 and 6 make the way round.
    private func junction(_ extra: Element...) -> RoadGraph {
        graph([
            node(1, 0, 0), node(5, 0, 0.002), node(2, 0, 0.004), node(3, 0.002, 0.002),
            node(4, -0.002, 0.002), node(6, 0.002, 0.004),
            way(10, [1, 5]), way(11, [5, 2]), way(12, [5, 3]), way(13, [4, 5]),
            way(14, [2, 6]), way(15, [6, 3])
        ] + extra)
    }

    @Test("Without a restriction the left is taken")
    func unrestricted() throws {
        let g = junction()
        #expect(try g.path(1, 3, cost: DefaultCostModel()) == [1, 5, 3])
    }

    @Test("A signed no-left-turn sends the route round the block", arguments: [
        ["restriction": "no_left_turn"],
        ["restriction": "only_straight_on"],
        ["restriction:conditional": "no_left_turn @ (Mo-Fr 16:00-18:30)"]
    ])
    func routesRound(tags: [String: String]) throws {
        let target: Int64 = tags["restriction"] == "only_straight_on" ? 11 : 12
        let g = junction(restriction(90, from: 10, viaNode: 5, to: target, tags))
        #expect(try g.path(1, 3, cost: DefaultCostModel()) == [1, 5, 2, 6, 3])
        #expect(g.isTurnBanned(from: try g.edge(1, 5), to: try g.edge(5, 3)))
    }

    @Test("A restriction that exempts cars, or covers only trucks, changes nothing", arguments: [
        ["restriction": "no_left_turn", "except": "bicycle;motorcar"],
        ["restriction:hgv": "no_left_turn"]
    ])
    func ignoredForCars(tags: [String: String]) throws {
        let g = junction(restriction(90, from: 10, viaNode: 5, to: 12, tags))
        #expect(try g.path(1, 3, cost: DefaultCostModel()) == [1, 5, 3])
    }

    @Test("A ban also applies to the last turn before a mid-block destination")
    func terminalTurn() throws {
        let g = junction(restriction(90, from: 10, viaNode: 5, to: 12, ["restriction": "no_left_turn"]))
        let result = try #require(AStarSearch().search(
            from: .node(try g.index(1)), to: .coordinate(at(0.001, 0.002)), in: g, cost: TravelTimeCost()
        ))
        for (a, b) in zip(result.edgePath, result.edgePath.dropFirst()) { #expect(!g.isTurnBanned(from: a, to: b)) }
        #expect(!g.stops(on: result).starts(with: [1, 5, 3]))
    }

    @Test("No U-turn through a median opening, while cross traffic may still turn there")
    func viaWay() throws {
        let g = graph([
            node(1, 0, 0), node(2, 0, 0.002), node(3, 0, 0.004),
            node(4, 0.0002, 0.004), node(5, 0.0002, 0.002), node(6, 0.0002, 0),
            node(7, -0.004, 0.002), node(8, -0.001, 0),
            oneway(10, [1, 2]), oneway(11, [2, 3]), oneway(20, [4, 5]), oneway(21, [5, 6]),
            oneway(30, [2, 5]), oneway(40, [7, 2]), oneway(50, [8, 1]), oneway(51, [8, 7]),
            restriction(90, from: 10, viaWay: 30, to: 21, ["restriction": "no_u_turn"])
        ])
        #expect(g.route(1, 6) == nil)
        #expect(try g.path(7, 6) == [7, 2, 5, 6])
        #expect(try g.path(8, 6) == [8, 7, 2, 5, 6])
    }
}

// MARK: - Endpoints and plot points

@Suite("Trip ends and plot points")
struct EndpointReplayTests {

    private func street(drawn nodes: [Int64]) -> RoadGraph {
        graph([node(1, 0, 0), node(2, 0, 0.004), node(3, 0, 0.008), way(10, nodes)]
            + [way(11, [2, 20]), node(20, 0.001, 0.004)])
    }

    @Test("A plot point on a two-way street never turns the car round", arguments: [[1, 2, 3], [3, 2, 1]] as [[Int64]])
    func plotPointKeepsDirection(drawn: [Int64]) throws {
        let g = street(drawn: drawn)
        let synthesis = try #require(CustomRouter.searchAndSynthesize(
            stops: [at(0, 0.0079), at(0.00001, 0.002), at(0, 0.0005)],
            graph: g, search: AStarSearch(), cost: DefaultCostModel()
        ))
        for (a, b) in zip(synthesis.coordinates, synthesis.coordinates.dropFirst()) {
            #expect(b.longitude <= a.longitude + 1e-9)
        }
    }

    @Test("Leaving a mid-block address goes straight toward the destination", arguments: [[1, 2, 3], [3, 2, 1]] as [[Int64]])
    func departsTheRightWay(drawn: [Int64]) throws {
        let g = street(drawn: drawn)
        for destination in [at(0, 0.0005), at(0, 0.0035)] {
            let result = try #require(AStarSearch().search(
                from: .coordinate(at(0, 0.002)), to: .coordinate(destination), in: g, cost: DefaultCostModel()
            ))
            #expect(result.edgePath.count == 1)
        }
    }

    @Test("Doubling back after a plot point is charged as a U-turn")
    func reversalIsCharged() throws {
        let g = street(drawn: [1, 2, 3])
        let legs = try #require(LegSearch.solve(
            stops: [at(0, 0.0079), at(0, 0.002), at(0, 0.0035)], in: g, search: AStarSearch(), cost: DefaultCostModel()
        ))
        #expect(legs[1].totalCost >= CostWeights.default.uTurnPenalty)
    }

    @Test("A pin beside a private driveway still gets a route, up the driveway")
    func privateDriveway() throws {
        let g = graph([
            node(1, 0, 0), node(3, 0, 0.002), node(2, 0, 0.004), node(4, 0.0006, 0.002),
            way(10, [1, 3, 2]), way(20, [3, 4], ["highway": "service", "access": "private"])
        ])
        let result = try #require(AStarSearch().search(
            from: .node(try g.index(1)), to: .coordinate(at(0.00036, 0.00209)), in: g, cost: DefaultCostModel()
        ))
        #expect(result.edgePath.last.map { g.edges[Int($0)].osmWayID } == 20)
        let leaving = AStarSearch().search(
            from: .coordinate(at(0.00036, 0.00209)), to: .node(try g.index(1)), in: g, cost: DefaultCostModel()
        )
        #expect(leaving != nil)
    }

    @Test("A driveway cut off from the road network is passed over for the street")
    func isolatedDriveway() throws {
        let g = graph([
            node(1, 0, 0), node(3, 0, 0.002), node(2, 0, 0.004), node(4, 0.0006, 0.002), node(5, 0.0002, 0.002),
            way(10, [1, 3, 2]), way(20, [5, 4], ["highway": "service", "access": "private"])
        ])
        let result = try #require(AStarSearch().search(
            from: .node(try g.index(1)), to: .coordinate(at(0.00036, 0.00209)), in: g, cost: DefaultCostModel()
        ))
        #expect(result.edgePath.last.map { g.edges[Int($0)].osmWayID } == 10)
    }

    @Test("A pin beside a freeway ends on the street, not the freeway")
    func besideFreeway() throws {
        let g = graph([
            node(1, 0, 0), node(2, 0, 0.004), node(3, 0.0005, 0), node(4, 0.0005, 0.004),
            way(10, [1, 2]), way(20, [3, 4], ["highway": "motorway"]), way(30, [1, 3])
        ])
        let result = try #require(AStarSearch().search(
            from: .node(try g.index(1)), to: .coordinate(at(0.00045, 0.002)), in: g, cost: DefaultCostModel()
        ))
        #expect(result.edgePath.last.map { g.edges[Int($0)].osmWayID } == 10)
    }

    @Test("A plot point on the wrong side of a divided road does not force a loop")
    func dividedRoad() throws {
        let g = graph([
            node(1, 0, 0), node(2, 0.03, 0), node(3, 0.03, 0.00018), node(4, 0, 0.00018),
            oneway(10, [1, 2]), oneway(11, [3, 4]), way(12, [2, 3])
        ])
        let result = try #require(AStarSearch().search(
            from: .node(try g.index(1)), to: .coordinate(at(0.015, 0.00018)), in: g, cost: DefaultCostModel()
        ))
        #expect(result.edgePath.count == 1)
        #expect(g.edges[Int(result.edgePath[0])].osmWayID == 10)
    }
}

// MARK: - Signals, stop signs and lefts

@Suite("Signals, stop signs and lefts")
struct ControlReplayTests {

    @Test("A signal mapped at the stop line controls only the approach to it")
    func stopLineSignal() throws {
        let g = graph([
            node(1, 0, 0), node(9, 0, 0.0019, ["highway": "traffic_signals"]), node(2, 0, 0.002), node(3, 0, 0.004),
            node(4, 0.002, 0.002), way(10, [1, 9, 2]), way(11, [2, 3]), way(12, [2, 4])
        ])
        let toward = g.edges[Int(try g.edge(1, 2))]
        let away = g.edges[Int(try g.edge(2, 1))]
        #expect(toward.controls == .signalAtEnd)
        #expect(away.controls.isEmpty)
        let through = g.edges[Int(try g.edge(2, 3))]
        let cost = DefaultCostModel().turnCost(from: toward, to: through, at: g.nodes[Int(toward.to)], in: g)
        #expect(cost == CostWeights.default.trafficSignalPenalty)
    }

    @Test("A stop sign facing the other way is not charged")
    func directedStopSign() throws {
        let g = graph([
            node(1, 0, 0), node(9, 0, 0.0019, ["highway": "stop", "direction": "backward"]), node(2, 0, 0.002),
            way(10, [1, 9, 2])
        ])
        #expect(g.edges[Int(try g.edge(1, 2))].controls.isEmpty)
        #expect(g.edges[Int(try g.edge(2, 1))].controls == .stopAtEnd)
    }

    @Test("At a light, a left off a six-lane arterial costs more than the left back onto it; without one, the lanes crossed and joined count")
    func arterialLeft() throws {
        func cost(_ a: Int64, _ b: Int64, _ c: Int64, light: Bool) throws -> Double {
            let g = graph([
                node(1, 0, 0), node(2, 0, 0.002, light ? ["highway": "traffic_signals"] : nil),
                node(3, 0, 0.004), node(4, 0.002, 0.002),
                way(10, [1, 2, 3], ["highway": "primary", "lanes": "6"]), way(11, [2, 4])
            ])
            let incoming = g.edges[Int(try g.edge(a, b))]
            let outgoing = g.edges[Int(try g.edge(b, c))]
            return DefaultCostModel().turnCost(from: incoming, to: outgoing, at: g.nodes[Int(incoming.to)], in: g)
        }
        #expect(try cost(1, 2, 4, light: true) > cost(4, 2, 3, light: true))

        let weights = CostWeights.default
        let off = try cost(1, 2, 4, light: false) - cost(1, 2, 4, light: true)
        let onto = try cost(4, 2, 3, light: false) - cost(4, 2, 3, light: true)
        #expect(abs(off + weights.trafficSignalPenalty) < 1e-9)
        #expect(abs(onto - (4 * weights.biggerRoadPerLane - weights.trafficSignalPenalty)) < 1e-9)
    }

    @Test("A left across a divided road counts the opposing half's lanes")
    func dividedLeft() throws {
        func leftCost(withOpposingRoad: Bool) throws -> Double {
            var roads = [
                node(1, 0, 0), node(2, 0, 0.002), node(3, 0, 0.004), node(5, 0.0002, 0.002), node(7, 0.002, 0.002),
                oneway(10, [1, 2, 3]), way(30, [2, 5, 7])
            ]
            if withOpposingRoad {
                roads += [
                    node(4, 0.0002, 0.004), node(6, 0.0002, 0),
                    way(20, [4, 5, 6], ["highway": "primary", "oneway": "yes", "lanes": "3"])
                ]
            }
            let g = graph(roads)
            let incoming = g.edges[Int(try g.edge(1, 2))]
            let outgoing = g.edges[Int(try g.edge(2, withOpposingRoad ? 5 : 7))]
            return DefaultCostModel().turnCost(from: incoming, to: outgoing, at: g.nodes[Int(incoming.to)], in: g)
        }
        let extra = try leftCost(withOpposingRoad: true) - leftCost(withOpposingRoad: false)
        #expect(abs(extra - 3 * CostWeights.default.unprotectedLeftPerOncomingLane) < 1e-9)
    }

    @Test("Planned time includes waiting at ten signals")
    func durationIncludesSignals() throws {
        let ids = (0...11).map(Int64.init)
        let signals = ids.map { node($0 + 1, 0, Double($0) * 0.002, (1...10).contains($0) ? ["highway": "traffic_signals"] : nil) }
        let blocks = ids.dropLast().map { way(100 + $0, [$0 + 1, $0 + 2], ["highway": "primary"]) }
        let g = graph(signals + blocks)
        let synthesis = try #require(CustomRouter.searchAndSynthesize(
            stops: [at(0, 0), at(0, 0.022)], graph: g, search: AStarSearch(), cost: DefaultCostModel()
        ))
        let driving = g.edges.reduce(0.0) { $0 + $1.lengthMeters / Double($1.freeFlowSpeedMPS) } / 2
        #expect(synthesis.freeFlowSeconds >= driving + 10 * CostWeights.default.trafficSignalPenalty - 0.01)
    }
}

// MARK: - Roads that are closed to cars

@Suite("Reversible lanes, carpool lanes and gates")
struct ClosedRoadReplayTests {

    @Test("Reversible and carpool-only roads are not routable", arguments: [
        ["highway": "primary", "oneway": "reversible"],
        ["highway": "motorway", "oneway": "yes", "oneway:conditional": "-1 @ (Mo-Fr 15:00-19:00)"],
        ["highway": "motorway", "hov": "designated"]
    ])
    func excluded(tags: [String: String]) {
        #expect(graph([node(1, 0, 0), node(2, 0, 0.002), way(10, [1, 2], tags)]).edges.isEmpty)
    }

    /// 1 to 3 directly through a barrier at 2, or the long way round by 4 and 5.
    private func barrierRoad(_ tags: [String: String]) -> RoadGraph {
        graph([
            node(1, 0, 0), node(2, 0, 0.002, tags), node(3, 0, 0.004), node(4, 0.01, 0), node(5, 0.01, 0.004),
            way(10, [1, 2, 3]), way(11, [1, 4, 5, 3])
        ])
    }

    @Test("Gates and bollards send the route round", arguments: ["gate", "bollard"])
    func barrier(kind: String) throws {
        let g = barrierRoad(["barrier": kind])
        #expect(try g.path(1, 3, cost: DefaultCostModel()) == [1, 3])
        let open = barrierRoad(["barrier": kind, "motor_vehicle": "yes"])
        #expect(try open.path(1, 3, cost: DefaultCostModel()) == [1, 3])
        let direct = try #require(open.route(1, 3, cost: DefaultCostModel()))
        #expect(open.edges[Int(direct.edgePath[0])].osmWayID == 10)
    }

    @Test("A destination behind a gate is still reachable, one behind a bollard is not")
    func behindBarrier() {
        func reaches(_ kind: String) -> Bool {
            graph([node(1, 0, 0), node(2, 0, 0.002, ["barrier": kind]), node(3, 0, 0.004), way(10, [1, 2, 3])])
                .route(1, 3, cost: DefaultCostModel()) != nil
        }
        #expect(reaches("gate"))
        #expect(!reaches("bollard"))
    }

    @Test("A road closed at certain hours is used only when it holds the destination")
    func conditionalAccess() {
        #expect(OSMTagParsing.accessLevel(tags: ["access:conditional": "no @ (07:00-09:00)"]) == .destinationOnly)
        #expect(OSMTagParsing.accessLevel(tags: ["access:conditional": "no @ (weight>5)"]) == .allowed)
    }
}

// MARK: - Sign text

@Suite("Sign text on edges")
struct EdgeLabelReplayTests {

    private func interchange() -> RoadGraph {
        graph([
            node(1, 0, 0), node(2, 0, 0.01, ["highway": "motorway_junction", "ref": "42B"]), node(3, 0, 0.02),
            node(4, -0.001, 0.02),
            way(10, [1, 2], ["highway": "motorway", "ref": "I 0", "name": "Example Freeway"]),
            way(11, [2, 3], ["highway": "motorway", "ref": "I 0"]),
            way(12, [2, 4], ["highway": "motorway_link", "oneway": "yes", "destination": "Sample Avenue", "destination:ref": "SR 0"]),
            restriction(90, from: 10, viaNode: 2, to: 12, ["restriction": "no_right_turn"])
        ])
    }

    @Test("Names, refs, destinations and the junction's exit number reach the ramp")
    func labels() throws {
        let g = interchange()
        #expect(g.label(of: try g.edge(1, 2)) == EdgeLabel(name: "Example Freeway", ref: "I 0"))
        #expect(g.label(of: try g.edge(2, 4))
            == EdgeLabel(destination: "Sample Avenue", destinationRef: "SR 0", exitNumber: "42B"))
        #expect(g.label(of: try g.edge(2, 3))?.exitNumber == nil)
    }

    @Test("Sign text, controls, barriers and restrictions survive the cache")
    func roundTrip() throws {
        let original = interchange()
        let restored = try #require(RoadGraphSerializer.deserialize(RoadGraphSerializer.serialize(original)))
        #expect(restored.labels == original.labels)
        #expect(restored.edges.map(\.label) == original.edges.map(\.label))
        #expect(!original.restrictions.isEmpty)
        #expect(restored.restrictions == original.restrictions)
    }

    @Test("A graph cached by the previous format is rejected")
    func oldFormat() {
        var data = RoadGraphSerializer.serialize(interchange())
        data[data.startIndex + 4] = 3
        #expect(RoadGraphSerializer.deserialize(data) == nil)
    }
}

// MARK: - Search effort

@Suite("Search effort")
struct SearchEffortTests {

    private final class Counter: @unchecked Sendable { var calls = 0 }

    private struct CountingCost: SearchCost {
        let counter: Counter
        let base = TravelTimeCost()
        func edgeCost(_ edge: GraphEdge, in graph: RoadGraph) -> Double {
            counter.calls += 1
            return base.edgeCost(edge, in: graph)
        }
        func turnCost(from incoming: GraphEdge?, to outgoing: GraphEdge, at node: GraphNode, in graph: RoadGraph) -> Double { 0 }
        func heuristic(from coordinate: CLLocationCoordinate2D, to target: CLLocationCoordinate2D, in graph: RoadGraph) -> Double {
            base.heuristic(from: coordinate, to: target, in: graph)
        }
    }

    @Test("Each road is priced at most once per search, so zones are tested once")
    func pricedOnce() throws {
        let size: Int64 = 12
        var roads: [Element] = []
        for row in 0..<size {
            for column in 0..<size { roads.append(node(row * size + column + 1, Double(row) * 0.001, Double(column) * 0.001)) }
            roads.append(way(1_000 + row, (0..<size).map { row * size + $0 + 1 }))
            roads.append(way(2_000 + row, (0..<size).map { $0 * size + row + 1 }))
        }
        let g = graph(roads)
        let counter = Counter()
        _ = try #require(g.route(1, size * size, cost: CountingCost(counter: counter)))
        #expect(counter.calls <= g.edges.count)
    }
}

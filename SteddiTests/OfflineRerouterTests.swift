import Testing
import Foundation
import CoreLocation
@testable import Steddi

private typealias Element = OverpassGraphResponse.Element

private func at(_ lat: Double, _ lon: Double) -> CLLocationCoordinate2D {
    CLLocationCoordinate2D(latitude: lat, longitude: lon)
}

private func node(_ id: Int64, _ lat: Double, _ lon: Double) -> Element {
    Element(type: "node", id: id, tags: nil, nodes: nil, lat: lat, lon: lon)
}

private func way(_ id: Int64, _ nodes: [Int64], _ tags: [String: String] = [:]) -> Element {
    Element(
        type: "way", id: id, tags: ["highway": "residential"].merging(tags) { _, new in new },
        nodes: nodes, lat: nil, lon: nil
    )
}

/// Streets every 0.002 degrees (about 222 m). Streets run east from column 0 and north from row 0.
private struct Town {
    static let block = 0.002
    static let size = 10

    var rowTags: [Int: [String: String]] = [:]
    /// Row 1 is private unless this is set, so the shortest way round is north of the missed left.
    var opensSouth = false
    var relations: [Element] = []

    static func id(_ row: Int, _ column: Int) -> Int64 { Int64(row * 100 + column + 1) }

    static func corner(_ row: Double, _ column: Double) -> CLLocationCoordinate2D {
        at(row * block, column * block)
    }

    func graph() -> RoadGraph {
        var elements: [Element] = []
        for row in 0..<Self.size {
            for column in 0..<Self.size {
                elements.append(node(Self.id(row, column), Double(row) * Self.block, Double(column) * Self.block))
            }
        }
        for line in 0..<Self.size {
            elements.append(way(Int64(1_000 + line), (0..<Self.size).map { Self.id(line, $0) }, rowTags[line] ?? (line == 1 && !opensSouth ? ["access": "private"] : [:])))
            elements.append(way(Int64(2_000 + line), (0..<Self.size).map { Self.id($0, line) }))
        }
        return RoadGraphBuilder.buildGraph(from: OverpassGraphResponse(elements: elements + relations))
    }

    /// East on row 2, then left up column 3 to the top of town.
    static let route = [corner(2, 0), corner(2, 3), corner(9, 3)]
    static let metersToTurn = RouteGeometry.haversineDistance(from: corner(2, 0), to: corner(2, 3))

    /// The left at column 3 was missed; the car is `column` along row 2, still heading east.
    static func missedTurn(
        column: Double = 3.5, route: [CLLocationCoordinate2D] = Town.route,
        along: Double = Town.metersToTurn, context: RoutingContext = RoutingContext()
    ) -> WayBackRequest {
        WayBackRequest(
            coordinate: corner(2, column), speedMPS: 11, courseDegrees: 90,
            route: route, distanceAlongRoute: along, expectedTravelTime: nil, context: context
        )
    }
}

private extension RoadGraph {
    func edge(_ from: Int64, _ to: Int64) throws -> EdgeIndex {
        let start = try #require(osmToIndex[from])
        let end = try #require(osmToIndex[to])
        let match = outEdgeRange(of: start).first { edges[Int($0)].to == end }
        return try #require(match)
    }
}

private extension WayBack {
    func drives(_ from: (Int, Int), _ to: (Int, Int)) -> Bool {
        let a = Town.corner(Double(from.0), Double(from.1))
        let b = Town.corner(Double(to.0), Double(to.1))
        return zip(polyline, polyline.dropFirst()).contains {
            RouteGeometry.haversineDistance(from: $0, to: a) < 2 && RouteGeometry.haversineDistance(from: $1, to: b) < 2
        }
    }

    var rejoinDistance: Double? {
        if case .route(let distance) = reach { return distance }
        return nil
    }
}

private func everywhere(_ graph: RoadGraph) -> CachedRoads {
    CachedRoads(graph: graph, covers: { _ in true })
}

private func wayBack(_ request: WayBackRequest, in town: Town = Town()) throws -> WayBack {
    try #require(WayBackSearch.find(request, in: everywhere(town.graph())))
}

// MARK: - Legal ways back

@Suite("Way back from cached roads")
struct WayBackTests {

    @Test("A missed left goes round the block and joins the route in its own direction")
    func roundTheBlock() throws {
        let found = try wayBack(Town.missedTurn())
        #expect(found.drives((3, 4), (3, 3)))
        #expect(!found.beginsWithUTurn)
        #expect(!found.steps.contains { $0.instruction.contains("U-turn") || $0.instruction.contains("Arrive") })
        let start = try #require(found.polyline.first)
        #expect(RouteGeometry.haversineDistance(from: start, to: Town.corner(2, 3.5)) < 3)
        let last = found.polyline[found.polyline.count - 1]
        let before = found.polyline[found.polyline.count - 2]
        #expect(last.latitude > before.latitude)
        let along = try #require(found.rejoinDistance)
        let cumulative = RouteGeometry.cumulativeDistances(Town.route)
        let onRoute = try #require(RouteGeometry.coordinate(atDistance: along, polyline: Town.route, cumulative: cumulative))
        #expect(RouteGeometry.haversineDistance(from: onRoute, to: last) < 5)
        #expect(found.expectedTravelTime > found.distanceMeters / 30)
    }

    @Test("Three rights and straight on are chosen over two lefts across traffic")
    func threeRights() throws {
        let found = try wayBack(Town.missedTurn(), in: Town(opensSouth: true))
        #expect(found.drives((2, 4), (1, 4)))
        #expect(found.drives((1, 3), (2, 3)))
        #expect(!found.beginsWithUTurn)
        let last = found.polyline[found.polyline.count - 1]
        #expect(last.latitude > found.polyline[found.polyline.count - 2].latitude)
    }

    @Test("A one-way street against the car and a private street are left alone", arguments: [
        ["oneway": "yes"], ["access": "private"]
    ])
    func closedStreet(tags: [String: String]) throws {
        let found = try wayBack(Town.missedTurn(), in: Town(rowTags: [3: tags]))
        #expect(!found.drives((3, 4), (3, 3)))
        #expect(found.rejoinDistance != nil)
    }

    @Test("A no-left-turn sign on the way back is obeyed")
    func bannedLeft() throws {
        var ban = Element(
            type: "relation", id: 90, tags: ["type": "restriction", "restriction": "no_left_turn"],
            nodes: nil, lat: nil, lon: nil
        )
        ban.members = [
            .init(type: "way", ref: 1_002, role: "from"),
            .init(type: "node", ref: Town.id(2, 4), role: "via"),
            .init(type: "way", ref: 2_004, role: "to")
        ]
        #expect(try wayBack(Town.missedTurn()).drives((2, 4), (3, 4)))
        let found = try wayBack(Town.missedTurn(), in: Town(relations: [ban]))
        #expect(!found.drives((2, 4), (3, 4)))
        #expect(found.rejoinDistance != nil)
    }

    @Test("Joining where the route's own next move would be banned is passed over")
    func bannedAfterJoining() throws {
        var graph = Town().graph()
        graph.restrictions = TurnRestrictions(sequences: [[
            try graph.edge(Town.id(3, 4), Town.id(3, 3)),
            try graph.edge(Town.id(3, 3), Town.id(4, 3)),
            try graph.edge(Town.id(4, 3), Town.id(5, 3))
        ]])
        let found = try #require(WayBackSearch.find(Town.missedTurn(), in: everywhere(graph)))
        #expect(!found.drives((3, 4), (3, 3)))
        #expect(found.rejoinDistance != nil)
    }

    @Test("A no-go zone on the way back is driven around")
    func zone() throws {
        var context = RoutingContext()
        context.hardZones = [RoutedZone(shape: .circle(center: Town.corner(3, 3.5), radiusMeters: 60))]
        let found = try wayBack(Town.missedTurn(context: context))
        #expect(!found.drives((3, 4), (3, 3)))
        #expect(found.rejoinDistance != nil)
    }

    @Test("A closed part of the road is driven around, and the route joined where it was asked for")
    func closedPart() throws {
        var request = Town.missedTurn()
        request.closed = [RoutedZone(shape: .circle(center: Town.corner(3, 3.5), radiusMeters: 60))]
        request.notBefore = Town.metersToTurn + 700
        let found = try wayBack(request)
        #expect(!found.drives((3, 4), (3, 3)))
        #expect(try #require(found.rejoinDistance) >= request.notBefore)
    }

    @Test("After enough ways back passed up, it leads straight to the destination")
    func goesDirect() throws {
        var request = Town.missedTurn()
        #expect(try wayBack(request).rejoinDistance != nil)
        request.goesDirect = true
        #expect(try wayBack(request).reach == .destination)
    }

    @Test("A corner five seconds away is too close: the next one is given")
    func cornerTooSoon() throws {
        let found = try wayBack(Town.missedTurn(column: 3.75))
        #expect(found.drives((2, 4), (2, 5)))
        #expect(!found.beginsWithUTurn)
    }

    @Test("The only way forward runs through a no-go zone: it comes before a U-turn")
    func forwardThroughZone() throws {
        let graph = RoadGraphBuilder.buildGraph(from: OverpassGraphResponse(elements: [
            node(1, 0, 0), node(2, 0, 0.004), node(3, 0, 0.012), node(4, 0.008, 0.004),
            node(5, 0.008, 0.012), node(6, 0.03, 0.004),
            way(10, [1, 2]), way(11, [2, 3]), way(12, [2, 4]), way(13, [3, 5]), way(14, [5, 4]), way(15, [4, 6])
        ]))
        var context = RoutingContext()
        context.hardZones = [RoutedZone(shape: .circle(center: at(0.004, 0.012), radiusMeters: 100))]
        let request = WayBackRequest(
            coordinate: at(0, 0.006), speedMPS: 11, courseDegrees: 90,
            route: [at(0, 0), at(0, 0.004), at(0.008, 0.004), at(0.03, 0.004)],
            distanceAlongRoute: 445, expectedTravelTime: nil, context: context
        )
        let found = try #require(WayBackSearch.find(request, in: everywhere(graph)))
        #expect(!found.beginsWithUTurn)
        #expect(found.polyline.contains { RouteGeometry.haversineDistance(from: $0, to: at(0.008, 0.012)) < 5 })
    }

    @Test("A car already inside a no-go zone is still led out")
    func insideZone() throws {
        var context = RoutingContext()
        context.hardZones = [RoutedZone(shape: .circle(center: Town.corner(2, 3.5), radiusMeters: 50))]
        #expect(try wayBack(Town.missedTurn(context: context)).rejoinDistance != nil)
    }

    @Test("Tolls are used only when the commute allows them", arguments: [true, false])
    func tolls(avoids: Bool) throws {
        var context = RoutingContext()
        context.avoidsTolls = avoids
        let found = try wayBack(Town.missedTurn(context: context), in: Town(rowTags: [3: ["toll": "yes"]]))
        #expect(found.drives((3, 4), (3, 3)) != avoids)
    }

    @Test("A corner the car is about to pass is not offered")
    func cornerTooClose() throws {
        let found = try wayBack(Town.missedTurn(column: 3.95))
        #expect(found.drives((2, 4), (2, 5)))
        #expect(!found.drives((2, 4), (3, 4)))
        #expect(!found.beginsWithUTurn)
    }

    @Test("The matched road decides the direction when the course is unknown")
    func matchedRoad() throws {
        let request = WayBackRequest(
            coordinate: Town.corner(2, 3.5), speedMPS: 11, courseDegrees: nil,
            spot: RoadSpot(wayID: 1_002, fromNode: Town.id(2, 3), toNode: Town.id(2, 4), fraction: 0.5),
            route: Town.route, distanceAlongRoute: Town.metersToTurn, expectedTravelTime: nil
        )
        #expect(try wayBack(request).drives((3, 4), (3, 3)))
    }

    @Test("A miss just before the end leads to the destination")
    func nearTheEnd() throws {
        let route = [Town.corner(2, 0), Town.corner(2, 3), Town.corner(4, 3)]
        let found = try wayBack(Town.missedTurn(route: route, along: 900))
        #expect(found.reach == .destination)
        let last = try #require(found.polyline.last)
        #expect(RouteGeometry.haversineDistance(from: last, to: Town.corner(4, 3)) < 5)
        #expect(found.steps.last?.instruction.contains("Arrive") == true)
    }

    @Test("A dead end is the one place a U-turn is given")
    func deadEnd() throws {
        let graph = RoadGraphBuilder.buildGraph(from: OverpassGraphResponse(elements: [
            node(1, 0, 0), node(2, 0, 0.004), node(3, 0, 0.008), node(4, 0.01, 0.004),
            way(10, [1, 2]), way(11, [2, 3]), way(12, [2, 4])
        ]))
        let route = [at(0, 0), at(0, 0.004), at(0.01, 0.004)]
        let request = WayBackRequest(
            coordinate: at(0, 0.006), speedMPS: 11, courseDegrees: 90, route: route,
            distanceAlongRoute: 445, expectedTravelTime: nil
        )
        let found = try #require(WayBackSearch.find(request, in: everywhere(graph)))
        #expect(found.beginsWithUTurn)
        #expect(found.steps.first?.instruction == "Make a U-turn")
        #expect(found.rejoinDistance != nil)
        let farthest = try #require(found.polyline.map(\.longitude).max())
        #expect(farthest > 0.006 && farthest < 0.008)
    }

    @Test("A stopped car still hears its first turn", arguments: [0.0, 0.2, 1.0, 11.0])
    func firstTurnIsKept(speed: Double) throws {
        let graph = RoadGraphBuilder.buildGraph(from: OverpassGraphResponse(elements: [
            node(1, 0, 0), node(2, 0, 0.004), node(3, 0, 0.008), node(4, 0.01, 0.004),
            way(10, [1, 2]), way(11, [2, 3]), way(12, [2, 4])
        ]))
        let found = try #require(WayBackSearch.find(WayBackRequest(
            coordinate: at(0, 0.006), speedMPS: speed, courseDegrees: 90,
            spot: RoadSpot(wayID: 11, fromNode: 2, toNode: 3, fraction: 0.5),
            route: [at(0, 0), at(0, 0.004), at(0.01, 0.004)], distanceAlongRoute: 445, expectedTravelTime: nil
        ), in: everywhere(graph)))
        let guided = GuidanceRoute(polyline: found.polyline, steps: found.steps, expectedTravelTime: nil)
        #expect(guided.maneuvers.dropFirst().first?.kind == .uturn)
    }

    @Test("A turn at the car is moved a few meters on, and the ones after it stay put")
    func turnAtTheCar() throws {
        let line = [at(0, 0), at(0, 0.002), at(0.002, 0.002)]
        let block = RouteGeometry.haversineDistance(from: line[0], to: line[1])
        let steps = [
            NavStep(instruction: "Head east", distance: 0, coordinate: line[0], maneuverSymbol: "location.fill", kind: .depart),
            NavStep(
                instruction: "Turn right", distance: 0.3, coordinate: line[0],
                maneuverSymbol: "arrow.turn.up.right", kind: .turn, side: .right
            ),
            NavStep(
                instruction: "Turn left", distance: block - 0.3, coordinate: line[1],
                maneuverSymbol: "arrow.turn.up.left", kind: .turn, side: .left
            ),
        ]
        let kept = GuidanceRoute(
            polyline: line, steps: WayBackSearch.clearOfStart(steps, on: line), expectedTravelTime: nil
        ).maneuvers
        #expect(kept.map(\.kind) == [.depart, .turn, .turn, .arrive])
        #expect(abs(kept[1].along - 5) < 0.5)
        #expect(abs(kept[2].along - block) < 1)
    }
}

// MARK: - Roads that run out

@Suite("Way back when the cached roads run out")
struct WayBackEdgeTests {

    private let graph = RoadGraphBuilder.buildGraph(from: OverpassGraphResponse(elements: [
        node(1, 0, 0), node(2, 0, 0.01), node(3, 0, 0.02), node(4, -0.01, 0.01),
        way(10, [1, 2, 3]), way(11, [2, 4])
    ]))

    private let request = WayBackRequest(
        coordinate: at(0, 0.005), speedMPS: 11, courseDegrees: 90,
        route: [at(0, 0), at(0.03, 0), at(0.03, 0.06)],
        distanceAlongRoute: 0, expectedTravelTime: nil
    )

    @Test("The road that leaves the cached area is taken, and the shortfall is reported")
    func towardRoute() throws {
        let roads = CachedRoads(graph: graph, covers: { $0.longitude < 0.015 })
        let found = try #require(WayBackSearch.find(request, in: roads))
        guard case .towardRoute(let short) = found.reach else {
            Issue.record("Expected a partial way back, got \(found.reach)")
            return
        }
        #expect(short > 2_000 && short < 2_500)
        let last = try #require(found.polyline.last)
        #expect(RouteGeometry.haversineDistance(from: last, to: at(0, 0.02)) < 5)
        #expect(!found.steps.contains { $0.instruction.contains("Arrive") })
    }

    @Test("With every road loaded and none leading there, there is no way back to give")
    func nothing() {
        #expect(WayBackSearch.find(request, in: everywhere(graph)) == nil)
    }

    @Test("Loaded tiles say where roads are known")
    func tiles() {
        let tile = RoadTile(tier: RoadTier.local.rawValue, row: 0, column: 0)
        let roads = CachedRoads(graph: graph, tiles: [tile])
        #expect(roads.covers(at(0.01, 0.01)))
        #expect(!roads.covers(at(0.01, 0.021)))
        #expect(!roads.covers(at(-0.01, 0.01)))
    }
}

// MARK: - No network

@Suite("Rerouting without signal")
@MainActor
struct OfflineRerouterTests {

    private final class Phone: CachedRoadProviding {
        let roads: CachedRoads?
        init(_ roads: CachedRoads?) { self.roads = roads }

        func cachedRoads(
            near coordinate: CLLocationCoordinate2D, along route: [CLLocationCoordinate2D]
        ) async -> CachedRoads? { roads }
    }

    @Test("A way back is found from the phone's own roads")
    func offline() async throws {
        let rerouter = OfflineRerouter(roads: Phone(everywhere(Town().graph())))
        let found = try #require(await rerouter.wayBack(Town.missedTurn()))
        #expect(found.rejoinDistance != nil)
    }

    @Test("With no cached roads there is no answer")
    func noRoads() async {
        #expect(await OfflineRerouter(roads: Phone(nil)).wayBack(Town.missedTurn()) == nil)
    }
}

// MARK: - Work done

@Suite("Way back search effort")
struct WayBackEffortTests {

    private final class Counter: @unchecked Sendable {
        var priced = 0
        var turned = 0
    }

    private struct CountingCost: SearchCost {
        let counter: Counter
        let base: SearchCost

        func edgeCost(_ edge: GraphEdge, in graph: RoadGraph) -> Double {
            counter.priced += 1
            return base.edgeCost(edge, in: graph)
        }
        func turnCost(from incoming: GraphEdge?, to outgoing: GraphEdge, at node: GraphNode, in graph: RoadGraph) -> Double {
            counter.turned += 1
            return base.turnCost(from: incoming, to: outgoing, at: node, in: graph)
        }
        func heuristic(from coordinate: CLLocationCoordinate2D, to target: CLLocationCoordinate2D, in graph: RoadGraph) -> Double {
            base.heuristic(from: coordinate, to: target, in: graph)
        }
    }

    @Test("An ordinary miss costs one pass over the roads at most")
    func onePass() throws {
        let counter = Counter()
        let graph = Town().graph()
        let found = WayBackSearch.find(Town.missedTurn(), in: everywhere(graph), cost: {
            CountingCost(counter: counter, base: WayBackSearch.standardCost($0))
        })
        #expect(found != nil)
        #expect(counter.priced <= graph.edges.count + 40)
    }

    @Test("A search stops at its limit however large the map is")
    func capped() throws {
        let graph = Town().graph()
        let counter = Counter()
        let limit = 20
        let result = AStarSearch(maxSettledStates: limit).search(
            from: .continuing(edge: try graph.edge(Town.id(0, 0), Town.id(0, 1)), fraction: 0.5),
            to: .coordinate(Town.corner(9, 9)), in: graph,
            cost: CountingCost(counter: counter, base: TravelTimeCost())
        )
        #expect(result == nil)
        #expect(counter.turned <= limit * 4 + 1)
    }

    @Test("Many goals in one search give the same answer as one search each")
    func manyGoals() throws {
        let graph = Town().graph()
        let origin = SearchEndpoint.continuing(edge: try graph.edge(Town.id(2, 3), Town.id(2, 4)), fraction: 0.5)
        let goals = try (3..<9).map { row in
            SearchGoal(
                edge: try graph.edge(Town.id(row, 3), Town.id(row + 1, 3)), fraction: 0.5,
                coordinate: Town.corner(Double(row) + 0.5, 3), onwardCost: Double(9 - row) * 20
            )
        }
        func total(_ goals: [SearchGoal]) throws -> Double {
            let result = try #require(AStarSearch().search(from: origin, to: .anyOf(goals), in: graph, cost: DefaultCostModel()))
            let reached = try #require(goals.first { $0.edge == result.edgePath.last })
            return result.totalCost + reached.onwardCost
        }
        let alone = try #require(try goals.map { try total([$0]) }.min())
        #expect(abs(try total(goals) - alone) < 1e-6)
    }

    @Test("An answer no better than the ceiling is not returned")
    func ceiling() throws {
        let graph = Town().graph()
        let origin = SearchEndpoint.continuing(edge: try graph.edge(Town.id(2, 3), Town.id(2, 4)), fraction: 0.5)
        let goal = SearchEndpoint.coordinate(Town.corner(5, 5))
        let cost = try #require(AStarSearch().search(from: origin, to: goal, in: graph, cost: DefaultCostModel())).totalCost
        #expect(AStarSearch(maxTotalCost: cost - 1).search(from: origin, to: goal, in: graph, cost: DefaultCostModel()) == nil)
        #expect(AStarSearch(maxTotalCost: cost + 1).search(from: origin, to: goal, in: graph, cost: DefaultCostModel()) != nil)
    }
}

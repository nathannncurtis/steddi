import Testing
import Foundation
import CoreLocation
@testable import Steddi

private typealias Element = OverpassGraphResponse.Element

private let metersPerDegree = 6_371_000.0 * .pi / 180

/// Meters east and north of an invented origin on the equator.
private func at(_ east: Double, _ north: Double) -> CLLocationCoordinate2D {
    CLLocationCoordinate2D(latitude: north / metersPerDegree, longitude: east / metersPerDegree)
}

private func node(_ id: Int64, _ east: Double, _ north: Double, _ tags: [String: String]? = nil) -> Element {
    let spot = at(east, north)
    return Element(type: "node", id: id, tags: tags, nodes: nil, lat: spot.latitude, lon: spot.longitude)
}

private func road(_ id: Int64, _ nodes: [Int64], _ name: String?, _ tags: [String: String] = [:]) -> Element {
    var all = ["highway": "residential"].merging(tags) { _, new in new }
    all["name"] = name
    return Element(type: "way", id: id, tags: all, nodes: nodes, lat: nil, lon: nil)
}

private func freeway(_ id: Int64, _ nodes: [Int64], _ ref: String, _ tags: [String: String] = [:]) -> Element {
    road(id, nodes, nil, ["highway": "motorway", "ref": ref].merging(tags) { _, new in new })
}

private func link(_ id: Int64, _ nodes: [Int64], _ tags: [String: String] = [:]) -> Element {
    road(id, nodes, nil, ["highway": "motorway_link", "oneway": "yes"].merging(tags) { _, new in new })
}

private func graph(_ elements: [Element]) -> RoadGraph {
    RoadGraphBuilder.buildGraph(from: OverpassGraphResponse(elements: elements))
}

/// The turns for driving from node to node.
private func turns(_ g: RoadGraph, _ stops: [Int64], line: [CLLocationCoordinate2D]? = nil) throws -> [Maneuver] {
    try #require(RoadTurnBuilder.maneuvers(along: try path(g, stops), in: g, line: line))
}

private func path(_ g: RoadGraph, _ stops: [Int64]) throws -> RoadPath {
    let pieces = try zip(stops, stops.dropFirst()).map { from, to in
        let start = try #require(g.osmToIndex[from]), end = try #require(g.osmToIndex[to])
        let edge = try #require(g.outEdgeRange(of: start).first { g.edges[Int($0)].to == end })
        return RoadPath.Piece(edge: edge, start: 0, end: 1)
    }
    return RoadPath(pieces, in: g)
}

/// What the driver is told between setting off and arriving.
private func said(_ turns: [Maneuver]) -> [String] {
    turns.dropFirst().dropLast().map(\.display)
}

/// Main St runs east, Oak Ave north; they cross at 2.
private let crossing = [
    node(1, 0, 0), node(2, 300, 0), node(3, 600, 0), node(4, 300, -300), node(5, 300, 300),
    road(10, [1, 2, 3], "Main St"), road(11, [4, 2, 5], "Oak Ave")
]

@Suite("Turns from roads: streets")
struct RoadTurnStreetTests {

    @Test("A turn at a crossing names the street and sits on the corner")
    func plainTurn() throws {
        let list = try turns(graph(crossing), [1, 2, 5])
        #expect(list.map(\.display) == ["Head east on Main St", "Turn left onto Oak Ave", "Arrive at your destination"])
        #expect(list.map(\.kind) == [.depart, .turn, .arrive])
        let turn = list[1]
        #expect(turn.side == .left)
        #expect(turn.roadAfter == "Oak Ave")
        #expect(abs(turn.along - 300) < 0.5)
        #expect(abs(turn.leadDistance - 300) < 0.5)
        #expect(RouteGeometry.haversineDistance(from: turn.coordinate, to: at(300, 0)) < 0.5)
        let bearingIn = try #require(turn.bearingIn)
        #expect(abs(bearingIn - 90) < 1)
        let leadSeconds = try #require(turn.plannedLeadSeconds)
        #expect(abs(leadSeconds - 300 / (25 * OSMTagParsing.mpsPerMph)) < 0.1)
        #expect(abs(list.reduce(0) { $0 + $1.leadDistance } - 600) < 1)
    }

    @Test("Going straight over a crossing says nothing, even when the street changes name there")
    func nameChange() throws {
        #expect(try said(turns(graph(crossing), [1, 2, 3])).isEmpty)
        let renamed = graph([
            node(1, 0, 0), node(2, 300, 0), node(3, 600, 0), node(4, 300, -300), node(5, 300, 300),
            road(10, [1, 2], "Main St"), road(12, [2, 3], "Hill Rd"), road(11, [4, 2, 5], "Oak Ave")
        ])
        #expect(try said(turns(renamed, [1, 2, 3])).isEmpty)
    }

    @Test("A right-angle curve with nowhere else to go says nothing, even when it changes name")
    func curve() throws {
        let g = graph([
            node(1, 0, 0), node(2, 300, 0), node(6, 330, 8), node(7, 352, 30), node(8, 360, 60), node(3, 360, 360),
            road(10, [1, 2, 6], "Main St"), road(11, [6, 7, 8, 3], "Hill Rd")
        ])
        #expect(try said(turns(g, [1, 6, 3])).isEmpty)
    }

    @Test("A named road that bends past a side street says nothing; the side street is a turn")
    func bendWithSideStreet() throws {
        let g = graph([
            node(1, 0, 0), node(2, 300, 0), node(3, 493, 230), node(4, 300, -300),
            road(10, [1, 2, 3], "Main St"), road(11, [2, 4], "Oak Ave")
        ])
        #expect(try said(turns(g, [1, 2, 3])).isEmpty)
        #expect(try said(turns(g, [1, 2, 4])) == ["Turn right onto Oak Ave"])
    }

    @Test("A T where the street keeps its name one way is still a turn")
    func namedT() throws {
        let g = graph([
            node(1, 0, 0), node(2, 300, 0), node(3, 300, 300), node(4, 300, -300),
            road(10, [1, 2, 3], "Main St"), road(11, [2, 4], "Oak Ave")
        ])
        #expect(try said(turns(g, [1, 2, 3])) == ["Turn left to stay on Main St"])
    }

    @Test("A split of a street says which side to keep")
    func fork() throws {
        let g = graph([
            node(1, 0, 0), node(2, 300, 0), node(3, 600, 80), node(4, 600, -80),
            road(10, [1, 2], "Main St"), road(11, [2, 3], "Elm St"), road(12, [2, 4], "Pine St")
        ])
        #expect(try said(turns(g, [1, 2, 3])) == ["Keep left onto Elm St"])
        let right = try turns(g, [1, 2, 4])
        #expect(said(right) == ["Keep right onto Pine St"])
        #expect(right[1].kind == .fork)
        #expect(right[1].side == .right)
    }

    @Test("The one legal way onto a one-way cross street is a turn")
    func oneWayCrossStreet() throws {
        let g = graph([
            node(1, 0, 0), node(2, 300, 0), node(4, 300, 300), node(5, 300, -300),
            road(10, [1, 2], "Main St"), road(11, [4, 2, 5], "Oak Ave", ["oneway": "yes"])
        ])
        #expect(try said(turns(g, [1, 2, 5])) == ["Turn right onto Oak Ave"])
    }

    @Test("A right-turn lane round the corner is one turn, and driving past it is silent")
    func slipLane() throws {
        let g = graph([
            node(1, 0, 0), node(2, 260, 0), node(3, 300, 0), node(6, 600, 0),
            node(8, 300, -600), node(9, 300, -40), node(5, 300, 300),
            road(10, [1, 2, 3, 6], "Main St", ["highway": "primary"]),
            road(11, [8, 9, 3, 5], "Oak Ave", ["highway": "secondary"]),
            link(12, [2, 9], ["highway": "primary_link"])
        ])
        #expect(try said(turns(g, [1, 2, 9, 8])) == ["Turn right onto Oak Ave"])
        #expect(try said(turns(g, [1, 2, 3, 6])).isEmpty)
    }

    @Test("Crossing the median to go back the other way is one U-turn")
    func medianUTurn() throws {
        let g = graph([
            node(1, 0, 0), node(2, 300, 0), node(3, 600, 0), node(4, 600, 15), node(5, 300, 15), node(6, 0, 15),
            node(7, 300, -300), node(8, 300, 300),
            road(10, [1, 2, 3], "Main St", ["highway": "primary", "oneway": "yes"]),
            road(11, [4, 5, 6], "Main St", ["highway": "primary", "oneway": "yes"]),
            road(12, [7, 2, 5, 8], "Oak Ave")
        ])
        let list = try turns(g, [1, 2, 5, 6])
        #expect(said(list) == ["Make a U-turn"])
        #expect(list[1].kind == .uturn)
        #expect(try said(turns(g, [1, 2, 5, 8])) == ["Turn left onto Oak Ave"])
    }

    @Test("A roundabout counts the exits passed", arguments: [
        ([1, 21, 22, 4], "At the roundabout, take the 1st exit onto Oak Ave"),
        ([1, 21, 22, 23, 3], "At the roundabout, take the 2nd exit onto Main St"),
        ([1, 21, 22, 23, 24, 5], "At the roundabout, take the 3rd exit onto Oak Ave")
    ] as [([Int64], String)])
    func roundabout(stops: [Int64], text: String) throws {
        let g = graph([
            node(1, 0, 0), node(3, 600, 0), node(4, 300, -300), node(5, 300, 300),
            node(21, 280, 0), node(22, 300, -20), node(23, 320, 0), node(24, 300, 20),
            road(20, [21, 22, 23, 24, 21], nil, ["junction": "roundabout"]),
            road(10, [1, 21], "Main St"), road(11, [23, 3], "Main St"),
            road(12, [22, 4], "Oak Ave"), road(13, [24, 5], "Oak Ave")
        ])
        let list = try turns(g, stops)
        #expect(said(list) == [text])
        #expect(list[1].kind == .roundabout)
        #expect(abs(list[1].along - 280) < 0.5)
    }
}

@Suite("Turns from roads: freeways")
struct RoadTurnFreewayTests {

    private func exitGraph(rampNorth: Double) -> RoadGraph {
        graph([
            node(1, 0, 0), node(2, 1000, 0, ["highway": "motorway_junction", "ref": "42B"]), node(3, 2000, 0),
            node(4, 1500, rampNorth),
            freeway(10, [1, 2, 3], "I 80"),
            link(12, [2, 4], ["destination": "Sample Avenue;Eastport", "destination:ref": "SR 9"])
        ])
    }

    @Test("A ramp leaving at 8 degrees is announced with its number and sign")
    func exit() throws {
        let list = try turns(exitGraph(rampNorth: -70), [1, 2, 4])
        #expect(list.map(\.display) == [
            "Head east on I-80", "Take exit 42B onto SR-9 toward Sample Avenue and Eastport", "Arrive at your destination"
        ])
        #expect(list[1].kind == .exit)
        #expect(list[1].side == .right)
        #expect(list[1].roadAfter == "SR-9")
    }

    @Test("A left exit says so")
    func leftExit() throws {
        let list = try turns(exitGraph(rampNorth: 70), [1, 2, 4])
        #expect(said(list) == ["Take exit 42B on the left onto SR-9 toward Sample Avenue and Eastport"])
    }

    @Test("Staying on the freeway past an exit says nothing")
    func passingExit() throws {
        #expect(try said(turns(exitGraph(rampNorth: -70), [1, 2, 3])).isEmpty)
    }

    @Test("Where a freeway divides, both sides are announced")
    func freewaySplit() throws {
        let g = graph([
            node(1, 0, 0), node(2, 1000, 0), node(3, 2000, 150), node(4, 2000, -150),
            freeway(10, [1, 2], "I 80"), freeway(11, [2, 3], "I 80"),
            freeway(12, [2, 4], "I 5", ["destination": "Eastport"])
        ])
        #expect(try said(turns(g, [1, 2, 3])) == ["Keep left to stay on I-80"])
        #expect(try turns(g, [1, 2, 3]).map(\.trait) == [nil, .freewaySplit, nil])
        #expect(try said(turns(g, [1, 2, 4])) == ["Keep right onto I-5 toward Eastport"])
    }

    @Test("From a street up the ramp and onto the freeway")
    func rampAndMerge() throws {
        let g = graph([
            node(1, 0, 0), node(2, 300, 0), node(3, 600, 0), node(4, 500, -280),
            node(5, 900, -330), node(6, 0, -330), node(7, 2000, -330),
            road(10, [1, 2, 3], "Main St"),
            link(11, [2, 4, 5], ["destination": "Eastport", "destination:ref": "I 80 East"]),
            freeway(12, [6, 5, 7], "I 80")
        ])
        let list = try turns(g, [1, 2, 5, 7])
        #expect(said(list) == ["Take the ramp on the right onto I-80 East toward Eastport", "Merge onto I-80"])
        #expect(list.map(\.kind) == [.depart, .rampOn, .merge, .arrive])
        #expect(list[2].side == .right)
        #expect(list[2].trait == .onlyWay)
        let encoded = try #require(Route.encodeRoadTurns(list)?.data(using: .utf8))
        let saved = try JSONDecoder().decode([SavedStep].self, from: encoded)
        #expect(saved.map(\.toNavStep.trait) == [nil, nil, .onlyWay, nil])
    }

    @Test("Off one ramp, over the street and up the next is announced")
    func rampAcrossStreet() throws {
        let g = graph([
            node(1, 0, 0), node(2, 300, 0), node(3, 600, 0), node(4, 1200, 0), node(5, 300, 60),
            node(8, 300, -300), node(9, 300, 300),
            link(10, [1, 2]), link(11, [2, 3]), road(12, [8, 2, 9], "Oak Ave"), freeway(13, [5, 3, 4], "I 80")
        ])
        #expect(try said(turns(g, [1, 2, 3, 4])) == ["Take the ramp onto I-80", "Merge onto I-80"])
        #expect(try said(turns(g, [1, 2, 9])) == ["Turn left onto Oak Ave"])
    }
}

@Suite("Turns from roads: plot points and saved lines")
struct RoadTurnRouteTests {

    private func legs(_ stops: [CLLocationCoordinate2D], in g: RoadGraph) throws -> [Maneuver] {
        let legs = try #require(LegSearch.solve(stops: stops, in: g, search: AStarSearch(), cost: DefaultCostModel()))
        return try #require(RoadTurnBuilder.maneuvers(along: RoadPath(legs: legs, in: g), in: g))
    }

    @Test("Doubling back at a plot point is a U-turn where it happens")
    func plotPointReversal() throws {
        let g = graph([node(1, 0, 0), node(2, 450, 0), node(3, 900, 0), node(4, 450, 110),
                       road(10, [1, 2, 3], "Main St"), road(11, [2, 4], "Oak Ave")])
        let list = try legs([at(890, 0), at(220, 0), at(390, 0)], in: g)
        #expect(said(list) == ["Make a U-turn"])
        #expect(list[1].kind == .uturn)
        #expect(abs(list[1].along - 670) < 2)
        #expect(RouteGeometry.haversineDistance(from: list[1].coordinate, to: at(220, 0)) < 2)
        #expect(list[1].roadAfter == "Main St")
    }

    @Test("A plot point driven straight through says nothing, and one on a corner keeps its turn")
    func plotPointOnTheWay() throws {
        let g = graph(crossing)
        #expect(try said(legs([at(20, 0), at(150, 0), at(580, 0)], in: g)).isEmpty)
        #expect(try said(legs([at(20, 0), at(300, 0), at(300, 280)], in: g)) == ["Turn left onto Oak Ave"])
    }

    @Test("Turns land on the saved line, and a corner passed twice keeps both passes apart")
    func savedLine() throws {
        let g = graph([
            node(1, 0, 0), node(2, 300, 0), node(4, 300, -300), node(5, 300, 300), node(6, 0, 300),
            road(10, [1, 2], "Main St"), road(11, [4, 2, 5], "Oak Ave"), road(12, [5, 6], "North St"), road(13, [6, 1], "West St")
        ])
        let line = [at(0, 6), at(306, 6), at(306, 306), at(6, 306), at(6, 6), at(306, 6), at(306, -300)]
        let list = try turns(g, [1, 2, 5, 6, 1, 2, 4], line: line)
        #expect(said(list) == ["Turn left onto Oak Ave", "Turn right onto Oak Ave"])
        #expect(abs(list[1].along - 303) < 10)
        #expect(abs(list[2].along - 1506) < 10)
        #expect(RouteGeometry.distance(from: list[2].coordinate, toPolyline: line) < 0.5)
        #expect(abs(list[3].along - (RouteGeometry.cumulativeDistances(line).last ?? 0)) < 0.01)
    }

    @Test("Steps carry the lead-up distance to the maneuver they sit on")
    func navSteps() throws {
        let steps = try turns(graph(crossing), [1, 2, 5]).map(\.navStep)
        #expect(steps.map(\.maneuverSymbol) == ["location.fill", "arrow.turn.up.left", "flag.fill"])
        #expect(steps[0].distance == 0)
        #expect(abs(steps[1].distance - 300) < 0.5)
        #expect(abs(steps[2].distance - 300) < 0.5)
    }

    @Test("The engine reads the same maneuvers back out of the steps")
    func survivesTransport() throws {
        let g = graph([
            node(1, 0, 0), node(2, 1000, 0, ["highway": "motorway_junction", "ref": "42B"]), node(3, 2000, 0),
            node(4, 1500, -70), node(5, 1500, -400), node(6, 1500, 300),
            freeway(10, [1, 2, 3], "I 80"), link(11, [2, 4], ["destination": "Eastport"]), road(12, [5, 4, 6], "Oak Ave")
        ])
        let list = try turns(g, [1, 2, 4, 5])
        #expect(said(list) == ["Take exit 42B toward Eastport", "Turn right onto Oak Ave"])
        let line = [at(0, 0), at(1000, 0), at(1500, -70), at(1500, -400)]
        let route = GuidanceRoute(polyline: line, steps: list.map(\.navStep), expectedTravelTime: nil)
        #expect(route.invariantViolations().isEmpty)
        #expect(route.maneuvers.map(\.display) == list.map(\.display))
        #expect(route.maneuvers.map(\.kind) == list.map(\.kind))
        #expect(route.maneuvers.map(\.roadAfter) == list.map(\.roadAfter))
        for (read, built) in zip(route.maneuvers, list) { #expect(abs(read.along - built.along) < 1) }
    }

    @MainActor
    @Test("A saved route gets its turns once its roads are cached, without downloading")
    func savedRoute() async throws {
        let g = graph(crossing)
        let line = [at(0, 0), at(300, 0), at(300, 300)]
        let pieces = try path(g, [1, 2, 5]).pieces
        let cache = HeldRoads()
        let finder = SavedRouteTurns(roads: cache, matcher: FixedMatch(pieces: pieces, offRoadMeters: 0))
        let early = await finder.maneuvers(along: line)
        #expect(early?.count == nil)
        cache.graph = g
        let later = await finder.maneuvers(along: line)
        let found = try #require(later)
        #expect(said(found) == ["Turn left onto Oak Ave"])
        #expect(!cache.wasAskedToDownload)

        let astray = SavedRouteTurns(roads: cache, matcher: FixedMatch(pieces: pieces, offRoadMeters: 400))
        let refused = await astray.maneuvers(along: line)
        #expect(refused?.count == nil)
    }
}

@MainActor
private final class HeldRoads: RoadLookup {
    var graph: RoadGraph?
    let loadedTiles: Set<RoadTile> = []
    private(set) var wasAskedToDownload = false

    func roads(near coordinate: CLLocationCoordinate2D, radiusMeters: Double) -> RoadGraph? { graph }

    func roads(along line: [CLLocationCoordinate2D], download: Bool) async -> RoadGraph? {
        if download { wasAskedToDownload = true }
        return graph
    }
}

private struct FixedMatch: RoadLineMatching {
    let pieces: [RoadPath.Piece]
    let offRoadMeters: Double

    func match(_ line: [CLLocationCoordinate2D], in graph: RoadGraph) -> RoadMatch? {
        RoadMatch(
            line: line,
            stretches: pieces.map { piece in
                let edge = graph.edges[Int(piece.edge)]
                return RoadMatch.Stretch(
                    edge: piece.edge, wayID: edge.osmWayID,
                    fromNode: graph.nodes[Int(edge.from)].osmID, toNode: graph.nodes[Int(edge.to)].osmID,
                    start: piece.start, end: piece.end, isFilled: false
                )
            },
            positions: [], distanceMeters: 600, filledMeters: 0, uncertainMeters: 0,
            offRoadMeters: offRoadMeters, confidence: 1
        )
    }
}

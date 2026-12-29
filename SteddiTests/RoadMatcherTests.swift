import Testing
import Foundation
import CoreLocation
@testable import Steddi

/// An invented interchange, in meters east and north of a point in open country.
enum RoadFixture {
    static let origin = CLLocationCoordinate2D(latitude: 38.5, longitude: -98.5)
    static let freeway: OSMNodeID = 100
    static let frontage: OSMNodeID = 110
    static let exitRamp: OSMNodeID = 120
    static let entranceRamp: OSMNodeID = 121
    static let crossStreet: OSMNodeID = 130
    static let sideStreet: OSMNodeID = 140

    static func at(_ east: Double, _ north: Double) -> CLLocationCoordinate2D {
        let up = RouteGeometry.offsetCoordinate(origin, distanceMeters: abs(north), bearingDegrees: north >= 0 ? 0 : 180)
        return RouteGeometry.offsetCoordinate(up, distanceMeters: abs(east), bearingDegrees: east >= 0 ? 90 : 270)
    }

    private static let nodes: [(id: Int, east: Double, north: Double)] = [
        (1, 0, 0), (2, 1000, 0), (3, 2000, 0), (4, 3000, 0), (5, 4000, 0),
        (11, 0, -30), (12, 1600, -30), (13, 2000, -30), (14, 2400, -30), (15, 3200, -30), (16, 4000, -30),
        (21, 1300, -15), (22, 2700, -15), (31, 2000, -530), (41, 3200, -530),
    ]

    private static let ways: [(id: OSMNodeID, nodes: [Int], tags: String)] = [
        (freeway, [1, 2, 3, 4, 5], #""highway":"motorway","oneway":"yes","maxspeed":"65 mph""#),
        (frontage, [11, 12, 13, 14, 15, 16], #""highway":"secondary","maxspeed":"40 mph""#),
        (exitRamp, [2, 21, 12], #""highway":"motorway_link","oneway":"yes""#),
        (entranceRamp, [14, 22, 4], #""highway":"motorway_link","oneway":"yes""#),
        (crossStreet, [13, 31], #""highway":"tertiary""#),
        (sideStreet, [15, 41], #""highway":"residential""#),
    ]

    static let json: String = {
        var elements = nodes.map { node -> String in
            let place = at(node.east, node.north)
            return #"{"type":"node","id":\#(node.id),"lat":\#(place.latitude),"lon":\#(place.longitude)}"#
        }
        elements += ways.map { way in
            #"{"type":"way","id":\#(way.id),"nodes":[\#(way.nodes.map(String.init).joined(separator: ","))],"tags":{\#(way.tags)}}"#
        }
        elements.append(
            #"{"type":"relation","id":900,"tags":{"type":"restriction","restriction":"no_right_turn"},"members":["#
                + #"{"type":"way","ref":110,"role":"from"},{"type":"node","ref":15,"role":"via"},{"type":"way","ref":140,"role":"to"}]}"#
        )
        return #"{"elements":[\#(elements.joined(separator: ","))]}"#
    }()

    static let roads: OverpassGraphResponse = {
        (try? JSONDecoder().decode(OverpassGraphResponse.self, from: Data(json.utf8))) ?? OverpassGraphResponse(elements: [])
    }()

    static let graph = RoadGraphBuilder.buildGraph(from: roads)

    static func line(_ path: [(Double, Double)]) -> [CLLocationCoordinate2D] {
        path.map { at($0.0, $0.1) }
    }

    /// A place every `speed` meters along a path, one second apart.
    static func walk(_ path: [(Double, Double)], speed: Double) -> [(time: Double, east: Double, north: Double)] {
        var out: [(time: Double, east: Double, north: Double)] = []
        var time = 0.0
        var carry = 0.0
        for (a, b) in zip(path, path.dropFirst()) {
            let length = ((b.0 - a.0) * (b.0 - a.0) + (b.1 - a.1) * (b.1 - a.1)).squareRoot()
            var done = carry
            while done <= length {
                out.append((time, a.0 + (b.0 - a.0) * done / length, a.1 + (b.1 - a.1) * done / length))
                time += 1
                done += speed
            }
            carry = done - length
        }
        return out
    }

    /// Fixes along a path, pushed sideways by `north` meters and swaying 4 m around that.
    static func fixes(
        _ path: [(Double, Double)],
        speed: Double,
        north: Double = 0,
        accuracy: Double = 10,
        skipping: (Double, Double) -> Bool = { _, _ in false }
    ) -> [RoadFix] {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        return walk(path, speed: speed).enumerated().compactMap { index, spot in
            guard !skipping(spot.east, spot.north) else { return nil }
            let k = Double(index)
            return RoadFix(
                coordinate: at(spot.east + 4 * sin(k * 0.7), spot.north + north + 4 * cos(k * 1.3)),
                accuracy: accuracy,
                timestamp: start.addingTimeInterval(spot.time),
                speed: speed
            )
        }
    }

    /// What the gyro would report on a drive along a path: the heading turned so far, with a slow drift.
    static func motion(_ path: [(Double, Double)], speed: Double) -> [RoadMotion] {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let spots = walk(path, speed: speed)
        var yaw = 0.0
        var heading: Double?
        return spots.enumerated().map { index, spot -> RoadMotion in
            let next = spots[min(index + 1, spots.count - 1)]
            let east = next.east - spot.east, north = next.north - spot.north
            let now = (east * east + north * north).squareRoot() > 0.5 ? atan2(east, north) * 180 / .pi : heading
            if let heading, let now {
                yaw += RoadReckoning.wrap(now - heading)
            }
            heading = now ?? heading
            yaw += 0.02
            return RoadMotion(timestamp: start.addingTimeInterval(spot.time), yawDegrees: yaw, isStopped: false, isSteady: true)
        }
    }

    static func wayIDs(of match: RoadMatch) -> [OSMNodeID] {
        match.stretches.map(\.wayID).reduce(into: [OSMNodeID]()) { if $0.last != $1 { $0.append($1) } }
    }

    static func furthest(_ points: [CLLocationCoordinate2D], from path: [(Double, Double)]) -> Double {
        let road = line(path)
        return points.map { CommuteRouteCheck.distance(from: $0, to: road) }.max() ?? .infinity
    }
}

@Suite("A trace is placed on the road it was driven on")
struct RoadMatcherTests {
    private let freeway: [(Double, Double)] = [(0, 0), (4000, 0)]
    private let frontage: [(Double, Double)] = [(0, -30), (4000, -30)]
    private let exitToCrossStreet: [(Double, Double)] = [
        (0, 0), (1000, 0), (1300, -15), (1600, -30), (2000, -30), (2000, -530),
    ]

    @Test("A freeway drive with every fix pulled 12 m toward the frontage road stays on the freeway")
    func freewayBesideFrontageRoad() throws {
        let match = try #require(RoadMatcher.match(RoadFixture.fixes(freeway, speed: 28, north: -12), on: RoadFixture.graph))
        #expect(RoadFixture.wayIDs(of: match) == [RoadFixture.freeway])
        #expect(RoadFixture.furthest(match.line, from: freeway) <= 2)
        #expect(match.filledMeters == 0)
        #expect(match.positions.count == RoadFixture.fixes(freeway, speed: 28, north: -12).count)
    }

    @Test("A frontage road drive with every fix pulled 12 m toward the freeway stays on the frontage road")
    func frontageRoadBesideFreeway() throws {
        let match = try #require(RoadMatcher.match(RoadFixture.fixes(frontage, speed: 13, north: 12), on: RoadFixture.graph))
        #expect(RoadFixture.wayIDs(of: match) == [RoadFixture.frontage])
        #expect(RoadFixture.furthest(match.line, from: frontage) <= 2)
    }

    @Test("Driving west beside a one-way eastbound freeway is never placed on the freeway")
    func oneWayIsObeyed() throws {
        let westbound = Array(frontage.reversed())
        let match = try #require(RoadMatcher.match(RoadFixture.fixes(westbound, speed: 13, north: 20), on: RoadFixture.graph))
        #expect(RoadFixture.wayIDs(of: match) == [RoadFixture.frontage])
    }

    @Test("GPS lost from the freeway, down the exit and round a corner is filled along those roads")
    func gapFollowsConnectedRoads() throws {
        let fixes = RoadFixture.fixes(exitToCrossStreet, speed: 20) { east, north in east > 600 && north > -300 }
        let match = try #require(RoadMatcher.match(fixes, on: RoadFixture.graph))
        #expect(RoadFixture.wayIDs(of: match) == [
            RoadFixture.freeway, RoadFixture.exitRamp, RoadFixture.frontage, RoadFixture.crossStreet,
        ])
        #expect(RoadFixture.furthest(match.line, from: exitToCrossStreet) <= 2)
        #expect(CommuteRouteCheck.distance(from: RoadFixture.at(1300, -15), to: match.line) <= 2)
        #expect(CommuteRouteCheck.distance(from: RoadFixture.at(2000, -30), to: match.line) <= 2)
        #expect(match.filledMeters > 1000)
        #expect(match.uncertainMeters == 0)
        #expect(match.stretches.contains { $0.isFilled && $0.wayID == RoadFixture.exitRamp })
    }

    @Test("A banned turn is never used to join the two sides of a gap")
    func turnBanIsObeyed() throws {
        let graph = RoadFixture.graph
        let into = try #require(graph.edges.indices.first {
            graph.edges[$0].osmWayID == RoadFixture.frontage && graph.nodes[Int(graph.edges[$0].to)].osmID == 15
                && graph.nodes[Int(graph.edges[$0].from)].osmID == 14
        })
        let out = try #require(graph.edges.indices.first {
            graph.edges[$0].osmWayID == RoadFixture.sideStreet && graph.nodes[Int(graph.edges[$0].from)].osmID == 15
        })
        let net = RoadNet(graph, latitude: RoadFixture.origin.latitude)
        #expect(!net.canMove(from: EdgeIndex(into), to: EdgeIndex(out)))

        let path: [(Double, Double)] = [(2400, -30), (3200, -30), (3200, -530)]
        let fixes = RoadFixture.fixes(path, speed: 13) { east, north in east > 3000 && north > -200 }
        if let match = RoadMatcher.match(fixes, on: graph) {
            for (a, b) in zip(match.stretches, match.stretches.dropFirst()) {
                #expect(!(a.edge == EdgeIndex(into) && b.edge == EdgeIndex(out)))
            }
        }
    }

    @Test("A fix with no road in reach is set aside and the rest still match")
    func strayFixIsSetAside() throws {
        var fixes = RoadFixture.fixes(freeway, speed: 28)
        fixes[40].coordinate = RoadFixture.at(1100, 900)
        let match = try #require(RoadMatcher.match(fixes, on: RoadFixture.graph))
        #expect(RoadFixture.wayIDs(of: match) == [RoadFixture.freeway])
        #expect(RoadFixture.furthest(match.line, from: freeway) <= 2)
    }

    @Test("A drive with no roads near it gives no match")
    func noRoads() {
        let far: [(Double, Double)] = [(0, 5000), (4000, 5000)]
        #expect(RoadMatcher.match(RoadFixture.fixes(far, speed: 20), on: RoadFixture.graph) == nil)
    }

    @Test("A saved line with no times is traced onto its roads in order")
    func lineWithoutTimes() throws {
        let match = try #require(RoadLineMatcher().match(RoadFixture.line(exitToCrossStreet), in: RoadFixture.graph))
        #expect(RoadFixture.wayIDs(of: match) == [
            RoadFixture.freeway, RoadFixture.exitRamp, RoadFixture.frontage, RoadFixture.crossStreet,
        ])
        #expect(RoadFixture.furthest(match.line, from: exitToCrossStreet) <= 2)
    }

    @Test("Live: fixes on the freeway give the freeway with high confidence")
    func liveOnFreeway() throws {
        var live = LiveRoadMatcher()
        for spot in RoadFixture.walk(freeway, speed: 28) {
            let fix = RoadFix(
                coordinate: RoadFixture.at(spot.east, spot.north), accuracy: 5,
                timestamp: Date(timeIntervalSince1970: 1_800_000_000 + spot.time), speed: 28, course: 90
            )
            let found = live.update(fix, on: RoadFixture.graph)
            let position = try #require(found)
            #expect(position.wayID == RoadFixture.freeway)
            if (300...800).contains(spot.east) { #expect(position.confidence > 0.9) }
        }
    }

    @Test("Live: fixes halfway between the freeway and the frontage road give low confidence, not a confident guess")
    func liveBetweenParallelRoads() throws {
        var live = LiveRoadMatcher()
        for spot in RoadFixture.walk(freeway, speed: 28) where spot.east <= 900 {
            let fix = RoadFix(
                coordinate: RoadFixture.at(spot.east, -15), accuracy: 10,
                timestamp: Date(timeIntervalSince1970: 1_800_000_000 + spot.time), speed: 15, course: 90
            )
            let found = live.update(fix, on: RoadFixture.graph)
            let position = try #require(found)
            if (300...800).contains(spot.east) { #expect(position.confidence < 0.7) }
        }
    }

    @Test("Live: the car stays on connected roads when fixes drift toward the parallel road")
    func liveKeepsToConnectedRoad() throws {
        var live = LiveRoadMatcher()
        for spot in RoadFixture.walk(freeway, speed: 28) where spot.east <= 900 {
            let drift = (400...500).contains(spot.east) ? -22.0 : 0
            let fix = RoadFix(
                coordinate: RoadFixture.at(spot.east, drift), accuracy: 10,
                timestamp: Date(timeIntervalSince1970: 1_800_000_000 + spot.time), speed: 28, course: 90
            )
            let found = live.update(fix, on: RoadFixture.graph)
            let position = try #require(found)
            if spot.east < 400 || spot.east > 600 { #expect(position.wayID == RoadFixture.freeway) }
        }
    }
}

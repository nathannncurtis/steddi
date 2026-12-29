import Testing
import Foundation
import CoreLocation
@testable import Steddi

/// A small road network and the fixes of one drive, laid out in meters east and north of a point in open desert.
private struct RoadReplay {
    struct Row {
        let fix: RoadFix
        let position: RoadPosition?
        let along: Double
        let offLine: Double
    }

    struct Malformed: Error {
        let line: String
    }

    let route: [CLLocationCoordinate2D]
    let graph: RoadGraph
    let match: RoadMatch
    private(set) var rows: [Row] = []

    static func point(_ east: Double, _ north: Double) -> CLLocationCoordinate2D {
        let degrees = 180 / Double.pi / 6_371_000
        return CLLocationCoordinate2D(
            latitude: 35 + north * degrees,
            longitude: -116 + east * degrees / cos(35 * Double.pi / 180)
        )
    }

    private static func point(_ text: Substring) throws -> CLLocationCoordinate2D {
        let parts = text.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 2 else { throw Malformed(line: String(text)) }
        return point(parts[0], parts[1])
    }

    private static func number(_ text: Substring) throws -> Double {
        guard let value = Double(text) else { throw Malformed(line: String(text)) }
        return value
    }

    /// W id kind points: a road. S: the route's roads in order, forward or reversed. L: the route line.
    /// F seconds point accuracy speed course along offLine, then the matched road, its point, bearing, distance, confidence.
    init(_ trace: String) throws {
        var nodeIDs: [Substring: Int64] = [:]
        var elements: [OverpassGraphResponse.Element] = []
        var ends: [Int64: (first: Int64, last: Int64)] = [:]
        var routeRoads: [Substring] = []
        var line: [CLLocationCoordinate2D] = []
        var fixLines: [[Substring]] = []

        for text in trace.split(separator: "\n") {
            let words = text.split(separator: " ")
            switch words[0] {
            case "W":
                guard let id = Int64(words[1]) else { throw Malformed(line: String(text)) }
                var nodes: [Int64] = []
                for word in words.dropFirst(3) {
                    if let known = nodeIDs[word] {
                        nodes.append(known)
                        continue
                    }
                    let node = Int64(nodeIDs.count + 1)
                    nodeIDs[word] = node
                    nodes.append(node)
                    let place = try Self.point(word)
                    elements.append(.init(type: "node", id: node, tags: nil, nodes: nil, lat: place.latitude, lon: place.longitude))
                }
                let kind = words[2]
                var tags = ["highway": kind.contains("s") ? "service" : "secondary"]
                if kind.contains("o") { tags["oneway"] = "yes" }
                if kind.contains("t") { tags["tunnel"] = "yes" }
                elements.append(.init(type: "way", id: id, tags: tags, nodes: nodes, lat: nil, lon: nil))
                ends[id] = (nodes[0], nodes[nodes.count - 1])
            case "S":
                routeRoads = Array(words.dropFirst())
            case "L":
                line = try words.dropFirst().map { try Self.point($0) }
            case "F":
                fixLines.append(words)
            default:
                throw Malformed(line: String(text))
            }
        }

        let built = RoadGraphBuilder.buildGraph(from: OverpassGraphResponse(elements: elements))
        func edge(_ road: Substring) throws -> (index: EdgeIndex, way: Int64, from: Int64, to: Int64) {
            guard let way = Int64(road.dropLast()), let pair = ends[way] else { throw Malformed(line: String(road)) }
            let (from, to) = road.hasSuffix("f") ? (pair.first, pair.last) : (pair.last, pair.first)
            let start = try #require(built.osmToIndex[from])
            let end = try #require(built.osmToIndex[to])
            let index = try #require(built.outEdgeRange(of: start).first {
                built.edges[Int($0)].to == end && built.edges[Int($0)].osmWayID == way
            })
            return (index, way, from, to)
        }

        var matchedLine: [CLLocationCoordinate2D] = []
        var stretches: [RoadMatch.Stretch] = []
        for road in routeRoads {
            let found = try edge(road)
            matchedLine += built.geometry(of: found.index)
            stretches.append(.init(
                edge: found.index, wayID: found.way, fromNode: found.from, toNode: found.to,
                start: 0, end: 1, isFilled: false
            ))
        }
        graph = built
        route = line
        match = RoadMatch(
            line: matchedLine, stretches: stretches, positions: [],
            distanceMeters: RouteGeometry.cumulativeDistances(matchedLine).last ?? 0,
            filledMeters: 0, uncertainMeters: 0, offRoadMeters: 0, confidence: 1
        )

        for words in fixLines {
            var position: RoadPosition?
            if words[8] != "-" {
                let found = try edge(words[8])
                position = RoadPosition(
                    edge: found.index, wayID: found.way, fromNode: found.from, toNode: found.to, fraction: 0,
                    coordinate: try Self.point(words[9]), bearing: try Self.number(words[10]),
                    distanceMeters: try Self.number(words[11]), confidence: try Self.number(words[12])
                )
            }
            let seconds = try Self.number(words[1])
            var course: Double?
            if words[5] != "-" { course = try Self.number(words[5]) }
            rows.append(Row(
                fix: RoadFix(
                    coordinate: try Self.point(words[2]), accuracy: try Self.number(words[3]),
                    timestamp: Date(timeIntervalSince1970: 1_800_000_000 + seconds),
                    speed: try Self.number(words[4]), course: course
                ),
                position: position,
                along: try Self.number(words[6]), offLine: try Self.number(words[7])
            ))
        }
    }

    var track: RouteRoadTrack { RouteRoadTrack(polyline: route, match: match, graph: graph) }

    func verdicts(on roads: RoadGraph?, mayReport: Bool = true) -> [RoadVerdict] {
        var detector = RoadDeviationDetector(track: track)
        return rows.map {
            detector.update(
                $0.fix, reading: RoadReading(position: $0.position, graph: roads),
                along: $0.along, offLine: $0.offLine, mayReport: mayReport
            )
        }
    }

    /// First fix at which 80 m for five fixes in a row would have been reached.
    var fixedDistanceDetection: Int? {
        var count = 0
        for (index, row) in rows.enumerated() {
            count = row.offLine > 80 ? count + 1 : 0
            if count == 5 { return index }
        }
        return nil
    }
}

private extension Array where Element == RoadVerdict {
    var firstDeviation: (index: Int, kind: RoadDeviation)? {
        for (index, verdict) in enumerated() {
            if case .offRoute(let kind) = verdict { return (index, kind) }
        }
        return nil
    }
}

@Suite("Leaving the route's roads")
struct RoadDeviationDetectorTests {

    @Test("A car that leaves the route is caught before 80 meters for five fixes would catch it",
          arguments: RoadDeviationTraces.leaving)
    func leaving(_ trace: RoadDeviationTraces.Leaving) throws {
        let replay = try RoadReplay(trace.drive)
        let found = try #require(replay.verdicts(on: replay.graph).firstDeviation)
        #expect(abs(found.index - trace.detectedAt) <= 1)
        #expect(found.index >= trace.leavesAt)
        #expect(found.kind == trace.kind)
        if let old = replay.fixedDistanceDetection { #expect(found.index < old) }
    }

    @Test("Lots, pumps, tunnels and lanes beside a frontage road raise no alarm",
          arguments: RoadDeviationTraces.staying)
    func staying(_ trace: RoadDeviationTraces.Staying) throws {
        let replay = try RoadReplay(trace.drive)
        #expect(replay.verdicts(on: replay.graph).firstDeviation == nil)
    }

    private func missedTurn() throws -> RoadReplay {
        try RoadReplay(#require(RoadDeviationTraces.leaving.first { $0.name == "missed turn" }).drive)
    }

    @Test("Without cached roads the detector leaves the decision to distance and course")
    func noRoads() throws {
        let replay = try missedTurn()
        #expect(replay.verdicts(on: nil).allSatisfy { $0 == .undecided })
    }

    @Test("Nothing is reported while reports are held")
    func heldReports() throws {
        let replay = try missedTurn()
        #expect(replay.verdicts(on: replay.graph, mayReport: false).firstDeviation == nil)
    }

    @Test("A car still off the route after a failed reroute is reported again")
    func reportsAgain() throws {
        let replay = try missedTurn()
        var detector = RoadDeviationDetector(track: replay.track)
        var reports = 0
        for row in replay.rows {
            let verdict = detector.update(
                row.fix, reading: RoadReading(position: row.position, graph: replay.graph),
                along: row.along, offLine: row.offLine
            )
            if case .offRoute = verdict {
                reports += 1
                detector.rearm()
            }
        }
        #expect(reports >= 2)
    }

    @Test("Fixes too poor to place the car decide nothing")
    func poorFixes() throws {
        let replay = try missedTurn()
        var detector = RoadDeviationDetector(track: replay.track)
        for row in replay.rows {
            var fix = row.fix
            fix.accuracy = 120
            let verdict = detector.update(
                fix, reading: RoadReading(position: row.position, graph: replay.graph),
                along: row.along, offLine: row.offLine
            )
            #expect(verdict == .undecided)
        }
    }

    @Test("A fix far off its road is set aside while the matcher has a road along the route")
    func farOffFix() throws {
        let replay = try RoadReplay(#require(RoadDeviationTraces.staying.first { $0.name == "freeway beside a frontage road" }).drive)
        var detector = RoadDeviationDetector(track: replay.track)
        for row in replay.rows {
            guard let position = row.position, row.fix.course != nil else { continue }
            let torn = RoadPosition(
                edge: position.edge, wayID: position.wayID, fromNode: position.fromNode, toNode: position.toNode,
                fraction: position.fraction, coordinate: position.coordinate, bearing: position.bearing,
                distanceMeters: position.distanceMeters, confidence: 0.55
            )
            let matched = detector.update(
                row.fix, reading: RoadReading(position: torn, graph: replay.graph),
                along: row.along, offLine: 4.5 * row.fix.accuracy
            )
            let unmatched = detector.update(
                row.fix, reading: .noRoad, along: row.along, offLine: 4.5 * row.fix.accuracy
            )
            #expect(matched == .setAside)
            #expect(unmatched == .undecided)
        }
        #expect(detector.deviation == nil)
    }

    @Test("A torn matcher adds no evidence")
    func tornMatcher() throws {
        let replay = try missedTurn()
        var detector = RoadDeviationDetector(track: replay.track)
        for row in replay.rows {
            let torn = row.position.map {
                RoadPosition(
                    edge: $0.edge, wayID: $0.wayID, fromNode: $0.fromNode, toNode: $0.toNode, fraction: $0.fraction,
                    coordinate: $0.coordinate, bearing: $0.bearing, distanceMeters: $0.distanceMeters, confidence: 0.5
                )
            }
            _ = detector.update(
                row.fix, reading: RoadReading(position: torn, graph: replay.graph),
                along: row.along, offLine: row.offLine
            )
        }
        #expect(detector.deviation == nil)
    }
}

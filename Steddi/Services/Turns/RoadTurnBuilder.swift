import Foundation
import CoreLocation

/// Builds the maneuver list from the roads driven. A maneuver is announced where another way
/// onward competes with the one taken, so a road that only curves or changes name stays silent.
struct RoadTurnBuilder {

    /// - Parameter line: The geometry guidance will follow, when it is not the roads' own.
    /// - Returns: A depart, the maneuvers and the arrival, or nil when there is nothing to drive.
    static func maneuvers(
        along path: RoadPath,
        in graph: RoadGraph,
        line: [CLLocationCoordinate2D]? = nil
    ) -> [Maneuver]? {
        guard !path.pieces.isEmpty else { return nil }
        let builder = RoadTurnBuilder(path, graph)
        guard builder.length > 1 else { return nil }
        return builder.placed(combined(builder.drafts(), builder), on: line ?? builder.line)
    }

    private static let headingWindow = 25.0
    private static let turnDegrees = 45.0
    private static let bearDegrees = 20.0
    private static let sharpDegrees = 120.0
    private static let uTurnDegrees = 150.0
    private static let forkGapDegrees = 60.0
    private static let slipRoadMeters = 200.0
    private static let expresswaySpeed: Float = 22

    private enum Join { case node, reversal, gap }

    private struct Draft {
        var kind: ManeuverKind
        var side: ManeuverSide = .none
        var degrees: Double = 0
        /// The piece driven up to the maneuver and the one it leads onto.
        var from: Int
        var to: Int
        var along: Double
        var onto: String?
        var text: String
        var trait: ManeuverTrait?
    }

    private let graph: RoadGraph
    private let pieces: [RoadPath.Piece]
    private let shapes: [[CLLocationCoordinate2D]]
    private let joins: [Join]
    private let starts: [Double]
    private let ends: [Double]
    private let arrivals: [NodeIndex: [EdgeIndex]]

    private var length: Double { ends.last ?? 0 }

    private var line: [CLLocationCoordinate2D] {
        var out: [CLLocationCoordinate2D] = []
        for shape in shapes {
            let joinsUp = out.last.flatMap { last in
                shape.first.map { RouteGeometry.haversineDistance(from: last, to: $0) < 1 }
            } ?? false
            out.append(contentsOf: joinsUp ? shape.dropFirst() : shape[...])
        }
        return out
    }

    private init(_ path: RoadPath, _ graph: RoadGraph) {
        self.graph = graph
        pieces = path.pieces
        shapes = path.pieces.map { Self.cut(Self.shape($0.edge, in: graph), from: $0.start, to: $0.end) }

        var joins: [Join] = [.node]
        var starts: [Double] = []
        var ends: [Double] = []
        for i in pieces.indices {
            var start = ends.last ?? 0
            if i > 0 {
                let join = Self.join(pieces[i - 1], pieces[i], in: graph)
                joins.append(join)
                if join == .gap, let left = shapes[i - 1].last, let resumed = shapes[i].first {
                    start += RouteGeometry.haversineDistance(from: left, to: resumed)
                }
            }
            starts.append(start)
            ends.append(start + (RouteGeometry.cumulativeDistances(shapes[i]).last ?? 0))
        }
        self.joins = joins
        self.starts = starts
        self.ends = ends

        let junctions = Set(pieces.map { graph.edges[Int($0.edge)].from })
        var arrivals: [NodeIndex: [EdgeIndex]] = [:]
        for (index, edge) in graph.edges.enumerated() where junctions.contains(edge.to) {
            arrivals[edge.to, default: []].append(EdgeIndex(index))
        }
        self.arrivals = arrivals
    }

    private static func join(_ a: RoadPath.Piece, _ b: RoadPath.Piece, in graph: RoadGraph) -> Join {
        if CorridorValidator.reverseTwin(of: a.edge, in: graph) == b.edge { return .reversal }
        let meets = graph.edges[Int(a.edge)].to == graph.edges[Int(b.edge)].from
        return meets && a.end > 0.999 && b.start < 0.001 ? .node : .gap
    }

    // MARK: - Junctions

    private func drafts() -> [Draft] {
        var drafts: [Draft] = []
        var i = 1
        while i < pieces.count {
            switch joins[i] {
            case .reversal:
                drafts.append(uTurn(from: i - 1, to: i))
                i += 1
            case .gap:
                if let draft = rejoin(i) { drafts.append(draft) }
                i += 1
            case .node:
                let (draft, next) = junction(i)
                if let draft { drafts.append(draft) }
                i = next
            }
        }
        return drafts
    }

    /// The maneuver from piece `i - 1` onto piece `i`, and the next piece to look at.
    private func junction(_ i: Int) -> (Draft?, Int) {
        let a = edge(i - 1), b = edge(i)
        if b.attrs.contains(.roundabout) {
            return a.attrs.contains(.roundabout) ? (nil, i + 1) : roundabout(i)
        }
        if a.attrs.contains(.roundabout) {
            let onto = signs(i).onto
            return (draft(.roundabout, i, onto: onto, text: "Exit the roundabout" + Self.onto(onto)), i + 1)
        }

        let others = waysOnward(i)
        if isLink(piece(i)), !isLink(piece(i - 1)) || crossesStreetToRamp(i, others) { return ramp(i, others) }

        let degrees = turn(piece(i - 1), piece(i))
        if isLink(piece(i - 1)), !isLink(piece(i)), others.isEmpty, abs(degrees) < Self.turnDegrees,
           let beside = mainline(into: i) {
            let onto = RoadSigns.title(of: piece(i), in: graph)
            let side: ManeuverSide = Self.signed(approach(piece(i - 1)) - approach(beside)) < 0 ? .left : .right
            var merge = draft(.merge, i, side: side, degrees: degrees, onto: onto, text: "Merge" + Self.onto(onto))
            merge.trait = .onlyWay
            return (merge, i + 1)
        }
        if isFreeway(piece(i - 1)) || isLink(piece(i - 1)), isFreeway(piece(i)) || isLink(piece(i)) {
            let mainlines = isFreeway(piece(i - 1)) && isFreeway(piece(i))
            let rivals = others.filter { isFreeway($0) || (!mainlines && isLink($0)) }
            let near = rivals.filter { abs(turn(piece(i - 1), $0) - degrees) <= Self.forkGapDegrees }
            if !near.isEmpty {
                var split = fork(i, degrees: degrees, rivals: near)
                if isFreeway(piece(i - 1)) { split.trait = .freewaySplit }
                return (split, i + 1)
            }
            if abs(degrees) < Self.turnDegrees { return (nil, i + 1) }
        }
        return (street(i, degrees: degrees, others: others), i + 1)
    }

    /// Ordinary streets: silent on the natural way on, a turn or a fork otherwise.
    private func street(_ i: Int, degrees: Double, others: [EdgeIndex]) -> Draft? {
        let a = piece(i - 1), b = piece(i)
        let stays = RoadSigns.isSameRoad(a, b, in: graph)
        let bend = abs(degrees)
        let rivals = others.filter { !(stays && attrs($0).contains(.isService) && !attrs(b).contains(.isService)) }
        let angles = rivals.map { turn(a, $0) }

        if bend >= Self.turnDegrees {
            if rivals.isEmpty {
                // One legal way on, yet across another road it is still a turn to the driver.
                return !stays && crossesAnotherRoad(i) ? angled(i, degrees) : nil
            }
            let roadBends = stays && bend < 60
                && angles.allSatisfy { abs($0) >= bend && abs($0 - degrees) >= Self.turnDegrees }
            return roadBends ? nil : angled(i, degrees)
        }

        let competing = zip(rivals, angles).filter { rival, angle in
            if isLink(rival), !isLink(a), !isLink(b) { return false }
            guard abs(angle - degrees) <= Self.turnDegrees || abs(angle) < bend else { return false }
            return !isNaturalWay(from: a, onto: b, bend: bend, stays: stays, over: rival, bend: abs(angle))
        }
        guard !competing.isEmpty else { return nil }
        if bend >= Self.bearDegrees, competing.contains(where: { abs($0.1) < bend }) { return angled(i, degrees) }
        return fork(i, degrees: degrees, rivals: competing.map { $0.0 })
    }

    private func isNaturalWay(
        from a: EdgeIndex, onto b: EdgeIndex, bend: Double, stays: Bool,
        over rival: EdgeIndex, bend rivalBend: Double
    ) -> Bool {
        let rivalStays = RoadSigns.isSameRoad(a, rival, in: graph)
        if stays, !rivalStays { return bend <= rivalBend + 15 }
        if rivalStays, !stays { return false }
        let clearlyStraighter = bend + Self.bearDegrees <= rivalBend
        return clearlyStraighter && roadClass(b).rawValue <= roadClass(rival).rawValue + 1
    }

    private func angled(_ i: Int, _ degrees: Double) -> Draft {
        turnDraft(from: i - 1, to: i, at: starts[i], degrees)
    }

    private func turnDraft(from: Int, to: Int, at along: Double, _ degrees: Double) -> Draft {
        let stays = RoadSigns.isSameRoad(piece(from), piece(to), in: graph)
        let bend = abs(degrees)
        if bend >= Self.uTurnDegrees, stays { return uTurn(from: from, to: to, at: along) }
        let side: ManeuverSide = degrees < 0 ? .left : .right
        let kind: ManeuverKind = bend >= Self.sharpDegrees ? .sharp : (bend >= Self.turnDegrees ? .turn : .bear)
        let verb = kind == .sharp ? "Turn sharp" : (kind == .turn ? "Turn" : "Bear")
        let (road, toward) = signs(to)
        let text = "\(verb) \(side.rawValue)" + Self.onto(road, staying: stays) + Self.toward(toward)
        return Draft(kind: kind, side: side, degrees: degrees, from: from, to: to, along: along, onto: road, text: text)
    }

    private func fork(_ i: Int, degrees: Double, rivals: [EdgeIndex]) -> Draft {
        let gaps = rivals.map { degrees - turn(piece(i - 1), $0) }
        let side: ManeuverSide
        if gaps.allSatisfy({ $0 > 0 }) {
            side = .right
        } else if gaps.allSatisfy({ $0 < 0 }) {
            side = .left
        } else {
            side = .none
        }
        let (road, toward) = signs(i)
        let stays = !isLink(piece(i)) && RoadSigns.isSameRoad(piece(i - 1), piece(i), in: graph)
        let text = (side == .none ? "Keep to the middle at the fork" : "Keep \(side.rawValue)")
            + Self.onto(road, staying: stays) + Self.toward(toward)
        return draft(.fork, i, side: side, degrees: degrees, onto: road, text: text)
    }

    private func uTurn(from: Int, to: Int, at along: Double? = nil) -> Draft {
        Draft(
            kind: .uturn, degrees: 180, from: from, to: to, along: along ?? starts[to],
            onto: RoadSigns.title(of: piece(to), in: graph), text: "Make a U-turn"
        )
    }

    /// Back on mapped roads after a stretch the map does not have.
    private func rejoin(_ i: Int) -> Draft? {
        let degrees = turn(piece(i - 1), piece(i))
        return abs(degrees) >= Self.turnDegrees ? angled(i, degrees) : nil
    }

    // MARK: - Ramps

    /// Where the ramp that starts at piece `i` stops, and the piece it lands on when the route goes on.
    private func rampEnd(_ i: Int) -> (end: Int, landing: Int?) {
        let end = pieces.indices.first { $0 > i && (joins[$0] != .node || !isLink(piece($0))) } ?? pieces.count
        return (end, end < pieces.count && joins[end] == .node ? end : nil)
    }

    /// Off one ramp, straight over a street and up the next.
    private func crossesStreetToRamp(_ i: Int, _ others: [EdgeIndex]) -> Bool {
        guard others.contains(where: { !attrs($0).contains(.isService) }), others.allSatisfy({ !isLink($0) }),
              let landing = rampEnd(i).landing else { return false }
        return attrs(piece(landing)).contains(.isMotorway)
    }

    private func ramp(_ i: Int, _ others: [EdgeIndex]) -> (Draft?, Int) {
        let a = piece(i - 1)
        let (end, landing) = rampEnd(i)
        let isLong = ends[end - 1] - starts[i] > Self.slipRoadMeters
        let isExit = attrs(a).contains(.isMotorway) || graph.label(of: piece(i))?.exitNumber != nil
            || (isFreeway(a) && isLong)
        let degrees = turn(a, piece(i))

        if isExit {
            return (others.isEmpty ? nil : exit(i, degrees: degrees, others: others, landing: landing), i + 1)
        }
        guard !others.isEmpty || crossesAnotherRoad(i) else { return (nil, i + 1) }
        let ontoFreeway = landing.map { attrs(piece($0)).contains(.isMotorway) } ?? false
        if isLong || ontoFreeway {
            let side = rampSide(degrees, against: others, from: a)
            var (road, toward) = signs(i)
            if road == nil, let landing, isFreeway(piece(landing)) { road = RoadSigns.title(of: piece(landing), in: graph) }
            if road == toward { toward = nil }
            let text = "Take the ramp" + (side == .none ? "" : " on the \(side.rawValue)")
                + Self.onto(road) + Self.toward(toward)
            return (draft(.rampOn, i, side: side, degrees: degrees, onto: road, text: text), i + 1)
        }

        guard let landing else { return (street(i, degrees: degrees, others: others), i + 1) }
        if edge(landing).attrs.contains(.roundabout) { return (nil, landing) }
        // A slip road round a corner is one turn onto the street it ends at.
        let whole = Self.signed(departure(piece(landing)) - approach(a))
        let threshold = RoadSigns.isSameRoad(a, piece(landing), in: graph) ? Self.turnDegrees : Self.bearDegrees
        guard abs(whole) >= threshold else { return (nil, landing + 1) }
        return (turnDraft(from: i - 1, to: landing, at: starts[i], whole), landing + 1)
    }

    private func exit(_ i: Int, degrees: Double, others: [EdgeIndex], landing: Int?) -> Draft {
        let mainlines = others.filter { !isLink($0) }
        let side = rampSide(degrees, against: mainlines.isEmpty ? others : mainlines, from: piece(i - 1))
        let (road, places) = signs(i)
        var toward = places
        if road == nil, toward == nil, let landing { toward = RoadSigns.title(of: piece(landing), in: graph) }
        let number = graph.label(of: piece(i))?.exitNumber.map { "exit \($0)" } ?? "the exit"
        let text = "Take \(number)" + (side == .left ? " on the left" : "") + Self.onto(road) + Self.toward(toward)
        return draft(.exit, i, side: side, degrees: degrees, onto: road, text: text)
    }

    /// Which side a ramp leaves on is relative to the road it leaves, however shallow its angle.
    private func rampSide(_ degrees: Double, against others: [EdgeIndex], from a: EdgeIndex) -> ManeuverSide {
        let nearest = others.map { turn(a, $0) }.min { abs($0 - degrees) < abs($1 - degrees) }
        if abs(degrees) < Self.turnDegrees, let nearest, abs(nearest - degrees) <= Self.forkGapDegrees {
            return degrees < nearest ? .left : .right
        }
        return abs(degrees) < 15 ? .none : (degrees < 0 ? .left : .right)
    }

    private func mainline(into i: Int) -> EdgeIndex? {
        arrivals[edge(i).from]?.first { other in
            other != piece(i - 1) && !isLink(other) && !attrs(other).contains(.privateAccess)
                && !isWayBack(other, from: piece(i)) && abs(turn(other, piece(i))) < Self.turnDegrees
        }
    }

    // MARK: - Roundabouts

    private func roundabout(_ i: Int) -> (Draft?, Int) {
        let out = pieces.indices.first { $0 > i && (joins[$0] != .node || !edge($0).attrs.contains(.roundabout)) }
            ?? pieces.count
        guard out < pieces.count, joins[out] == .node else {
            return (draft(.roundabout, i, text: "Enter the roundabout"), out)
        }
        let passed = (i..<(out - 1)).reduce(0) { count, k in
            count + graph.outEdgeRange(of: edge(k).to).filter {
                attrs($0).isDisjoint(with: [.roundabout, .privateAccess])
            }.count
        }
        let onto = signs(out).onto
        let text = "At the roundabout, take the \(Self.ordinal(passed + 1)) exit" + Self.onto(onto)
        var draft = self.draft(.roundabout, i, onto: onto, text: text)
        draft.to = out
        return (draft, out + 1)
    }

    private static func ordinal(_ number: Int) -> String {
        switch number {
        case 1: return "1st"
        case 2: return "2nd"
        case 3: return "3rd"
        default: return "\(number)th"
        }
    }

    // MARK: - Ways onward

    /// Legal ways on from the start of piece `i`, other than the one driven and turning back.
    private func waysOnward(_ i: Int) -> [EdgeIndex] {
        let incoming = piece(i - 1)
        return graph.outEdgeRange(of: edge(i).from).filter { out in
            out != piece(i) && !attrs(out).contains(.privateAccess)
                && !isWayBack(out, from: incoming) && !graph.isTurnBanned(from: incoming, to: out)
        }
    }

    /// Whether a road the driver may not take meets the start of piece `i`.
    private func crossesAnotherRoad(_ i: Int) -> Bool {
        let incoming = piece(i - 1), outgoing = piece(i)
        let node = edge(i).from
        let leaving = graph.outEdgeRange(of: node).contains {
            $0 != outgoing && !isWayBack($0, from: incoming) && !attrs($0).contains(.privateAccess)
        }
        return leaving || (arrivals[node] ?? []).contains {
            $0 != incoming && !isWayBack($0, from: outgoing) && !attrs($0).contains(.privateAccess)
        }
    }

    private func isWayBack(_ a: EdgeIndex, from b: EdgeIndex) -> Bool {
        let one = graph.edges[Int(a)], other = graph.edges[Int(b)]
        return one.osmWayID == other.osmWayID && one.from == other.to && one.to == other.from
    }

    private func piece(_ i: Int) -> EdgeIndex { pieces[i].edge }
    private func edge(_ i: Int) -> GraphEdge { graph.edges[Int(pieces[i].edge)] }
    private func attrs(_ e: EdgeIndex) -> EdgeAttributes { graph.edges[Int(e)].attrs }
    private func roadClass(_ e: EdgeIndex) -> RoadClass { graph.edges[Int(e)].roadClass }
    private func isLink(_ e: EdgeIndex) -> Bool { attrs(e).contains(.link) }

    private func isFreeway(_ e: EdgeIndex) -> Bool {
        let edge = graph.edges[Int(e)]
        return edge.attrs.contains(.isMotorway)
            || (edge.roadClass == .trunk && edge.attrs.contains(.oneway) && edge.freeFlowSpeedMPS >= Self.expresswaySpeed)
    }

    // MARK: - Wording

    private func draft(
        _ kind: ManeuverKind, _ i: Int, side: ManeuverSide = .none, degrees: Double = 0,
        onto: String? = nil, text: String
    ) -> Draft {
        Draft(kind: kind, side: side, degrees: degrees, from: i - 1, to: i, along: starts[i], onto: onto, text: text)
    }

    /// The road piece `i` puts the driver on, and the places its sign names.
    private func signs(_ i: Int) -> (onto: String?, toward: String?) {
        guard isLink(piece(i)) else {
            return (
                RoadSigns.title(of: piece(i), in: graph),
                isFreeway(piece(i)) ? RoadSigns.destination(graph.label(of: piece(i))) : nil
            )
        }
        var k = i
        // Sign text is often mapped a little way up the ramp, but only up to its next split.
        while k < pieces.count, isLink(piece(k)), k == i || (joins[k] == .node && waysOnward(k).isEmpty) {
            let label = graph.label(of: piece(k))
            let road = RoadSigns.destinationRoad(label), places = RoadSigns.destination(label)
            if road != nil || places != nil { return (road, places == road ? nil : places) }
            k += 1
        }
        return (RoadSigns.title(of: piece(i), in: graph), nil)
    }

    private static func onto(_ road: String?, staying: Bool = false) -> String {
        road.map { (staying ? " to stay on " : " onto ") + $0 } ?? ""
    }

    private static func toward(_ places: String?) -> String {
        places.map { " toward " + $0 } ?? ""
    }

    // MARK: - Turns made in two parts

    /// Crossing a median, or rounding a corner mapped as two nodes, is one maneuver to the driver.
    private static func combined(_ drafts: [Draft], _ builder: RoadTurnBuilder) -> [Draft] {
        var out: [Draft] = []
        for draft in drafts {
            guard let last = out.last, let joined = builder.joined(last, draft) else {
                out.append(draft)
                continue
            }
            out[out.count - 1] = joined
        }
        return out
    }

    private func joined(_ first: Draft, _ second: Draft) -> Draft? {
        let turns: Set<ManeuverKind> = [.turn, .bear, .sharp]
        guard turns.contains(first.kind), turns.contains(second.kind),
              first.side == second.side, first.to == second.from || first.to + 1 == second.from else { return nil }
        let gap = second.along - first.along
        let total = first.degrees + second.degrees
        if gap <= 60, abs(total) >= Self.uTurnDegrees, abs(total) <= 210,
           RoadSigns.isSameRoad(piece(first.from), piece(second.to), in: graph) {
            return uTurn(from: first.from, to: second.to, at: first.along)
        }
        let between = piece(first.to)
        let isOneCorner = RoadSigns.title(of: between, in: graph) == nil
            || RoadSigns.isSameRoad(between, piece(second.to), in: graph)
        guard gap <= 20, isOneCorner, abs(total) < Self.uTurnDegrees else { return nil }
        return turnDraft(from: first.from, to: second.to, at: first.along, total)
    }

    // MARK: - Placing on the line

    private func placed(_ drafts: [Draft], on line: [CLLocationCoordinate2D]) -> [Maneuver]? {
        let cumulative = RouteGeometry.cumulativeDistances(line)
        guard line.count >= 2, let total = cumulative.last, total > 1 else { return nil }
        let scale = total / length

        func point(_ along: Double) -> CLLocationCoordinate2D {
            RouteGeometry.coordinate(atDistance: along, polyline: line, cumulative: cumulative) ?? line[0]
        }

        var maneuvers: [Maneuver] = []
        var previous = (line: 0.0, path: 0.0)
        func add(_ kind: ManeuverKind, _ side: ManeuverSide, at along: Double, path: Double, road: String?, _ text: String, trait: ManeuverTrait? = nil) {
            maneuvers.append(Maneuver(
                id: maneuvers.count,
                along: along,
                coordinate: point(along),
                kind: kind,
                side: side,
                bearingIn: along > 0 ? RouteGeometry.bearing(from: point(along - Self.headingWindow), to: point(along)) : nil,
                bearingOut: along < total ? RouteGeometry.bearing(from: point(along), to: point(along + Self.headingWindow)) : nil,
                roadAfter: road,
                display: text,
                spoken: SpokenText.normalize(text),
                symbol: ManeuverText.symbol(kind: kind, side: side),
                leadDistance: along - previous.line,
                plannedLeadSeconds: seconds(from: previous.path, to: path),
                trait: trait
            ))
            previous = (along, path)
        }

        let road = isLink(piece(0)) ? nil : RoadSigns.title(of: piece(0), in: graph)
        let heading = CustomRouteBuilder.cardinalDirection(
            RouteGeometry.bearing(from: line[0], to: point(Self.headingWindow))
        )
        add(.depart, .none, at: 0, path: 0, road: road, "Head \(heading)" + (road.map { " on \($0)" } ?? ""))
        for draft in drafts {
            let spot = shapes[draft.from + 1].first ?? line[0]
            let along = Self.position(
                of: spot, near: draft.along * scale, after: previous.line + (maneuvers.count > 1 ? 1 : 0),
                line: line, cumulative: cumulative
            )
            guard along >= 1, along <= total - 1 else { continue }
            add(draft.kind, draft.side, at: along, path: draft.along, road: draft.onto, draft.text, trait: draft.trait)
        }
        add(.arrive, .none, at: total, path: length, road: nil, "Arrive at your destination")
        return maneuvers
    }

    /// Where on `line` a junction sits, looking only around where the drive reaches it, so a
    /// route that passes the same junction twice keeps both passes apart.
    private static func position(
        of spot: CLLocationCoordinate2D, near expected: Double, after floor: Double,
        line: [CLLocationCoordinate2D], cumulative: [Double]
    ) -> Double {
        let total = cumulative[cumulative.count - 1]
        let reach = max(80, total * 0.03)
        var best = (along: max(floor, min(expected, total)), score: 60.0)
        for i in 0..<(line.count - 1) where cumulative[i + 1] >= max(floor, expected - reach) && cumulative[i] <= expected + reach {
            let hit = RouteGeometry.projectOntoSegment(point: spot, segStart: line[i], segEnd: line[i + 1])
            let along = cumulative[i] + hit.t * (cumulative[i + 1] - cumulative[i])
            let score = hit.distance + abs(along - expected) * 0.02
            if along >= floor, score < best.score { best = (along, score) }
        }
        return best.along
    }

    private func seconds(from lower: Double, to upper: Double) -> TimeInterval? {
        var total = 0.0
        for i in pieces.indices where ends[i] > lower && starts[i] < upper {
            let speed = Double(edge(i).freeFlowSpeedMPS)
            guard speed > 0 else { return nil }
            total += (min(upper, ends[i]) - max(lower, starts[i])) / speed
        }
        return total
    }

    // MARK: - Geometry

    private func turn(_ a: EdgeIndex, _ b: EdgeIndex) -> Double {
        Self.signed(departure(b) - approach(a))
    }

    private func approach(_ e: EdgeIndex) -> Double {
        let shape = Self.shape(e, in: graph)
        let cumulative = RouteGeometry.cumulativeDistances(shape)
        let before = RouteGeometry.coordinate(
            atDistance: (cumulative.last ?? 0) - Self.headingWindow, polyline: shape, cumulative: cumulative
        ) ?? shape[0]
        return RouteGeometry.bearing(from: before, to: shape[shape.count - 1])
    }

    private func departure(_ e: EdgeIndex) -> Double {
        let shape = Self.shape(e, in: graph)
        let after = RouteGeometry.coordinate(
            atDistance: Self.headingWindow, polyline: shape, cumulative: RouteGeometry.cumulativeDistances(shape)
        ) ?? shape[shape.count - 1]
        return RouteGeometry.bearing(from: shape[0], to: after)
    }

    private static func signed(_ degrees: Double) -> Double {
        let wrapped = RouteGeometry.normalizeBearing(degrees)
        return wrapped > 180 ? wrapped - 360 : wrapped
    }

    private static func shape(_ e: EdgeIndex, in graph: RoadGraph) -> [CLLocationCoordinate2D] {
        let drawn = Array(graph.geometry(of: e))
        if drawn.count >= 2 { return drawn }
        let edge = graph.edges[Int(e)]
        return [graph.nodes[Int(edge.from)].coordinate, graph.nodes[Int(edge.to)].coordinate]
    }

    private static func cut(_ shape: [CLLocationCoordinate2D], from: Double, to: Double) -> [CLLocationCoordinate2D] {
        guard from > 0 || to < 1 else { return shape }
        let cumulative = RouteGeometry.cumulativeDistances(shape)
        let total = cumulative.last ?? 0
        func point(_ distance: Double) -> CLLocationCoordinate2D {
            RouteGeometry.coordinate(atDistance: distance, polyline: shape, cumulative: cumulative) ?? shape[0]
        }
        let inside = shape.indices.filter { cumulative[$0] > total * from && cumulative[$0] < total * to }.map { shape[$0] }
        return [point(total * from)] + inside + [point(total * to)]
    }
}

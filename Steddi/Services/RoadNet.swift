import Foundation
import CoreLocation

/// A road graph laid flat in meters, with the searches the matcher runs on it.
struct RoadNet: Sendable {
    struct Point: Sendable {
        var x: Double
        var y: Double

        func distance(to other: Point) -> Double {
            let dx = other.x - x, dy = other.y - y
            return (dx * dx + dy * dy).squareRoot()
        }
    }

    struct Candidate: Sendable {
        let edge: EdgeIndex
        let fraction: Double
        let point: Point
        let bearing: Double
        let distance: Double
    }

    /// How one target of a search was reached. `last` is the edge driven just before the target's.
    struct Arrival: Sendable {
        static let sameEdge: EdgeIndex = -2

        let cost: Double
        let length: Double
        let seconds: Double
        let last: EdgeIndex
        /// Times the way there moved onto a road of another class.
        let changes: Int
    }

    struct Found: Sendable {
        var arrivals: [Int: Arrival] = [:]
        var previous: [EdgeIndex: EdgeIndex] = [:]
    }

    struct Rules: Sendable {
        var byTime = false
        var favored: Set<EdgeIndex>?
        var turnSeconds = 0.0
    }

    static let fallbackSpeed = 11.0

    let graph: RoadGraph
    private let flat: [Point]
    private let kx: Double
    private let ky: Double

    init(_ graph: RoadGraph, latitude: Double) {
        self.graph = graph
        let radius = 6_371_000.0
        let kx = cos(latitude * .pi / 180) * .pi / 180 * radius
        let ky = Double.pi / 180 * radius
        self.kx = kx
        self.ky = ky
        flat = graph.geometry.map { Point(x: $0.longitude * kx, y: $0.latitude * ky) }
    }

    func point(_ coordinate: CLLocationCoordinate2D) -> Point {
        Point(x: coordinate.longitude * kx, y: coordinate.latitude * ky)
    }

    func coordinate(_ point: Point) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: point.y / ky, longitude: point.x / kx)
    }

    static func bearing(from a: Point, to b: Point) -> Double {
        RouteGeometry.normalizeBearing(atan2(b.x - a.x, b.y - a.y) * 180 / .pi)
    }

    static func angle(_ a: Double, _ b: Double) -> Double {
        let d = abs(a - b).truncatingRemainder(dividingBy: 360)
        return d > 180 ? 360 - d : d
    }

    // MARK: - Edges

    func shape(of edge: EdgeIndex) -> ArraySlice<Point> {
        guard edge >= 0, Int(edge) < graph.edges.count else { return [] }
        let range = graph.edges[Int(edge)].geometryRange
        guard range.lowerBound >= 0, Int(range.upperBound) <= flat.count, range.lowerBound < range.upperBound else { return [] }
        return flat[Int(range.lowerBound)..<Int(range.upperBound)]
    }

    func length(of edge: EdgeIndex) -> Double {
        graph.edges[Int(edge)].lengthMeters
    }

    func speed(of edge: EdgeIndex) -> Double {
        let speed = Double(graph.edges[Int(edge)].freeFlowSpeedMPS)
        return speed > 0 ? speed : Self.fallbackSpeed
    }

    func isMinor(_ edge: EdgeIndex) -> Bool {
        let roadClass = graph.edges[Int(edge)].roadClass
        return roadClass == .service || roadClass == .livingStreet
    }

    func entryBearing(of edge: EdgeIndex) -> Double? {
        let points = shape(of: edge)
        guard points.count >= 2 else { return nil }
        return Self.bearing(from: points[points.startIndex], to: points[points.startIndex + 1])
    }

    func exitBearing(of edge: EdgeIndex) -> Double? {
        let points = shape(of: edge)
        guard points.count >= 2 else { return nil }
        return Self.bearing(from: points[points.endIndex - 2], to: points[points.endIndex - 1])
    }

    func isTurn(from a: EdgeIndex, to b: EdgeIndex, over degrees: Double) -> Bool {
        guard let out = exitBearing(of: a), let into = entryBearing(of: b) else { return false }
        return Self.angle(out, into) > degrees
    }

    func turns(along edges: [EdgeIndex], over degrees: Double) -> Int {
        zip(edges, edges.dropFirst()).filter { isTurn(from: $0, to: $1, over: degrees) }.count
    }

    /// Turn bans hold, and the car turns back on itself only at a dead end.
    func canMove(from a: EdgeIndex, to b: EdgeIndex) -> Bool {
        if graph.isTurnBanned(from: a, to: b) { return false }
        let from = graph.edges[Int(a)], to = graph.edges[Int(b)]
        let doublesBack = to.to == from.from && to.osmWayID == from.osmWayID
            && abs(to.lengthMeters - from.lengthMeters) < 0.5
        return !doublesBack || graph.outEdgeRange(of: from.to).count <= 1
    }

    func edges(near point: Point, within meters: Double) -> [EdgeIndex] {
        let place = coordinate(point)
        guard GraphSpatialIndex.isIndexable(place) else { return [] }
        let lat = GraphSpatialIndex.cellIndex(place.latitude), lon = GraphSpatialIndex.cellIndex(place.longitude)
        let reach = GraphSpatialIndex.cellSearchRadius(forMaxDistanceMeters: meters, atLatitude: place.latitude)
        var found = Set<EdgeIndex>()
        for dLat in -reach...reach {
            for dLon in -reach...reach {
                if let cell = graph.snapIndex.grid[GraphSpatialIndex.Cell(lat: lat + dLat, lon: lon + dLon)] {
                    found.formUnion(cell)
                }
            }
        }
        return found.sorted()
    }

    func project(_ point: Point, onto edge: EdgeIndex) -> Candidate? {
        let points = Array(shape(of: edge))
        guard points.count >= 2 else { return nil }
        var total = 0.0
        for i in 0..<(points.count - 1) { total += points[i].distance(to: points[i + 1]) }
        guard total > 0 else { return nil }
        var best: Candidate?
        var along = 0.0
        for i in 0..<(points.count - 1) {
            let a = points[i], b = points[i + 1]
            let dx = b.x - a.x, dy = b.y - a.y
            let squared = dx * dx + dy * dy
            let t = squared == 0 ? 0 : max(0, min(1, ((point.x - a.x) * dx + (point.y - a.y) * dy) / squared))
            let spot = Point(x: a.x + t * dx, y: a.y + t * dy)
            let distance = point.distance(to: spot)
            let segment = squared.squareRoot()
            if distance < (best?.distance ?? .infinity) - 1e-6 {
                best = Candidate(
                    edge: edge, fraction: (along + t * segment) / total, point: spot,
                    bearing: Self.bearing(from: a, to: b), distance: distance
                )
            }
            along += segment
        }
        return best
    }

    /// The nearest place on each segment of an edge that is within reach.
    func projections(of point: Point, onto edge: EdgeIndex, within meters: Double) -> [Candidate] {
        let points = Array(shape(of: edge))
        guard points.count >= 2 else { return [] }
        var total = 0.0
        for i in 0..<(points.count - 1) { total += points[i].distance(to: points[i + 1]) }
        guard total > 0 else { return [] }
        var out: [Candidate] = []
        var along = 0.0
        for i in 0..<(points.count - 1) {
            let a = points[i], b = points[i + 1]
            let dx = b.x - a.x, dy = b.y - a.y
            let squared = dx * dx + dy * dy
            let segment = squared.squareRoot()
            defer { along += segment }
            guard segment > 0 else { continue }
            let t = max(0, min(1, ((point.x - a.x) * dx + (point.y - a.y) * dy) / squared))
            let spot = Point(x: a.x + t * dx, y: a.y + t * dy)
            let distance = point.distance(to: spot)
            guard distance <= meters else { continue }
            out.append(Candidate(
                edge: edge, fraction: (along + t * segment) / total, point: spot,
                bearing: Self.bearing(from: a, to: b), distance: distance
            ))
        }
        return out
    }

    /// Edges with the same key are one road to a driver.
    func roadKey(of edge: EdgeIndex) -> String {
        let label = graph.label(of: edge)
        return "\(graph.edges[Int(edge)].roadClass.rawValue)|\(label?.name ?? label?.ref ?? "")"
    }

    func candidates(near point: Point, within meters: Double, limit: Int) -> [Candidate] {
        let all = edges(near: point, within: meters)
            .compactMap { project(point, onto: $0) }
            .filter { $0.distance <= meters }
            .sorted { $0.distance == $1.distance ? $0.edge < $1.edge : $0.distance < $1.distance }
        return Array(all.prefix(limit))
    }

    func slice(_ edge: EdgeIndex, from start: Double, to end: Double) -> [Point] {
        let points = Array(shape(of: edge))
        guard points.count >= 2 else { return [] }
        var total = 0.0
        for i in 0..<(points.count - 1) { total += points[i].distance(to: points[i + 1]) }
        let first = start * total, last = end * total
        var out: [Point] = []
        var along = 0.0
        for i in 0..<(points.count - 1) {
            let a = points[i], b = points[i + 1]
            let segment = a.distance(to: b)
            if segment > 0, along + segment >= first, along <= last {
                let t0 = max(0, (first - along) / segment), t1 = min(1, (last - along) / segment)
                let p0 = Point(x: a.x + t0 * (b.x - a.x), y: a.y + t0 * (b.y - a.y))
                let p1 = Point(x: a.x + t1 * (b.x - a.x), y: a.y + t1 * (b.y - a.y))
                if out.last.map({ $0.distance(to: p0) > 1e-6 }) ?? true { out.append(p0) }
                if let tail = out.last, tail.distance(to: p1) > 1e-6 { out.append(p1) }
            }
            along += segment
        }
        return out
    }

    // MARK: - Searches

    private func seconds(on edge: EdgeIndex) -> Double {
        length(of: edge) / speed(of: edge)
    }

    private func weight(of edge: EdgeIndex, rules: Rules) -> Double {
        let plain = rules.byTime ? seconds(on: edge) : length(of: edge)
        return rules.favored?.contains(edge) == true ? plain * 0.8 : plain
    }

    /// Cheapest ways from a place on `source` to places on other edges, by meters or by seconds.
    func search(
        from source: EdgeIndex,
        at fraction: Double,
        to targets: [(edge: EdgeIndex, fraction: Double)],
        bound: Double,
        rules: Rules
    ) -> Found {
        struct Best {
            var cost: Double
            var length: Double
            var seconds: Double
            var changes: Int
        }
        var wanted: [EdgeIndex: [(index: Int, fraction: Double)]] = [:]
        for (index, target) in targets.enumerated() { wanted[target.edge, default: []].append((index, target.fraction)) }

        var found = Found()
        let sourceWeight = weight(of: source, rules: rules)
        let sourceSeconds = seconds(on: source)
        for target in wanted[source] ?? [] where target.fraction >= fraction {
            let part = target.fraction - fraction
            found.arrivals[target.index] = Arrival(
                cost: sourceWeight * part, length: length(of: source) * part,
                seconds: sourceSeconds * part, last: Arrival.sameEdge, changes: 0
            )
        }

        let rest = 1 - fraction
        var best: [EdgeIndex: Best] = [
            source: Best(cost: sourceWeight * rest, length: length(of: source) * rest, seconds: sourceSeconds * rest, changes: 0)
        ]
        found.previous[source] = -1
        var heap = CostHeap()
        heap.push(sourceWeight * rest, source)
        var settled = Set<EdgeIndex>()

        while let (cost, edge) = heap.pop() {
            guard settled.insert(edge).inserted, let here = best[edge] else { continue }
            if cost > bound { break }
            if found.arrivals.count == targets.count, found.arrivals.values.allSatisfy({ $0.cost <= cost }) { break }
            for out in graph.outEdgeRange(of: graph.edges[Int(edge)].to) where canMove(from: edge, to: out) {
                let turn = rules.turnSeconds > 0 && isTurn(from: edge, to: out, over: 45) ? rules.turnSeconds : 0
                let outWeight = weight(of: out, rules: rules)
                let outSeconds = seconds(on: out)
                let changes = here.changes + (graph.edges[Int(out)].roadClass == graph.edges[Int(edge)].roadClass ? 0 : 1)
                for target in wanted[out] ?? [] {
                    let arrival = Arrival(
                        cost: cost + turn + outWeight * target.fraction,
                        length: here.length + length(of: out) * target.fraction,
                        seconds: here.seconds + turn + outSeconds * target.fraction,
                        last: edge,
                        changes: changes
                    )
                    if arrival.cost < found.arrivals[target.index]?.cost ?? .infinity {
                        found.arrivals[target.index] = arrival
                    }
                }
                let next = cost + turn + outWeight
                if next < best[out]?.cost ?? .infinity {
                    best[out] = Best(
                        cost: next, length: here.length + length(of: out),
                        seconds: here.seconds + turn + outSeconds, changes: changes
                    )
                    found.previous[out] = edge
                    heap.push(next, out)
                }
            }
        }
        return found
    }

    /// Edges driven from the source up to and including `last`.
    func path(to last: EdgeIndex, in found: Found) -> [EdgeIndex] {
        var out: [EdgeIndex] = []
        var edge = last
        while edge >= 0, out.count <= found.previous.count {
            out.append(edge)
            edge = found.previous[edge] ?? -1
        }
        return out.reversed()
    }

    /// The quickest way to a target when the edges in `chosen` cost `penalty` times as much,
    /// with its real time: a second way through, if there is one.
    func detour(
        from source: EdgeIndex,
        at fraction: Double,
        to target: (edge: EdgeIndex, fraction: Double),
        around chosen: Set<EdgeIndex>,
        penalty: Double,
        bound: Double
    ) -> (seconds: Double, edges: [EdgeIndex])? {
        func cost(_ edge: EdgeIndex) -> Double {
            seconds(on: edge) * (chosen.contains(edge) ? penalty : 1)
        }
        var best: [EdgeIndex: Double] = [source: cost(source) * (1 - fraction)]
        var previous: [EdgeIndex: EdgeIndex] = [source: -1]
        var heap = CostHeap()
        heap.push(best[source] ?? 0, source)
        var settled = Set<EdgeIndex>()
        var hit: (cost: Double, last: EdgeIndex)?

        while let (reached, edge) = heap.pop() {
            guard settled.insert(edge).inserted else { continue }
            if reached > bound { break }
            if let hit, hit.cost <= reached { break }
            for out in graph.outEdgeRange(of: graph.edges[Int(edge)].to) where canMove(from: edge, to: out) {
                if out == target.edge {
                    let arrival = reached + cost(out) * target.fraction
                    if arrival < hit?.cost ?? .infinity { hit = (arrival, edge) }
                }
                let next = reached + cost(out)
                if next < best[out] ?? .infinity {
                    best[out] = next
                    previous[out] = edge
                    heap.push(next, out)
                }
            }
        }
        guard let hit else { return nil }
        var edges: [EdgeIndex] = []
        var edge = hit.last
        while edge >= 0, edges.count <= previous.count {
            edges.append(edge)
            edge = previous[edge] ?? -1
        }
        edges = Array(edges.reversed().dropFirst()) + [target.edge]
        let whole = edges.dropLast().reduce(0.0) { $0 + seconds(on: $1) }
        return (whole + seconds(on: target.edge) * target.fraction, edges)
    }
}

private struct CostHeap {
    private var items: [(cost: Double, edge: EdgeIndex)] = []

    mutating func push(_ cost: Double, _ edge: EdgeIndex) {
        items.append((cost, edge))
        var child = items.count - 1
        while child > 0 {
            let parent = (child - 1) / 2
            guard items[child].cost < items[parent].cost else { break }
            items.swapAt(child, parent)
            child = parent
        }
    }

    mutating func pop() -> (Double, EdgeIndex)? {
        guard let top = items.first else { return nil }
        let last = items.removeLast()
        if !items.isEmpty {
            items[0] = last
            var parent = 0
            while true {
                let left = parent * 2 + 1, right = left + 1
                var smallest = parent
                if left < items.count, items[left].cost < items[smallest].cost { smallest = left }
                if right < items.count, items[right].cost < items[smallest].cost { smallest = right }
                if smallest == parent { break }
                items.swapAt(parent, smallest)
                parent = smallest
            }
        }
        return (top.cost, top.edge)
    }
}

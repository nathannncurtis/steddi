import Foundation
import CoreLocation

/// Places a trace on roads with a hidden Markov model: each fix has candidate places on nearby
/// roads, each pair of neighbors is joined along connected roads, and the cheapest chain wins.
enum RoadMatcher {
    enum Tuning {
        static let minSpacing = 20.0
        static let maxSpacing = 60.0
        static let spacingPerAccuracy = 2.0
        static let gapSeconds = 12.0
        static let gapMeters = 250.0
        static let reachMin = 50.0
        static let reachPerAccuracy = 3.0
        static let reachExtra = 20.0
        static let reachMax = 150.0
        static let maxCandidates = 32
        static let maxSkipped = 6
        static let sigmaFloor = 8.0
        static let courseSigma = 35.0
        static let courseCap = 8.0
        static let speedMargin = 1.15
        static let speedExtra = 2.0
        static let speedCap = 6.0
        static let minorRoadCost = 2.0
        static let turnCost = 1.5
        static let turnDegrees = 45.0
        static let hintBonus = 1.0
        static let hintReach = 20.0
        static let betaFloor = 12.0
        static let backwardSlack = 2.0
        static let maxSpeed = 45.0
        static let stepSlack = 250.0
        static let gapBoundMax = 12_000.0
        static let lateCost = 6.0
        static let gapTimeScale = 10.0
        static let changeCost = 1.0
        static let turnSeconds = 8.0
        static let detourPenalty = 1.6
        static let detourRatio = 1.2
        static let otherRoadMeters = 12.0
        static let slowRatio = 1.6
        static let slowExtra = 20.0
    }

    struct Sample: Sendable {
        let index: Int
        let point: RoadNet.Point
        let accuracy: Double
        let time: Double?
        let speed: Double?
        let course: Double?
    }

    struct Course: Sendable {
        let degrees: Double
        let sigma: Double
    }

    enum Join: Sendable {
        case backward
        case sameEdge
        case path
    }

    struct Move: Sendable {
        let cost: Double
        let length: Double
        let seconds: Double
        let join: Join
    }

    /// The joins between the candidates of two neighboring fixes, `moves[from][to]`.
    struct Step: Sendable {
        let isGap: Bool
        let elapsed: Double?
        let bound: Double
        let rules: RoadNet.Rules
        var moves: [[Move?]] = []
    }

    private struct Taken {
        let step: Step
        let moves: [Move?]
    }

    static func match(
        _ fixes: [RoadFix],
        on graph: RoadGraph,
        hints: [[CLLocationCoordinate2D]] = []
    ) -> RoadMatch? {
        guard fixes.count >= 2, !graph.edges.isEmpty else { return nil }
        let latitude = fixes.reduce(0) { $0 + $1.coordinate.latitude } / Double(fixes.count)
        let net = RoadNet(graph, latitude: latitude)
        let all = fixes.enumerated().map { sample($1, index: $0, in: net) }
        let samples = thinned(all)
        guard samples.count >= 2 else { return nil }

        let courses = samples.indices.map { course(at: $0, in: samples) }
        let places = samples.map { candidates(for: $0, in: net) }
        var offRoad = 0.0
        for k in 1..<samples.count where places[k].isEmpty {
            offRoad += samples[k - 1].point.distance(to: samples[k].point)
        }
        let usable = samples.indices.filter { !places[$0].isEmpty }
        guard usable.count >= 2 else { return nil }
        let favored: Set<EdgeIndex>? = hints.isEmpty ? nil : hintEdges(hints, in: net)

        var costs = places[usable[0]].map { emission(of: $0, for: samples[usable[0]], course: courses[usable[0]], favored: favored, in: net) }
        var used = [usable[0]]
        var back: [[Int]] = []
        var taken: [Taken] = []
        var margins: [Int: [Double]] = [:]
        var skipped = 0

        for k1 in usable.dropFirst() {
            let k0 = used[used.count - 1]
            let step = transitions(
                from: samples[k0], places[k0], to: samples[k1], places[k1], favored: favored, in: net
            )
            var next = [Double](repeating: .infinity, count: places[k1].count)
            var from = [Int](repeating: -1, count: places[k1].count)
            var moves = [Move?](repeating: nil, count: places[k1].count)
            for j in places[k1].indices {
                for i in places[k0].indices where costs[i] < .infinity {
                    guard let move = step.moves[i][j] else { continue }
                    let total = costs[i] + move.cost
                    if total < next[j] {
                        next[j] = total
                        from[j] = i
                        moves[j] = move
                    }
                }
                if next[j] < .infinity {
                    next[j] += emission(of: places[k1][j], for: samples[k1], course: courses[k1], favored: favored, in: net)
                }
            }
            guard let least = next.min(), least < .infinity else {
                // A fix no road leads to is set aside, and the next one is reached across it.
                skipped += 1
                if skipped > Tuning.maxSkipped { return nil }
                continue
            }
            skipped = 0
            costs = next.map { $0 - least }
            back.append(from)
            var slim = step
            slim.moves = []
            taken.append(Taken(step: slim, moves: moves))
            used.append(k1)
            margins[k1] = costs
        }
        guard used.count >= 2, let end = costs.indices.min(by: { costs[$0] < costs[$1] }) else { return nil }

        var choice = end
        var chosen = [choice]
        for n in stride(from: used.count - 1, to: 0, by: -1) {
            choice = back[n - 1][choice]
            guard choice >= 0 else { return nil }
            chosen.append(choice)
        }
        chosen.reverse()

        var builder = LineBuilder(net: net)
        var filled = 0.0
        var uncertain = 0.0
        for n in 0..<(used.count - 1) {
            let a = places[used[n]][chosen[n]], b = places[used[n + 1]][chosen[n + 1]]
            let step = taken[n].step
            guard let move = taken[n].moves[chosen[n + 1]] else { return nil }
            let isGap = step.isGap && move.join != .backward
            let isSlow = isGap && (step.elapsed.map { $0 > move.seconds * Tuning.slowRatio + Tuning.slowExtra } ?? false)
            switch move.join {
            case .backward:
                builder.stay(at: a)
            case .sameEdge:
                builder.add(a.edge, from: a.fraction, to: b.fraction, isFilled: isGap)
                if isGap {
                    filled += move.length
                    if isSlow { uncertain += move.length }
                }
            case .path:
                let found = net.search(
                    from: a.edge, at: a.fraction, to: [(b.edge, b.fraction)], bound: step.bound, rules: step.rules
                )
                guard let arrival = found.arrivals[0], arrival.last != RoadNet.Arrival.sameEdge else { return nil }
                let path = net.path(to: arrival.last, in: found)
                builder.add(a.edge, from: a.fraction, to: 1, isFilled: false)
                for edge in path.dropFirst() { builder.add(edge, from: 0, to: 1, isFilled: isGap) }
                builder.add(b.edge, from: 0, to: b.fraction, isFilled: false)
                guard isGap else { continue }
                filled += move.length
                if isSlow {
                    uncertain += move.length
                } else if step.elapsed != nil {
                    let inner = Set(path.dropFirst()).union([b.edge])
                    if let other = net.detour(
                        from: a.edge, at: a.fraction, to: (b.edge, b.fraction), around: inner,
                        penalty: Tuning.detourPenalty, bound: step.bound * Tuning.detourPenalty
                    ) {
                        let whole = other.edges.reduce(0.0) { $0 + net.length(of: $1) }
                        let shared = other.edges.filter { inner.contains($0) }.reduce(0.0) { $0 + net.length(of: $1) }
                        if whole > 0, shared / whole < 0.7, other.seconds <= move.seconds * Tuning.detourRatio {
                            uncertain += move.length
                        }
                    }
                }
            }
        }
        guard builder.line.count >= 2 else { return nil }

        var positions = [RoadPosition?](repeating: nil, count: fixes.count)
        var lowest = 1.0
        for (n, k) in used.enumerated() {
            let mine = places[k][chosen[n]]
            let sure = margins[k].map { confidence(in: mine, at: chosen[n], among: places[k], costs: $0, in: net) } ?? 1
            lowest = min(lowest, sure)
            positions[samples[k].index] = position(mine, confidence: sure, in: net)
        }

        let line = builder.line.map(net.coordinate)
        return RoadMatch(
            line: line,
            stretches: builder.stretches,
            positions: positions,
            distanceMeters: RouteGeometry.cumulativeDistances(line).last ?? 0,
            filledMeters: filled,
            uncertainMeters: uncertain,
            offRoadMeters: offRoad,
            confidence: lowest
        )
    }

    // MARK: - Fixes

    static func sample(_ fix: RoadFix, index: Int, in net: RoadNet) -> Sample {
        Sample(
            index: index,
            point: net.point(fix.coordinate),
            accuracy: max(0, fix.accuracy),
            time: fix.timestamp?.timeIntervalSinceReferenceDate,
            speed: fix.speed.flatMap { $0 >= 0 ? $0 : nil },
            course: fix.course.flatMap { $0 >= 0 ? $0 : nil }
        )
    }

    static func elapsed(from a: Sample, to b: Sample) -> Double? {
        guard let start = a.time, let end = b.time else { return nil }
        return end - start
    }

    /// Fixes closer together than their own error say more about the error than about the road.
    static func thinned(_ samples: [Sample]) -> [Sample] {
        var kept: [Sample] = []
        for (i, sample) in samples.enumerated() {
            guard let last = kept.last else {
                kept.append(sample)
                continue
            }
            let distance = last.point.distance(to: sample.point)
            let accuracy = max(sample.accuracy, last.accuracy)
            if let seconds = elapsed(from: last, to: sample), sample.speed != nil,
               distance > max(0, seconds) * Tuning.maxSpeed + 3 * accuracy {
                continue
            }
            let spacing = min(Tuning.maxSpacing, max(Tuning.minSpacing, Tuning.spacingPerAccuracy * accuracy))
            let isLast = i == samples.count - 1
            let isBeforeGap = !isLast && (elapsed(from: sample, to: samples[i + 1]).map { $0 > Tuning.gapSeconds } ?? false)
            if distance >= spacing || ((isBeforeGap || isLast) && distance >= Tuning.minSpacing / 2) {
                kept.append(sample)
            }
        }
        return kept
    }

    static func course(at k: Int, in samples: [Sample]) -> Course? {
        let sample = samples[k]
        if let course = sample.course, (sample.speed ?? 0) > 3 {
            return Course(degrees: course, sigma: Tuning.courseSigma)
        }
        var a = k > 0 ? samples[k - 1] : sample
        var b = k + 1 < samples.count ? samples[k + 1] : sample
        if let seconds = elapsed(from: a, to: sample), seconds > Tuning.gapSeconds { a = sample }
        if let seconds = elapsed(from: sample, to: b), seconds > Tuning.gapSeconds { b = sample }
        let span = a.point.distance(to: b.point)
        guard span >= Tuning.minSpacing, span <= 2.5 * Tuning.maxSpacing else { return nil }
        let error = atan2(1.5 * max(a.accuracy, b.accuracy), span) * 180 / .pi
        return Course(degrees: RoadNet.bearing(from: a.point, to: b.point), sigma: max(Tuning.courseSigma, error))
    }

    static func candidates(for sample: Sample, in net: RoadNet) -> [RoadNet.Candidate] {
        let reach = min(Tuning.reachMax, max(Tuning.reachMin, Tuning.reachPerAccuracy * sample.accuracy + Tuning.reachExtra))
        return net.candidates(near: sample.point, within: reach, limit: Tuning.maxCandidates)
    }

    // MARK: - Costs

    static func emission(
        of candidate: RoadNet.Candidate,
        for sample: Sample,
        course: Course?,
        favored: Set<EdgeIndex>?,
        in net: RoadNet
    ) -> Double {
        let sigma = max(Tuning.sigmaFloor, sample.accuracy)
        var cost = 0.5 * pow(candidate.distance / sigma, 2)
        if let course {
            cost += min(Tuning.courseCap, 0.5 * pow(RoadNet.angle(course.degrees, candidate.bearing) / course.sigma, 2))
        }
        if let speed = sample.speed, speed > 0 {
            let over = speed - (net.speed(of: candidate.edge) * Tuning.speedMargin + Tuning.speedExtra)
            if over > 0 { cost += min(Tuning.speedCap, 0.5 * pow(over / 4, 2)) }
        }
        if net.isMinor(candidate.edge) { cost += Tuning.minorRoadCost }
        if favored?.contains(candidate.edge) == true { cost -= Tuning.hintBonus }
        return cost
    }

    static func hintEdges(_ hints: [[CLLocationCoordinate2D]], in net: RoadNet) -> Set<EdgeIndex> {
        var marked = Set<EdgeIndex>()
        for hint in hints {
            let line = hint.map(net.point)
            for (a, b) in zip(line, line.dropFirst()) {
                let length = a.distance(to: b)
                guard length > 0 else { continue }
                let heading = RoadNet.bearing(from: a, to: b)
                let pieces = max(1, Int(length / 15))
                for piece in 0...pieces {
                    let t = Double(piece) / Double(pieces)
                    let spot = RoadNet.Point(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
                    for edge in net.edges(near: spot, within: Tuning.hintReach) {
                        guard let hit = net.project(spot, onto: edge), hit.distance <= Tuning.hintReach,
                              RoadNet.angle(heading, hit.bearing) <= 30 else { continue }
                        marked.insert(edge)
                    }
                }
            }
        }
        return marked
    }

    /// One entry per pair of candidates, nil where no connected road joins them in the time there was.
    static func transitions(
        from a: Sample,
        _ starts: [RoadNet.Candidate],
        to b: Sample,
        _ ends: [RoadNet.Candidate],
        favored: Set<EdgeIndex>?,
        in net: RoadNet
    ) -> Step {
        let straight = a.point.distance(to: b.point)
        let seconds = elapsed(from: a, to: b)
        let isGap = (seconds.map { $0 > Tuning.gapSeconds } ?? false) || straight > Tuning.gapMeters
        let isTimed = isGap && seconds != nil
        let accuracy = max(a.accuracy, b.accuracy)
        let targets = ends.map { (edge: $0.edge, fraction: $0.fraction) }

        let bound: Double
        if isTimed, let seconds {
            bound = seconds * 2 + 90
        } else if isGap {
            bound = min(Tuning.gapBoundMax, straight * 2 + 500)
        } else {
            bound = straight * 2 + Tuning.stepSlack + 2 * accuracy
        }
        let rules = RoadNet.Rules(
            byTime: isTimed, favored: isGap ? favored : nil, turnSeconds: isTimed ? Tuning.turnSeconds : 0
        )

        var step = Step(isGap: isGap, elapsed: seconds, bound: bound, rules: rules)
        step.moves = starts.map { start -> [Move?] in
            let found = net.search(from: start.edge, at: start.fraction, to: targets, bound: bound, rules: rules)
            return ends.indices.map { j -> Move? in
                let end = ends[j]
                // Creeping backward on the same road is error, not travel.
                if end.edge == start.edge, end.fraction < start.fraction {
                    let backward = (start.fraction - end.fraction) * net.length(of: start.edge)
                    if backward <= Tuning.backwardSlack * accuracy + 10 {
                        return Move(
                            cost: (straight + backward) / max(Tuning.betaFloor, accuracy), length: 0, seconds: 0, join: .backward
                        )
                    }
                }
                guard let arrival = found.arrivals[j] else { return nil }
                let join: Join = arrival.last == RoadNet.Arrival.sameEdge ? .sameEdge : .path
                var cost: Double
                if isGap {
                    cost = abs(arrival.length - straight) / max(Tuning.betaFloor * 4, 0.25 * straight)
                        + arrival.seconds / Tuning.gapTimeScale + Tuning.changeCost * Double(arrival.changes)
                    if let seconds, seconds > 0, arrival.seconds > seconds {
                        cost += Tuning.lateCost * min(4, (arrival.seconds - seconds) / max(10, 0.3 * seconds))
                    }
                } else {
                    cost = abs(arrival.length - straight) / max(Tuning.betaFloor, accuracy)
                    if let seconds, seconds > 0, arrival.length / seconds > Tuning.maxSpeed { return nil }
                    if join == .path {
                        let edges = net.path(to: arrival.last, in: found) + [end.edge]
                        cost += Tuning.turnCost * Double(net.turns(along: edges, over: Tuning.turnDegrees))
                    }
                }
                return Move(cost: cost, length: arrival.length, seconds: arrival.seconds, join: join)
            }
        }
        return step
    }

    // MARK: - Results

    /// 0.5 when a place on another road explains the fixes as well as this one does.
    static func confidence(
        in mine: RoadNet.Candidate,
        at index: Int,
        among candidates: [RoadNet.Candidate],
        costs: [Double],
        in net: RoadNet
    ) -> Double {
        var nearest = Double.infinity
        for (other, cost) in zip(candidates, costs) where cost < nearest {
            guard let onMine = net.project(other.point, onto: mine.edge),
                  onMine.distance > Tuning.otherRoadMeters else { continue }
            nearest = cost
        }
        guard nearest < .infinity else { return 1 }
        let margin = max(-30, min(30, nearest - costs[index]))
        return 1 / (1 + exp(-margin))
    }

    static func position(_ candidate: RoadNet.Candidate, confidence: Double, in net: RoadNet) -> RoadPosition {
        let edge = net.graph.edges[Int(candidate.edge)]
        return RoadPosition(
            edge: candidate.edge,
            wayID: edge.osmWayID,
            fromNode: net.graph.nodes[Int(edge.from)].osmID,
            toNode: net.graph.nodes[Int(edge.to)].osmID,
            fraction: candidate.fraction,
            coordinate: net.coordinate(candidate.point),
            bearing: candidate.bearing,
            distanceMeters: candidate.distance,
            confidence: confidence
        )
    }

    private struct LineBuilder {
        let net: RoadNet
        var line: [RoadNet.Point] = []
        var stretches: [RoadMatch.Stretch] = []
        private var reached: (edge: EdgeIndex, fraction: Double)?

        init(net: RoadNet) {
            self.net = net
        }

        mutating func stay(at candidate: RoadNet.Candidate) {
            if line.isEmpty { add(candidate.edge, from: candidate.fraction, to: candidate.fraction, isFilled: false) }
        }

        /// The line never runs back over road it has covered.
        mutating func add(_ edge: EdgeIndex, from start: Double, to end: Double, isFilled: Bool) {
            var start = start
            if let reached, reached.edge == edge, start <= reached.fraction, end >= start {
                start = reached.fraction
                if end <= start, !line.isEmpty { return }
            }
            let end = max(start, end)
            var points = net.slice(edge, from: start, to: end)
            if points.isEmpty, let spot = net.slice(edge, from: 0, to: 1).first { points = [spot] }
            for point in points where line.last.map({ $0.distance(to: point) > 0.01 }) ?? true {
                line.append(point)
            }
            reached = (edge, end)

            let road = net.graph.edges[Int(edge)]
            if let last = stretches.last, last.edge == edge, last.isFilled == isFilled, start <= last.end + 1e-9 {
                stretches[stretches.count - 1] = RoadMatch.Stretch(
                    edge: edge, wayID: last.wayID, fromNode: last.fromNode, toNode: last.toNode,
                    start: last.start, end: max(last.end, end), isFilled: isFilled
                )
            } else {
                stretches.append(RoadMatch.Stretch(
                    edge: edge, wayID: road.osmWayID,
                    fromNode: net.graph.nodes[Int(road.from)].osmID, toNode: net.graph.nodes[Int(road.to)].osmID,
                    start: start, end: end, isFilled: isFilled
                ))
            }
        }
    }
}

/// Finds the roads under a line that has no times, such as a saved route.
struct RoadLineMatcher: Sendable {
    static let spacing = 40.0

    func match(_ line: [CLLocationCoordinate2D], in graph: RoadGraph) -> RoadMatch? {
        guard line.count >= 2 else { return nil }
        var points = [line[0]]
        for (a, b) in zip(line, line.dropFirst()) {
            let pieces = max(1, Int((RouteGeometry.haversineDistance(from: a, to: b) / Self.spacing).rounded(.up)))
            for piece in 1...pieces {
                points.append(RouteGeometry.interpolate(from: a, to: b, t: Double(piece) / Double(pieces)))
            }
        }
        return RoadMatcher.match(points.map { RoadFix(coordinate: $0, accuracy: 5) }, on: graph)
    }
}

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
        static let hintBonus = 0.5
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

        static let reckonEdgeSeconds = 3.0
        static let reckonAnchorSeconds = 60.0
        static let reckonDriftDegrees = 30.0
        static let reckonLegDegrees = 25.0
        static let reckonLoopShare = 0.25
        static let reckonMinSpeed = 2.0
        static let reckonSolveFloor = 0.1
        static let reckonSpeedLow = 0.6
        static let reckonSpeedHigh = 1.7
        static let reckonMissShare = 0.15
        static let reckonSpacing = 40.0
        static let reckonAlongBase = 30.0
        static let reckonAlongShare = 0.15
        static let reckonAlongMax = 250.0
        static let reckonCrossBase = 20.0
        static let reckonCrossShare = 0.04
        static let reckonCrossMax = 100.0
        static let reckonCourseReach = 60.0
        static let reckonCourseSigma = 30.0
        static let reckonMaxCandidates = 40
        static let reckonMaxSkipped = 40
        static let coarseSeconds = 5.0
        static let coarseCap = 6.0

        static let avoidCost = 4.0
        static let askMeters = 25.0
        static let askMargin = 6.0
        static let askFit = 0.2
        static let askRunMeters = 120.0
        static let askChunkMeters = 400.0
        static let askBesideSeconds = 45.0
    }

    struct Sample: Sendable {
        /// Place in the fixes given, or -1 for one made up from motion.
        let index: Int
        let point: RoadNet.Point
        /// For a fix made up from motion this is the doubt along its course; `cross` is the doubt across it.
        let accuracy: Double
        let time: Double?
        let speed: Double?
        let course: Double?
        var isReckoned = false
        var cross = 0.0
        /// The longest wait for a fix between this one and the next one kept.
        var quiet = 0.0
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
        let isReckoned: Bool
        let elapsed: Double?
        let bound: Double
        let rules: RoadNet.Rules
        var moves: [[Move?]] = []
    }

    private struct Taken {
        let step: Step
        let moves: [Move?]
    }

    private struct Solution {
        let total: Double
        /// The total without what loose fixes added. They share one error for a minute or more, so
        /// they help pick the line, and the second look for another way leaves them out.
        let sure: Double
        let used: [Int]
        let chosen: [Int]
        let taken: [Taken]
        let margins: [Int: [Double]]
    }

    private struct Built {
        var builder: LineBuilder
        var filled = 0.0
        var uncertain = 0.0
        /// Points of the line at the two ends of each such stretch.
        var filledSpans: [ClosedRange<Int>] = []
        var uncertainSpans: [ClosedRange<Int>] = []
        /// Edges of the line in order, with whether each lies in or beside a stretch without fixes.
        var checked: [(edge: EdgeIndex, isClose: Bool)] = []

        mutating func markFilled(from first: Int, meters: Double) {
            filled += meters
            if let last = builder.line.indices.last, last >= first { filledSpans.append(first...last) }
        }

        mutating func markUncertain(from first: Int, meters: Double) {
            uncertain += meters
            if let last = builder.line.indices.last, last >= first { uncertainSpans.append(first...last) }
        }
    }

    /// Hints settle a tie and never outweigh the fixes; motion and coarse fixes rebuild stretches with none.
    static func match(
        _ fixes: [RoadFix],
        on graph: RoadGraph,
        hints: [[CLLocationCoordinate2D]] = [],
        motion: [RoadMotion] = [],
        coarse: [RoadFix] = []
    ) -> RoadMatch? {
        guard fixes.count >= 2, !graph.edges.isEmpty else { return nil }
        let latitude = fixes.reduce(0) { $0 + $1.coordinate.latitude } / Double(fixes.count)
        let net = RoadNet(graph, latitude: latitude)
        let all = fixes.enumerated().map { sample($1, index: $0, in: net) }
        var real = thinned(all)
        guard real.count >= 2 else { return nil }
        for n in 0..<(real.count - 1) {
            var longest = 0.0
            for x in real[n].index..<real[n + 1].index {
                if let wait = elapsed(from: all[x], to: all[x + 1]) { longest = max(longest, wait) }
            }
            real[n].quiet = longest
        }

        let turns = motion.map { RoadReckoning.Turn($0) }.sorted { $0.time < $1.time }
        var samples: [Sample] = []
        var gapEnds: [Double] = []
        for (k, sample) in real.enumerated() {
            samples.append(sample)
            guard k + 1 < real.count, let time = sample.time, let next = real[k + 1].time,
                  sample.quiet > Tuning.gapSeconds else { continue }
            gapEnds += [time, next]
            guard !turns.isEmpty else { continue }
            let before = RoadReckoning.headingOffset(
                real, pairs: max(0, k - 12)..<k, turns, from: time - Tuning.reckonAnchorSeconds, to: time, isBefore: true
            )
            let after = RoadReckoning.headingOffset(
                real, pairs: (k + 1)..<min(real.count - 1, k + 13), turns,
                from: next, to: next + Tuning.reckonAnchorSeconds, isBefore: false
            )
            samples += RoadReckoning.fixes(from: sample, to: real[k + 1], before: before, after: after, turns) ?? []
        }

        var trace = Trace(
            net: net, samples: samples, gapEnds: gapEnds,
            favored: hints.isEmpty ? nil : hintEdges(hints, in: net),
            rough: coarse.enumerated().map { sample($1, index: $0, in: net) }
        )
        guard let best = trace.solve(avoiding: nil), let built = trace.build(best), built.builder.line.count >= 2 else {
            // Motion that leads nowhere is set aside, and the stretch is joined the plain way and asked about.
            guard samples.contains(where: { $0.isReckoned }),
                  let plain = match(fixes, on: graph, hints: hints, coarse: coarse) else { return nil }
            return RoadMatch(
                line: plain.line, stretches: plain.stretches, positions: plain.positions,
                distanceMeters: plain.distanceMeters, filledMeters: plain.filledMeters,
                uncertainMeters: max(plain.uncertainMeters, plain.filledMeters),
                offRoadMeters: plain.offRoadMeters, confidence: plain.confidence,
                filledSpans: plain.filledSpans,
                uncertainSpans: plain.filledMeters > plain.uncertainMeters ? plain.filledSpans : plain.uncertainSpans
            )
        }
        var uncertain = built.uncertain
        var uncertainSpans = built.uncertainSpans
        if trace.looksAgain, built.filled > 0 || built.checked.contains(where: { $0.isClose }) {
            let fit = trace.fit(of: best)
            let margin = trace.margin(of: best, built)
            if fit > Tuning.askFit || (margin.map { $0 < Tuning.askMargin } ?? false) {
                if built.filled > uncertain { uncertainSpans = built.filledSpans }
                uncertain = max(uncertain, built.filled)
            }
        }

        var positions = [RoadPosition?](repeating: nil, count: fixes.count)
        var lowest = 1.0
        for (n, k) in best.used.enumerated() where !samples[k].isReckoned {
            let mine = trace.places[k][best.chosen[n]]
            let sure = best.margins[k].map {
                confidence(in: mine, at: best.chosen[n], among: trace.places[k], costs: $0, in: net)
            } ?? 1
            lowest = min(lowest, sure)
            if samples[k].index >= 0, samples[k].index < positions.count {
                positions[samples[k].index] = position(mine, confidence: sure, in: net)
            }
        }

        let line = built.builder.line.map(net.coordinate)
        let along = RouteGeometry.cumulativeDistances(line)
        return RoadMatch(
            line: line,
            stretches: built.builder.stretches,
            positions: positions,
            distanceMeters: along.last ?? 0,
            filledMeters: built.filled,
            uncertainMeters: uncertain,
            offRoadMeters: trace.offRoad,
            confidence: lowest,
            filledSpans: joined(built.filledSpans, along: along),
            uncertainSpans: joined(uncertainSpans, along: along)
        )
    }

    /// Stretches that touch become one.
    private static func joined(_ spans: [ClosedRange<Int>], along: [Double]) -> [ClosedRange<Double>] {
        var joined: [ClosedRange<Int>] = []
        for span in spans {
            if let last = joined.last, span.lowerBound <= last.upperBound {
                joined[joined.count - 1] = last.lowerBound...max(last.upperBound, span.upperBound)
            } else {
                joined.append(span)
            }
        }
        return joined.map { along[$0.lowerBound]...along[$0.upperBound] }.filter { $0.upperBound > $0.lowerBound }
    }

    /// One trace being placed: its fixes, their candidate places, and the joins between them.
    private struct Trace {
        let net: RoadNet
        let samples: [Sample]
        let courses: [Course?]
        let places: [[RoadNet.Candidate]]
        let favored: Set<EdgeIndex>?
        /// Fixes in or close in time to a stretch without fixes: too few to be sure of their road.
        let beside: [Bool]
        let rough: [Int: Sample]
        let offRoad: Double
        let looksAgain: Bool
        private var steps: [Int: Step] = [:]

        init(net: RoadNet, samples: [Sample], gapEnds: [Double], favored: Set<EdgeIndex>?, rough: [Sample]) {
            self.net = net
            self.samples = samples
            self.favored = favored
            courses = samples.indices.map { RoadMatcher.course(at: $0, in: samples) }
            places = samples.map {
                $0.isReckoned ? RoadMatcher.reckonedCandidates(for: $0, in: net) : RoadMatcher.candidates(for: $0, in: net)
            }
            var missed = 0.0
            for k in samples.indices.dropFirst() where places[k].isEmpty && !samples[k].isReckoned {
                missed += samples[k - 1].point.distance(to: samples[k].point)
            }
            offRoad = missed
            beside = samples.map { sample in
                sample.isReckoned || (sample.time.map { time in
                    gapEnds.contains { abs(time - $0) <= Tuning.askBesideSeconds }
                } ?? false)
            }
            var near: [Int: Sample] = [:]
            let timed = rough.filter { $0.time != nil }
            for (k, sample) in samples.enumerated() where sample.isReckoned && !timed.isEmpty {
                guard let time = sample.time,
                      let closest = timed.min(by: { abs(($0.time ?? 0) - time) < abs(($1.time ?? 0) - time) }),
                      abs((closest.time ?? 0) - time) <= Tuning.coarseSeconds else { continue }
                near[k] = closest
            }
            self.rough = near
            looksAgain = samples.contains { $0.isReckoned }
        }

        func emit(_ k: Int, _ candidate: RoadNet.Candidate, avoiding: Set<EdgeIndex>?) -> Double {
            var cost = RoadMatcher.emission(of: candidate, for: samples[k], course: courses[k], favored: favored, in: net)
            if avoiding == nil, let fix = rough[k] {
                cost += min(Tuning.coarseCap, 0.5 * pow(candidate.point.distance(to: fix.point) / max(fix.accuracy, 1), 2))
            }
            if beside[k], avoiding?.contains(candidate.edge) == true { cost += Tuning.avoidCost }
            return cost
        }

        mutating func step(_ k0: Int, _ k1: Int) -> Step {
            let key = k0 * samples.count + k1
            if let known = steps[key] { return known }
            let quiet = samples[k0..<k1].reduce(0.0) { max($0, $1.quiet) }
            let made = RoadMatcher.transitions(
                from: samples[k0], places[k0], to: samples[k1], places[k1], quiet: quiet, favored: favored, in: net
            )
            // Kept only when the trace is solved more than once.
            if looksAgain { steps[key] = made }
            return made
        }

        mutating func solve(avoiding: Set<EdgeIndex>?) -> Solution? {
            let usable = samples.indices.filter { !places[$0].isEmpty }
            guard usable.count >= 2 else { return nil }
            var costs = places[usable[0]].map { emit(usable[0], $0, avoiding: avoiding) }
            var total = costs.min() ?? 0
            costs = costs.map { $0 - total }
            var used = [usable[0]]
            var back: [[Int]] = []
            var taken: [Taken] = []
            var margins: [Int: [Double]] = [:]
            var skipped = 0

            for k1 in usable.dropFirst() {
                let k0 = used[used.count - 1]
                let joins = step(k0, k1)
                var next = [Double](repeating: .infinity, count: places[k1].count)
                var from = [Int](repeating: -1, count: places[k1].count)
                var moves = [Move?](repeating: nil, count: places[k1].count)
                for j in places[k1].indices {
                    for i in places[k0].indices where costs[i] < .infinity {
                        guard let move = joins.moves[i][j] else { continue }
                        let sum = costs[i] + move.cost
                        if sum < next[j] {
                            next[j] = sum
                            from[j] = i
                            moves[j] = move
                        }
                    }
                    if next[j] < .infinity { next[j] += emit(k1, places[k1][j], avoiding: avoiding) }
                }
                guard let least = next.min(), least < .infinity else {
                    // A fix no road leads to is set aside, and the next one is reached across it.
                    skipped += 1
                    if skipped > (samples[k1].isReckoned ? Tuning.reckonMaxSkipped : Tuning.maxSkipped) { return nil }
                    continue
                }
                if !samples[k1].isReckoned { skipped = 0 }
                total += least
                costs = next.map { $0 - least }
                back.append(from)
                var slim = joins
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
            if let avoiding {
                for (n, k) in used.enumerated() where beside[k] && avoiding.contains(places[k][chosen[n]].edge) {
                    total -= Tuning.avoidCost
                }
            }
            var loose = 0.0
            for (n, k) in used.enumerated() where avoiding == nil {
                guard let fix = rough[k] else { continue }
                let off = places[k][chosen[n]].point.distance(to: fix.point) / max(fix.accuracy, 1)
                loose += min(Tuning.coarseCap, 0.5 * off * off)
            }
            return Solution(total: total, sure: total - loose, used: used, chosen: chosen, taken: taken, margins: margins)
        }

        func build(_ solution: Solution) -> Built? {
            var built = Built(builder: LineBuilder(net: net))
            let used = solution.used, chosen = solution.chosen
            for n in 0..<(used.count - 1) {
                let a = places[used[n]][chosen[n]], b = places[used[n + 1]][chosen[n + 1]]
                let step = solution.taken[n].step
                guard let move = solution.taken[n].moves[chosen[n + 1]] else { return nil }
                let isGap = step.isGap && move.join != .backward
                let isFilled = isGap || (step.isReckoned && move.join != .backward)
                let isClose = isFilled || beside[used[n]] || beside[used[n + 1]]
                let first = max(0, built.builder.line.count - 1)
                let isSlow = isGap && (step.elapsed.map { $0 > move.seconds * Tuning.slowRatio + Tuning.slowExtra } ?? false)
                switch move.join {
                case .backward:
                    built.builder.stay(at: a)
                case .sameEdge:
                    built.builder.add(a.edge, from: a.fraction, to: b.fraction, isFilled: isFilled)
                    built.checked.append((a.edge, isClose))
                    if isFilled { built.markFilled(from: first, meters: move.length) }
                    if isSlow { built.markUncertain(from: first, meters: move.length) }
                case .path:
                    let found = net.search(
                        from: a.edge, at: a.fraction, to: [(b.edge, b.fraction)], bound: step.bound, rules: step.rules
                    )
                    guard let arrival = found.arrivals[0], arrival.last != RoadNet.Arrival.sameEdge else { return nil }
                    let path = net.path(to: arrival.last, in: found)
                    built.builder.add(a.edge, from: a.fraction, to: 1, isFilled: step.isReckoned)
                    built.checked.append((a.edge, isClose))
                    for edge in path.dropFirst() {
                        built.builder.add(edge, from: 0, to: 1, isFilled: isFilled)
                        built.checked.append((edge, isClose))
                    }
                    built.builder.add(b.edge, from: 0, to: b.fraction, isFilled: step.isReckoned)
                    built.checked.append((b.edge, isClose))
                    if isFilled { built.markFilled(from: first, meters: move.length) }
                    guard isGap else { continue }
                    if isSlow {
                        built.markUncertain(from: first, meters: move.length)
                    } else if step.elapsed != nil {
                        let inner = Set(path.dropFirst()).union([b.edge])
                        if let other = net.detour(
                            from: a.edge, at: a.fraction, to: (b.edge, b.fraction), around: inner,
                            penalty: Tuning.detourPenalty, bound: step.bound * Tuning.detourPenalty
                        ) {
                            let whole = other.edges.reduce(0.0) { $0 + net.length(of: $1) }
                            let shared = other.edges.filter { inner.contains($0) }.reduce(0.0) { $0 + net.length(of: $1) }
                            if whole > 0, shared / whole < 0.7, other.seconds <= move.seconds * Tuning.detourRatio {
                                built.markUncertain(from: first, meters: move.length)
                            }
                        }
                    }
                }
            }
            return built
        }

        /// How well the chosen places sit on the fixes made up from motion; 0 is exactly.
        func fit(of solution: Solution) -> Double {
            var sum = 0.0
            var count = 0.0
            for (n, k) in solution.used.enumerated() where samples[k].isReckoned {
                sum += RoadMatcher.emission(
                    of: places[k][solution.chosen[n]], for: samples[k], course: courses[k], favored: nil, in: net
                )
                count += 1
            }
            return count > 0 ? sum / count : 0
        }

        /// How much worse the best line is that takes a different road somewhere in or beside a
        /// stretch without fixes. Each road there is made costly in turn. Nil when there is no such line.
        mutating func margin(of best: Solution, _ built: Built) -> Double? {
            var runs: [(key: String, edges: [EdgeIndex], meters: Double)] = []
            for item in built.checked where item.isClose {
                let key = net.roadKey(of: item.edge)
                if let last = runs.last, last.key == key, last.meters < Tuning.askChunkMeters {
                    if !last.edges.contains(item.edge) {
                        runs[runs.count - 1].edges.append(item.edge)
                        runs[runs.count - 1].meters += net.length(of: item.edge)
                    }
                } else {
                    runs.append((key, [item.edge], net.length(of: item.edge)))
                }
            }
            var least: Double?
            for run in runs where run.meters >= Tuning.askRunMeters {
                guard let other = solve(avoiding: Set(run.edges)), let line = build(other)?.builder.line, line.count >= 2,
                      RoadMatcher.furthest(line, from: built.builder.line) > Tuning.askMeters else { continue }
                least = min(least ?? .infinity, other.sure - best.sure)
            }
            return least
        }
    }

    /// The furthest any place along `line`, taken every 10 m, lies from `other`.
    static func furthest(_ line: [RoadNet.Point], from other: [RoadNet.Point]) -> Double {
        guard other.count >= 2 else { return .infinity }
        func distance(_ p: RoadNet.Point) -> Double {
            var best = Double.infinity
            for i in 0..<(other.count - 1) {
                let a = other[i], b = other[i + 1]
                let dx = b.x - a.x, dy = b.y - a.y
                let squared = dx * dx + dy * dy
                let t = squared == 0 ? 0 : max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / squared))
                best = min(best, p.distance(to: RoadNet.Point(x: a.x + t * dx, y: a.y + t * dy)))
            }
            return best
        }
        var worst = 0.0
        for (a, b) in zip(line, line.dropFirst()) {
            let pieces = max(1, Int(a.distance(to: b) / 10))
            for piece in 0...pieces {
                let t = Double(piece) / Double(pieces)
                worst = max(worst, distance(RoadNet.Point(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)))
            }
        }
        return worst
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
        if sample.isReckoned, let course = sample.course {
            return Course(degrees: course, sigma: Tuning.reckonCourseSigma)
        }
        if let course = sample.course, (sample.speed ?? 0) > 3 {
            return Course(degrees: course, sigma: Tuning.courseSigma)
        }
        var a = k > 0 ? samples[k - 1] : sample
        var b = k + 1 < samples.count ? samples[k + 1] : sample
        if a.quiet > Tuning.gapSeconds { a = sample }
        if sample.quiet > Tuning.gapSeconds { b = sample }
        let span = a.point.distance(to: b.point)
        guard !a.isReckoned, !b.isReckoned, span >= Tuning.minSpacing, span <= 2.5 * Tuning.maxSpacing else { return nil }
        let error = atan2(1.5 * max(a.accuracy, b.accuracy), span) * 180 / .pi
        return Course(degrees: RoadNet.bearing(from: a.point, to: b.point), sigma: max(Tuning.courseSigma, error))
    }

    static func candidates(for sample: Sample, in net: RoadNet) -> [RoadNet.Candidate] {
        let reach = min(Tuning.reachMax, max(Tuning.reachMin, Tuning.reachPerAccuracy * sample.accuracy + Tuning.reachExtra))
        return net.candidates(near: sample.point, within: reach, limit: Tuning.maxCandidates)
    }

    /// Places for a fix made up from motion: roads running its way, within its doubt along and across.
    static func reckonedCandidates(for sample: Sample, in net: RoadNet) -> [RoadNet.Candidate] {
        guard let course = sample.course, sample.accuracy > 0, sample.cross > 0 else { return [] }
        let reach = 3 * sample.accuracy
        var scored: [(score: Double, place: RoadNet.Candidate)] = []
        for edge in net.edges(near: sample.point, within: reach) {
            var best: (score: Double, place: RoadNet.Candidate)?
            for place in net.projections(of: sample.point, onto: edge, within: reach)
            where RoadNet.angle(place.bearing, course) <= Tuning.reckonCourseReach {
                let offset = RoadReckoning.offsets(of: sample, to: place.point)
                guard abs(offset.across) <= 3 * sample.cross, abs(offset.along) <= 3 * sample.accuracy else { continue }
                let score = pow(offset.along / sample.accuracy, 2) + pow(offset.across / sample.cross, 2)
                if score < best?.score ?? .infinity { best = (score, place) }
            }
            if let best { scored.append(best) }
        }
        scored.sort { $0.score == $1.score ? $0.place.edge < $1.place.edge : $0.score < $1.score }
        return scored.prefix(Tuning.reckonMaxCandidates).map(\.place)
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
        if sample.isReckoned, sample.cross > 0 {
            let offset = RoadReckoning.offsets(of: sample, to: candidate.point)
            cost = 0.5 * (pow(offset.along / max(sample.accuracy, 1), 2) + pow(offset.across / sample.cross, 2))
        }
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
        quiet: Double,
        favored: Set<EdgeIndex>?,
        in net: RoadNet
    ) -> Step {
        let straight = a.point.distance(to: b.point)
        let seconds = elapsed(from: a, to: b)
        let isReckoned = a.isReckoned || b.isReckoned
        let isGap = !isReckoned && (quiet > Tuning.gapSeconds || straight > Tuning.gapMeters)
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

        var step = Step(isGap: isGap, isReckoned: isReckoned, elapsed: seconds, bound: bound, rules: rules)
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
                        + Tuning.changeCost * Double(arrival.changes)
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

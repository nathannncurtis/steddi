import Foundation
import CoreLocation

/// Follows the car one fix at a time with the forward half of `RoadMatcher`'s model. The car
/// stays on connected roads, and confidence falls when a parallel road fits as well.
struct LiveRoadMatcher: Sendable {
    static let holdMeters = 10.0
    static let holdPerAccuracy = 0.75
    static let restartSeconds = 30.0
    static let independentSeconds = 8.0
    static let weightFloor = 0.1

    private struct Held: Sendable {
        let sample: RoadMatcher.Sample
        let candidates: [RoadNet.Candidate]
        let costs: [Double]
        let best: RoadNet.Candidate
        let confidence: Double
        /// The latest fix while the car stays at this place, and the longest wait between two of them.
        var last: RoadMatcher.Sample
        var quiet = 0.0
    }

    private struct Key: Sendable, Equatable {
        let nodes: Int
        let edges: Int
        let points: Int
        let first: OSMNodeID
        let last: OSMNodeID

        init(_ graph: RoadGraph) {
            nodes = graph.nodes.count
            edges = graph.edges.count
            points = graph.geometry.count
            first = graph.nodes.first?.osmID ?? 0
            last = graph.nodes.last?.osmID ?? 0
        }
    }

    private var net: RoadNet?
    private var key: Key?
    private var held: Held?

    init() {}

    mutating func reset() {
        held = nil
    }

    /// Nil when no road is within reach of the fix.
    mutating func update(_ fix: RoadFix, on graph: RoadGraph) -> RoadPosition? {
        guard !graph.edges.isEmpty else { return nil }
        let graphKey = Key(graph)
        if key != graphKey || net == nil {
            // Edge numbers belong to one graph, so nothing held carries over to another.
            net = RoadNet(graph, latitude: fix.coordinate.latitude)
            key = graphKey
            held = nil
        }
        guard let net else { return nil }

        let sample = RoadMatcher.sample(fix, index: 0, in: net)
        let course = sample.course.flatMap { degrees in
            (sample.speed ?? 0) > 3 ? RoadMatcher.Course(degrees: degrees, sigma: RoadMatcher.Tuning.courseSigma) : nil
        }
        let candidates = RoadMatcher.candidates(for: sample, in: net)
        guard !candidates.isEmpty else { return nil }
        // Errors in fixes a second apart are nearly the same error, so each one counts for less.
        let weight = held.flatMap { RoadMatcher.elapsed(from: $0.sample, to: sample) }
            .map { max(Self.weightFloor, min(1, $0 / Self.independentSeconds)) } ?? 1
        let fresh = candidates.map {
            weight * RoadMatcher.emission(of: $0, for: sample, course: course, favored: nil, in: net)
        }

        var costs = fresh
        if let held, !(RoadMatcher.elapsed(from: held.sample, to: sample).map { $0 > Self.restartSeconds } ?? false) {
            let quiet = max(held.quiet, RoadMatcher.elapsed(from: held.last, to: sample) ?? 0)
            let moved = held.sample.point.distance(to: sample.point)
            if moved < max(Self.holdMeters, Self.holdPerAccuracy * max(sample.accuracy, held.sample.accuracy)) {
                self.held?.last = sample
                self.held?.quiet = quiet
                // Too close to the last fix to say anything new about which road this is.
                var spot = held.best
                if let same = candidates.first(where: { $0.edge == held.best.edge }), same.fraction >= held.best.fraction {
                    spot = same
                }
                return RoadMatcher.position(spot, confidence: held.confidence, in: net)
            }
            let step = RoadMatcher.transitions(
                from: held.sample, held.candidates, to: sample, candidates,
                quiet: quiet, favored: nil, in: net
            )
            var next = [Double](repeating: .infinity, count: candidates.count)
            for j in candidates.indices {
                for i in held.candidates.indices where held.costs[i] < .infinity {
                    guard let move = step.moves[i][j] else { continue }
                    next[j] = min(next[j], held.costs[i] + move.cost + fresh[j])
                }
            }
            if next.contains(where: { $0 < .infinity }) { costs = next }
        }

        let least = costs.min() ?? 0
        costs = costs.map { $0 - least }
        guard let index = costs.indices.min(by: { costs[$0] < costs[$1] }) else { return nil }
        let best = candidates[index]
        let confidence = RoadMatcher.confidence(in: best, at: index, among: candidates, costs: costs, in: net)
        held = Held(sample: sample, candidates: candidates, costs: costs, best: best, confidence: confidence, last: sample)
        return RoadMatcher.position(best, confidence: confidence, in: net)
    }
}

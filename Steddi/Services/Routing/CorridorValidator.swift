import Foundation
import CoreLocation

enum CorridorValidator {

    struct Config: Sendable, Equatable {
        var maxStepMeters: Double = 3000
        var corridorHalfWidthMeters: Double = 8000
        var maxTimeRatio: Double = 6.0
        var maxDistanceRatio: Double = 4.0
        var maxBackwardProgressMeters: Double = 4000

        static let `default` = Config()
    }

    struct Result: Sendable, Equatable {
        var isConnected = true
        var isMonotone = true
        var isWithinCorridor = true
        var isTimeSane = true
        var isDistanceSane = true
        var failures: [String] = []
        var routeDistanceMeters: Double = 0
        var routeTimeSeconds: Double = 0
        var lowerBoundDistanceMeters: Double = 0
        var lowerBoundTimeSeconds: Double = 0

        var isValid: Bool {
            isConnected && isMonotone && isWithinCorridor && isTimeSane && isDistanceSane
        }
    }

    static func validate(
        coordinates: [CLLocationCoordinate2D],
        origin: CLLocationCoordinate2D,
        destination: CLLocationCoordinate2D,
        timeSeconds: Double?,
        graphMaxSpeedMPS: Double,
        config: Config = .default
    ) -> Result {
        var result = Result()

        guard coordinates.count >= 2 else {
            result.isConnected = false
            result.failures.append("route has fewer than 2 coordinates")
            return result
        }

        let routeDistance = RouteGeometry.cumulativeDistances(coordinates).last ?? 0
        let crow = RouteGeometry.haversineDistance(from: origin, to: destination)
        let maxSpeed = graphMaxSpeedMPS > 0 ? graphMaxSpeedMPS : 1
        let routeTime = timeSeconds ?? (routeDistance / maxSpeed)
        let lowerBoundTime = crow / maxSpeed

        result.routeDistanceMeters = routeDistance
        result.routeTimeSeconds = routeTime
        result.lowerBoundDistanceMeters = crow
        result.lowerBoundTimeSeconds = lowerBoundTime

        for i in 1..<coordinates.count {
            let gap = RouteGeometry.haversineDistance(from: coordinates[i - 1], to: coordinates[i])
            if gap > config.maxStepMeters {
                result.isConnected = false
                result.failures.append(String(format: "disconnected step of %.0f m at index %d (max %.0f)", gap, i, config.maxStepMeters))
                break
            }
        }

        var closestSoFar = RouteGeometry.haversineDistance(from: coordinates[0], to: destination)
        for c in coordinates.dropFirst() {
            let d = RouteGeometry.haversineDistance(from: c, to: destination)
            if d < closestSoFar { closestSoFar = d }
            if d > closestSoFar + config.maxBackwardProgressMeters {
                result.isMonotone = false
                result.failures.append(String(format: "backward progress: drifted %.0f m past closest approach (max %.0f)", d - closestSoFar, config.maxBackwardProgressMeters))
                break
            }
        }

        for c in coordinates {
            let perp = RouteGeometry.projectOntoSegment(point: c, segStart: origin, segEnd: destination).distance
            if perp > config.corridorHalfWidthMeters {
                result.isWithinCorridor = false
                result.failures.append(String(format: "left corridor: %.0f m off the centerline (max %.0f)", perp, config.corridorHalfWidthMeters))
                break
            }
        }

        if lowerBoundTime > 0, routeTime > lowerBoundTime * config.maxTimeRatio {
            result.isTimeSane = false
            result.failures.append(String(format: "time ratio %.1f× exceeds %.1f×", routeTime / lowerBoundTime, config.maxTimeRatio))
        }
        if crow > 0, routeDistance > crow * config.maxDistanceRatio {
            result.isDistanceSane = false
            result.failures.append(String(format: "distance ratio %.1f× exceeds %.1f×", routeDistance / crow, config.maxDistanceRatio))
        }

        return result
    }

    static func validate(
        from origin: CLLocationCoordinate2D,
        to destination: CLLocationCoordinate2D,
        in graph: RoadGraph,
        search: AStarSearch = AStarSearch(),
        cost: SearchCost? = nil,
        config: Config = .default
    ) -> (result: Result, searchResult: SearchResult)? {
        let costModel = cost ?? TravelTimeCost()
        guard let searchResult = search.search(
            from: .coordinate(origin),
            to: .coordinate(destination),
            in: graph,
            cost: costModel
        ), !searchResult.edgePath.isEmpty else {
            return nil
        }

        let coords = geometry(of: searchResult, in: graph)
        let result = validate(
            coordinates: coords,
            origin: origin,
            destination: destination,
            timeSeconds: nil,
            graphMaxSpeedMPS: Double(graph.graphMaxSpeedMPS),
            config: config
        )
        return (result, searchResult)
    }

    static func referenceShortestCost(
        from origin: CLLocationCoordinate2D,
        to destination: CLLocationCoordinate2D,
        in graph: RoadGraph,
        cost: SearchCost = TravelTimeCost(),
        snapMaxDistanceMeters: Double = 200
    ) -> Double? {
        let secondsPerMeter = AStarSearch.endpointSecondsPerMeter
        let starts = graph.endpointCandidates(near: origin, maxDistanceMeters: snapMaxDistanceMeters)
        let goals = graph.endpointCandidates(near: destination, maxDistanceMeters: snapMaxDistanceMeters)
        guard let nearestStart = starts.first?.distanceMeters, let nearestGoal = goals.first?.distanceMeters else {
            return nil
        }
        func startPenalty(_ snap: GraphSnap) -> Double { (snap.distanceMeters - nearestStart) * secondsPerMeter }
        func goalPenalty(_ snap: GraphSnap) -> Double { (snap.distanceMeters - nearestGoal) * secondsPerMeter }

        var best: (ranked: Double, cost: Double)?
        func offer(_ cost: Double, penalty: Double) {
            guard cost.isFinite, cost + penalty < (best?.ranked ?? .infinity) else { return }
            best = (cost + penalty, cost)
        }

        for start in starts {
            for goal in goals where goal.edge == start.edge && start.fraction <= goal.fraction {
                let full = cost.edgeCost(graph.edges[Int(start.edge)], in: graph)
                offer(full * (goal.fraction - start.fraction), penalty: startPenalty(start) + goalPenalty(goal))
            }
        }

        let n = graph.nodes.count
        var ranked = [Double](repeating: .infinity, count: n)
        var penalty = [Double](repeating: 0, count: n)
        var visited = [Bool](repeating: false, count: n)
        var heap = BinaryHeap<Double>(minimumCapacity: n)
        func reach(_ node: NodeIndex, _ value: Double, penalty startingPenalty: Double) {
            guard value < ranked[Int(node)] else { return }
            ranked[Int(node)] = value
            penalty[Int(node)] = startingPenalty
            heap.push(Int(node), priority: value)
        }
        for start in starts {
            let edge = graph.edges[Int(start.edge)]
            if start.fraction <= 0 {
                reach(edge.from, startPenalty(start), penalty: startPenalty(start))
            } else {
                let partial = cost.edgeCost(edge, in: graph) * (1 - start.fraction)
                reach(edge.to, partial + startPenalty(start), penalty: startPenalty(start))
            }
        }
        while let popped = heap.popMin() {
            let u = popped.id
            if visited[u] { continue }
            visited[u] = true
            for e in graph.outEdgeRange(of: NodeIndex(u)) {
                let edge = graph.edges[Int(e)]
                let w = cost.edgeCost(edge, in: graph)
                guard w.isFinite else { continue }
                reach(edge.to, ranked[u] + w, penalty: penalty[u])
            }
        }
        for goal in goals {
            let edge = graph.edges[Int(goal.edge)]
            let from = Int(edge.from), to = Int(edge.to)
            if goal.fraction >= 1 {
                offer(ranked[to] - penalty[to], penalty: penalty[to] + goalPenalty(goal))
            }
            let partial = goal.fraction <= 0 ? 0 : cost.edgeCost(edge, in: graph) * goal.fraction
            offer(ranked[from] - penalty[from] + partial, penalty: penalty[from] + goalPenalty(goal))
        }
        return best?.cost
    }

    /// The same stretch of road driven the other way, when that is allowed.
    static func reverseTwin(of edgeIndex: EdgeIndex, in graph: RoadGraph) -> EdgeIndex? {
        guard edgeIndex >= 0, Int(edgeIndex) < graph.edges.count else { return nil }
        let edge = graph.edges[Int(edgeIndex)]
        return graph.outEdgeRange(of: edge.to).first { candidate in
            let reverse = graph.edges[Int(candidate)]
            return reverse.to == edge.from && reverse.osmWayID == edge.osmWayID
                && isReverseTwinGeometry(candidate, of: edgeIndex, in: graph)
        }
    }

    static func isReverseTwinGeometry(_ candidate: EdgeIndex, of edgeIndex: EdgeIndex, in graph: RoadGraph) -> Bool {
        guard edgeIndex >= 0, Int(edgeIndex) < graph.edges.count,
              candidate >= 0, Int(candidate) < graph.edges.count else { return false }
        let edge = graph.edges[Int(edgeIndex)]
        let rev = graph.edges[Int(candidate)]
        guard abs(rev.lengthMeters - edge.lengthMeters) <= max(0.5, edge.lengthMeters * 1e-4) else {
            return false
        }
        let forward = graph.geometry(of: edgeIndex)
        let back = graph.geometry(of: candidate)
        guard forward.count >= 2, forward.count == back.count else { return false }
        let tolerance = 0.5  // meters
        let fwd = Array(forward)
        let bwd = Array(back)
        let n = fwd.count
        for i in 0..<n {
            if RouteGeometry.haversineDistance(from: fwd[i], to: bwd[n - 1 - i]) > tolerance {
                return false
            }
        }
        return true
    }

    static func geometry(of result: SearchResult, in graph: RoadGraph) -> [CLLocationCoordinate2D] {
        StepSynthesizer.stitchedPolyline(result, in: graph)
    }
}

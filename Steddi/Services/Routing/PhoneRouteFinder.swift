import Foundation
import CoreLocation

/// A route found on the phone, timed at the speed limits with no traffic.
struct PhoneRoute: Sendable {
    let polyline: [CLLocationCoordinate2D]
    let steps: [NavStep]
    let seconds: TimeInterval
    /// From the end of the route to the place asked for, when no saved road goes nearer.
    let metersShort: Double
    /// Where the last toll road on it ends; nil when the saved roads show none.
    var lastTollMeters: Double?

    var fetched: FetchedRoute {
        FetchedRoute(
            polyline: polyline, steps: steps, expectedTravelTime: seconds,
            distance: RouteGeometry.cumulativeDistances(polyline).last ?? 0, name: "", mkRoute: nil,
            lastTollMeters: lastTollMeters
        )
    }
}

/// Why the saved roads gave no route.
enum PhoneRouteGap: Sendable, Equatable {
    case noRoadsHere
    case noRoadsThere
    case farFromRoadHere
    case farFromRoadThere
    /// The saved roads end this far from the start, and this far short of the destination.
    case hole(after: Double, short: Double)
    case notJoined
    case tooFar
    case tooSlow

    /// Only a phone with no connection is told to look for a signal.
    func message(to name: String, after trouble: AppleMapsTrouble, unit: MeasurementUnit = .current) -> String {
        switch trouble {
        case .nothingFound: return "Apple Maps found no road to \(name)."
        case .busy: return "No route to \(name) right now. Try again in a moment."
        case .offline: return offlineMessage(to: name, unit: unit)
        }
    }

    private func offlineMessage(to name: String, unit: MeasurementUnit) -> String {
        func amount(_ meters: Double) -> String { SpokenText.stretchPhrase(meters: meters, unit: unit) }
        let reason: String
        switch self {
        case .noRoadsHere:
            reason = "the roads around you are not saved on this phone"
        case .noRoadsThere:
            reason = "the roads around \(name) are not saved on this phone"
        case .farFromRoadHere:
            reason = "there is no road within \(amount(PhoneRouteFinder.farthestRoad)) of you"
        case .farFromRoadThere:
            reason = "there is no road within \(amount(PhoneRouteFinder.farthestRoad)) of \(name)"
        case .hole(let after, let short):
            reason = "the roads saved on this phone stop \(amount(after)) from here, \(amount(short)) short of \(name)"
        case .notJoined:
            reason = "the roads saved on this phone do not lead from here to \(name)"
        case .tooFar:
            reason = "\(name) is over \(amount(PhoneRouteFinder.farthestTrip)) away, too far to find a route on the phone"
        case .tooSlow:
            reason = "finding a route on the phone took too long"
        }
        return "Apple Maps sent no route, and \(reason). Try again when you have a signal."
    }
}

enum PhoneRouteAnswer: Sendable {
    case found(PhoneRoute)
    case missing(PhoneRouteGap)
}

@MainActor
protocol PhoneRouteFinding: AnyObject {
    /// Answers within a set time and never uses the network.
    func route(for trip: PhoneTrip) async -> PhoneRouteAnswer
}

/// Finds a whole route from the roads already saved on the phone.
@MainActor
final class PhoneRouteFinder: PhoneRouteFinding {
    static let shared = PhoneRouteFinder()

    nonisolated static let farthestTrip = RoadTiles.maxCorridorMeters
    nonisolated static let farthestRoad = 1_500.0
    static let timeLimit: TimeInterval = 12
    /// What is left after reading the files goes to the search.
    private nonisolated static let searchShare: TimeInterval = 4
    private nonisolated static let maxSettledStates = 600_000
    private nonisolated static let roadReaches = [200.0, 500.0, farthestRoad]

    private let directory: URL

    init(directory: URL = RoadAheadCache.folder) {
        self.directory = directory
    }

    func route(for trip: PhoneTrip) async -> PhoneRouteAnswer {
        guard trip.meters <= Self.farthestTrip else { return .missing(.tooFar) }
        let cache = RoadDataCache(directory: directory, maxFiles: nil)
        let deadline = Date().addingTimeInterval(Self.timeLimit)
        let answer: PhoneRouteAnswer? = await TimeLimit.value(within: Self.timeLimit) {
            let search = Task.detached(priority: .userInitiated) { Self.find(trip, in: cache, until: deadline) }
            return await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() }
        }
        return answer ?? .missing(.tooSlow)
    }

    private nonisolated static func find(
        _ trip: PhoneTrip, in cache: RoadDataCache, until deadline: Date
    ) -> PhoneRouteAnswer {
        let readUntil = deadline.addingTimeInterval(-searchShare)
        let roads = PhoneRoads.load(for: trip, from: cache, everyRoad: false, until: readUntil)
        let answer = find(trip, in: roads, until: deadline)
        guard roads.isThinned, !isOver(readUntil) else { return answer }
        switch answer {
        case .missing(.hole), .missing(.notJoined):
            // A side street left out may be what joins the rest.
            return find(
                trip, in: PhoneRoads.load(for: trip, from: cache, everyRoad: true, until: readUntil), until: deadline
            )
        default:
            return answer
        }
    }

    private nonisolated static func isOver(_ deadline: Date) -> Bool { Task.isCancelled || Date() >= deadline }

    nonisolated static func find(_ trip: PhoneTrip, in roads: PhoneRoads, until deadline: Date) -> PhoneRouteAnswer {
        let graph = roads.graph
        func reaches(_ point: CLLocationCoordinate2D) -> [Double] {
            roads.covers(point) ? roadReaches : [roadReaches[0]]
        }
        func places(_ point: CLLocationCoordinate2D, within reach: Double) -> [GraphSnap] {
            graph.endpointCandidates(near: point, maxDistanceMeters: reach)
        }
        let hereReaches = reaches(trip.from), thereReaches = reaches(trip.to)
        guard !places(trip.from, within: hereReaches[hereReaches.count - 1]).isEmpty else {
            return .missing(roads.covers(trip.from) ? .farFromRoadHere : .noRoadsHere)
        }
        guard !places(trip.to, within: thereReaches[thereReaches.count - 1]).isEmpty else {
            return .missing(roads.covers(trip.to) ? .farFromRoadThere : .noRoadsThere)
        }

        var gap = PhoneRouteGap.notJoined
        for reach in roadReaches {
            guard !isOver(deadline) else { return .missing(.tooSlow) }
            let here = places(trip.from, within: min(reach, hereReaches[hereReaches.count - 1]))
            let there = places(trip.to, within: min(reach, thereReaches[thereReaches.count - 1]))
            guard !here.isEmpty, !there.isEmpty else { continue }
            let reached = nodes(reachedFrom: here, in: graph)
            let started = Set(here.map(\.edge))
            guard there.contains(where: { started.contains($0.edge) || reached[Int(graph.edges[Int($0.edge)].from)] }) else {
                gap = hole(in: roads, reached: reached, there: there, trip: trip) ?? gap
                continue
            }
            if let route = search(trip, in: graph, reach: reach, until: deadline) { return .found(route) }
        }
        return .missing(isOver(deadline) ? .tooSlow : gap)
    }

    /// Zones are shut at first. When nothing gets past them they only cost time, and the start names them.
    private nonisolated static func search(
        _ trip: PhoneTrip, in graph: RoadGraph, reach: Double, until deadline: Date
    ) -> PhoneRoute? {
        var contexts = [trip.context]
        if !trip.context.hardZones.isEmpty {
            var eased = trip.context
            eased.softZones += eased.hardZones
            eased.hardZones = []
            contexts.append(eased)
        }
        let headings: [Double?] = trip.heading.map { [$0, nil] } ?? [nil]
        let search = AStarSearch(snapMaxDistanceMeters: reach, maxSettledStates: maxSettledStates)
        for context in contexts {
            let cost = DefaultCostModel(context: context)
            for heading in headings where !isOver(deadline) {
                if let found = search.search(
                    from: .coordinate(trip.from, heading: heading), to: .coordinate(trip.to), in: graph, cost: cost
                ), let route = route(found, for: trip, in: graph) { return route }
            }
        }
        return nil
    }

    private nonisolated static func route(_ found: SearchResult, for trip: PhoneTrip, in graph: RoadGraph) -> PhoneRoute? {
        guard !found.edgePath.isEmpty, let synthesis = StepSynthesizer.synthesize(found, in: graph),
              let end = synthesis.coordinates.last, !synthesis.steps.isEmpty else { return nil }
        return PhoneRoute(
            polyline: synthesis.coordinates,
            steps: WayBackSearch.clearOfStart(synthesis.steps, on: synthesis.coordinates),
            seconds: synthesis.freeFlowSeconds + LegSearch.delaySeconds([found], in: graph),
            metersShort: RouteGeometry.haversineDistance(from: end, to: trip.to),
            lastTollMeters: StepSynthesizer.lastTollMeters(found, in: graph)
        )
    }

    private nonisolated static func nodes(reachedFrom places: [GraphSnap], in graph: RoadGraph) -> [Bool] {
        var reached = [Bool](repeating: false, count: graph.nodes.count)
        var pending: [NodeIndex] = []
        func visit(_ node: NodeIndex) {
            guard !reached[Int(node)] else { return }
            reached[Int(node)] = true
            pending.append(node)
        }
        for place in places { visit(graph.edges[Int(place.edge)].to) }
        while let node = pending.popLast() {
            for edge in graph.outEdgeRange(of: node) { visit(graph.edges[Int(edge)].to) }
        }
        return reached
    }

    /// Where the roads that can be driven from here run off the edge of what is saved, nearest the destination.
    /// Nil when the destination is on roads that lead nowhere else, which no missing part explains.
    private nonisolated static func hole(
        in roads: PhoneRoads, reached: [Bool], there: [GraphSnap], trip: PhoneTrip
    ) -> PhoneRouteGap? {
        let around = nodes(reachedFrom: there, in: roads.graph)
        guard roads.graph.nodes.indices.contains(where: {
            around[$0] && !roads.covers(roads.graph.nodes[$0].coordinate)
        }) else { return nil }
        var best: (short: Double, at: CLLocationCoordinate2D)?
        for (index, node) in roads.graph.nodes.enumerated() where reached[index] {
            let short = RouteGeometry.haversineDistance(from: node.coordinate, to: trip.to)
            guard short < best?.short ?? .infinity, !roads.covers(node.coordinate) else { continue }
            best = (short, node.coordinate)
        }
        return best.map { .hole(after: RouteGeometry.haversineDistance(from: trip.from, to: $0.at), short: $0.short) }
    }
}

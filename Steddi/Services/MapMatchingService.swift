import Foundation
import CoreLocation

/// Turns a recorded drive into a road route: matched on the phone against cached roads, or, when
/// no roads could be had, rebuilt by routing through a few of the drive's own points.
final class MapMatchingService {
    typealias Transport = (URLRequest) async throws -> (Data, URLResponse)
    typealias TurnFinder = ([CLLocationCoordinate2D]) async throws -> DirectionsRoute
    typealias Pause = (TimeInterval) async throws -> Void

    static let sampleSpacing: CLLocationDistance = 40
    static let firstViaSpacing: CLLocationDistance = 2500
    static let maximumVias = 80
    static let maximumRounds = 8
    static let attempts = 3

    private let transport: Transport
    private let turnFinder: TurnFinder
    private let pause: Pause
    private let roads: (any RoadLookup)?
    /// Kept so that Retry carries on from where the server stopped answering.
    private var answers: [URL: ViaRouteResponse.Route] = [:]

    init(
        transport: @escaping Transport = { try await URLSession.shared.data(for: $0) },
        turnFinder: @escaping TurnFinder = { try await DirectionsService().fetchViaRoute(points: $0) },
        pause: @escaping Pause = { try await Task.sleep(for: .seconds($0)) },
        roads: (any RoadLookup)? = nil
    ) {
        self.transport = transport
        self.turnFinder = turnFinder
        self.pause = pause
        self.roads = roads
    }

    /// Hints are lines the drive probably followed; evidence is what else the same drive recorded.
    /// `onLine` gets the finished line before its street names are looked up.
    func matchTrace(
        _ points: [GPSPoint],
        hints: [[CLLocationCoordinate2D]] = [],
        evidence: DriveEvidence? = nil,
        onLine: @MainActor (MatchedRoute) -> Void = { _ in }
    ) async throws -> MatchedRoute {
        if let matched = await matchOnRoads(points, hints: hints, evidence: evidence) {
            return await named(matched, onLine: onLine)
        }
        let trace = Trace(points)
        guard trace.samples.count >= 2, trace.length > 0 else { throw MapMatchingError.insufficientPoints }

        var vias = trace.firstVias(spacing: Self.firstViaSpacing)
        var rejected: Set<Int> = []
        var best: (line: [CLLocationCoordinate2D], fit: Fit)?

        for round in 0..<Self.maximumRounds {
            let route: ViaRouteResponse.Route
            do {
                route = try await fetchRoute(through: vias, of: trace)
            } catch MapMatchingError.noMatch where best != nil {
                break
            }
            let line = PolylineEncoder.decode(route.geometry, precision: 6)
            guard line.count >= 2, route.legs.count == vias.count - 1 else { throw MapMatchingError.noMatch }

            let fit = trace.fit(line: line, legLengths: route.legs.map(\.distance), vias: vias, rejected: rejected)
            if fit.error < best?.fit.error ?? .infinity { best = (line, fit) }
            if fit.added.isEmpty && fit.dropped.isEmpty { break }

            rejected.formUnion(fit.dropped)
            let next = Set(vias).subtracting(fit.dropped).union(fit.added).sorted()
            if next == vias || next.count > Self.maximumVias { break }
            vias = next
            if round < Self.maximumRounds - 1 { try await pause(1) }
        }

        guard let result = best, result.fit.error <= trace.length * 0.1 else { throw MapMatchingError.noMatch }
        return await named(MatchedRoute(
            encodedPolyline: PolylineEncoder.encode(result.line),
            coordinates: result.line,
            distanceMeters: RouteGeometry.cumulativeDistances(result.line).last ?? 0,
            steps: [],
            unmatchedMeters: result.fit.error,
            gapMeters: trace.gapMeters,
            doubtful: trace.gapSpans(on: result.line)
        ), onLine: onLine)
    }

    private func named(_ line: MatchedRoute, onLine: @MainActor (MatchedRoute) -> Void) async -> MatchedRoute {
        await onLine(line)
        var route = line
        route.steps = await namedTurns(along: line.coordinates)?.legs.flatMap(\.steps) ?? []
        return route
    }

    private func matchOnRoads(
        _ points: [GPSPoint],
        hints: [[CLLocationCoordinate2D]],
        evidence: DriveEvidence?
    ) async -> MatchedRoute? {
        guard let roads, points.count >= 2 else { return nil }
        let line = points.map(\.coordinate)
        guard let graph = await roads.roads(along: line, download: true) else { return nil }
        // Hand-drawn strokes carry no speed and made-up times.
        let fixes = points.map { point in
            RoadFix(
                coordinate: point.coordinate,
                accuracy: point.horizontalAccuracy,
                timestamp: point.speed >= 0 ? point.timestamp : nil,
                speed: point.speed >= 0 ? point.speed : nil
            )
        }
        let motion = evidence?.motion ?? []
        let coarse = (evidence?.coarse ?? []).map {
            RoadFix(coordinate: $0.coordinate, accuracy: $0.horizontalAccuracy, timestamp: $0.timestamp)
        }
        let match = await Task.detached(priority: .userInitiated) {
            RoadMatcher.match(fixes, on: graph, hints: hints, motion: motion, coarse: coarse)
        }.value
        let length = RouteGeometry.cumulativeDistances(line).last ?? 0
        guard let match, match.line.count >= 2, match.offRoadMeters <= max(200, length * 0.1) else { return nil }
        return MatchedRoute(
            encodedPolyline: PolylineEncoder.encode(match.line),
            coordinates: match.line,
            distanceMeters: match.distanceMeters,
            steps: [],
            unmatchedMeters: match.offRoadMeters,
            gapMeters: match.uncertainMeters,
            doubtful: match.uncertainSpans
        )
    }

    /// Turns with road names for a line already on the road network, or nil when routing would take other roads.
    func namedTurns(along line: [CLLocationCoordinate2D]) async -> DirectionsRoute? {
        let cumulative = RouteGeometry.cumulativeDistances(line)
        guard let total = cumulative.last, total > 0 else { return nil }
        let legs = min(40, max(1, Int(total / 1500)))
        let vias = (0...legs).compactMap {
            RouteGeometry.coordinate(atDistance: total * Double($0) / Double(legs), polyline: line, cumulative: cumulative)
        }
        guard let route = try? await retrying({ try await self.turnFinder(vias) }) else { return nil }

        let found = PolylineEncoder.decode(route.encodedPolyline, precision: 6)
        guard found.count >= 2, abs(route.distance - total) <= max(100, total * 0.03) else { return nil }
        let checks = (0...100).compactMap {
            RouteGeometry.coordinate(atDistance: total * Double($0) / 100, polyline: line, cumulative: cumulative)
        }
        return checks.allSatisfy { CommuteRouteCheck.distance(from: $0, to: found) <= 30 } ? route : nil
    }

    // MARK: - Requests

    private func fetchRoute(through vias: [Int], of trace: Trace) async throws -> ViaRouteResponse.Route {
        let coordinates = vias.map {
            let c = trace.samples[$0].coordinate
            return String(format: "%.6f,%.6f", c.longitude, c.latitude)
        }.joined(separator: ";")
        // Headings keep a point from snapping onto the opposite side of a divided road.
        let bearings = vias.map { trace.heading(at: $0).map { "\(Int($0) % 360),45" } ?? "" }.joined(separator: ";")

        var components = URLComponents(string: "https://router.project-osrm.org/route/v1/driving/\(coordinates)")
        components?.queryItems = [
            URLQueryItem(name: "continue_straight", value: "true"),
            URLQueryItem(name: "geometries", value: "polyline6"),
            URLQueryItem(name: "overview", value: "full"),
            URLQueryItem(name: "bearings", value: bearings),
        ]
        guard let url = components?.url else { throw MapMatchingError.noMatch }
        if let answer = answers[url] { return answer }

        var request = URLRequest(url: url)
        request.timeoutInterval = 25
        request.setValue("Steddi/1.0 (steddi.io)", forHTTPHeaderField: "User-Agent")

        let route = try await retrying {
            let (data, response) = try await self.transport(request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 400 { throw MapMatchingError.noMatch }
            guard status == 200 else { throw MapMatchingError.serverUnavailable }
            let result = try JSONDecoder().decode(ViaRouteResponse.self, from: data)
            guard result.code == "Ok", let route = result.routes?.first else { throw MapMatchingError.noMatch }
            return route
        }
        answers[url] = route
        return route
    }

    private func retrying<T>(_ work: () async throws -> T) async throws -> T {
        for attempt in 1...Self.attempts {
            do {
                return try await work()
            } catch MapMatchingError.noMatch {
                throw MapMatchingError.noMatch
            } catch {
                try Task.checkCancellation()
                if attempt < Self.attempts { try await pause(Double(attempt * 2 - 1)) }
            }
        }
        throw MapMatchingError.serverUnavailable
    }
}

extension MapMatchingService {
    struct Fit {
        /// Trace points the line misses worst, one per leg.
        var added: Set<Int> = []
        /// Route points that forced a detour the driver never made.
        var dropped: Set<Int> = []
        var unmatchedMeters: Double = 0
        var detourMeters: Double = 0
        /// Length of line the driver was never near, such as a spur into a parking lot.
        var strayMeters: Double = 0
        var error: Double { unmatchedMeters + detourMeters + strayMeters }
    }

    /// A recorded drive thinned to evenly spaced points.
    struct Trace {
        /// Neighboring samples this far apart mean GPS was out between them.
        static let gapSpacing: Double = 250

        private(set) var samples: [GPSPoint] = []
        private(set) var along: [Double] = []
        /// Distance covered while GPS was out.
        private(set) var gapMeters: Double = 0
        private var gaps: [(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D)] = []

        var length: Double { along.last ?? 0 }

        init(_ points: [GPSPoint]) {
            for (previous, point) in zip(points, points.dropFirst()) {
                let distance = RouteGeometry.haversineDistance(from: previous.coordinate, to: point.coordinate)
                let seconds = point.timestamp.timeIntervalSince(previous.timestamp)
                if seconds > DriveMeasure.maxSampleGapSeconds, distance > 300 {
                    gapMeters += distance
                    gaps.append((previous.coordinate, point.coordinate))
                }
            }

            for point in points {
                guard let last = samples.last else {
                    samples.append(point)
                    continue
                }
                let distance = RouteGeometry.haversineDistance(from: last.coordinate, to: point.coordinate)
                let seconds = point.timestamp.timeIntervalSince(last.timestamp)
                // Hand-drawn strokes carry no speed and made-up times, so only real fixes are checked for jumps.
                let isJump = point.speed >= 0 && distance > max(0, seconds) * DriveRecord.maxPlausibleSpeedMps
                if distance >= MapMatchingService.sampleSpacing, !isJump {
                    samples.append(point)
                }
            }
            along = RouteGeometry.cumulativeDistances(samples.map(\.coordinate))
        }

        func gapSpans(on line: [CLLocationCoordinate2D]) -> [ClosedRange<Double>] {
            let cumulative = RouteGeometry.cumulativeDistances(line)
            return gaps.compactMap { gap in
                let from = RouteGeometry.alongDistance(of: gap.from, polyline: line, cumulative: cumulative)
                let to = RouteGeometry.alongDistance(of: gap.to, polyline: line, cumulative: cumulative)
                return to > from ? from...to : nil
            }
        }

        func firstVias(spacing: Double) -> [Int] {
            let step = max(spacing, length / Double(MapMatchingService.maximumVias / 2))
            var vias = [0]
            for i in samples.indices where along[i] - along[vias[vias.count - 1]] >= step { vias.append(i) }
            if vias[vias.count - 1] != samples.count - 1 { vias.append(samples.count - 1) }
            return vias
        }

        /// Direction of travel at a point, or nil at corners and beside gaps where it would mislead.
        func heading(at i: Int) -> Double? {
            var legs: [Double] = []
            for (a, b) in [(i - 1, i), (i, i + 1)] where a >= 0 && b < samples.count {
                guard along[b] - along[a] < Self.gapSpacing else { return nil }
                legs.append(RouteGeometry.bearing(from: samples[a].coordinate, to: samples[b].coordinate))
            }
            guard let first = legs.first else { return nil }
            guard let second = legs.dropFirst().first else { return RouteGeometry.normalizeBearing(first) }
            let turn = (second - first + 540).truncatingRemainder(dividingBy: 360) - 180
            return abs(turn) > 30 ? nil : RouteGeometry.normalizeBearing(first + turn / 2)
        }

        func fit(
            line: [CLLocationCoordinate2D],
            legLengths: [Double],
            vias: [Int],
            rejected: Set<Int>
        ) -> Fit {
            var fit = Fit()
            let cumulative = RouteGeometry.cumulativeDistances(line)
            let reported = legLengths.reduce(0, +)
            let scale = reported > 0 ? (cumulative.last ?? 0) / reported : 1
            var extra: [Double] = []
            var position = 0.0
            var strays: Set<Int> = []

            for (leg, legLength) in legLengths.enumerated() {
                let from = vias[leg], to = vias[leg + 1]
                let lower = position - 60
                position += legLength * scale
                let upper = position + 60
                let segments = (0..<(line.count - 1)).filter { cumulative[$0 + 1] >= lower && cumulative[$0] <= upper }

                var worst: (index: Int, excess: Double)?
                for i in from...to {
                    let point = samples[i].coordinate
                    let off = segments.reduce(Double.greatestFiniteMagnitude) {
                        min($0, RouteGeometry.projectOntoSegment(point: point, segStart: line[$1], segEnd: line[$1 + 1]).distance)
                    }
                    let excess = off - max(35, samples[i].horizontalAccuracy * 2)
                    guard excess > 0 else { continue }
                    if i > from { fit.unmatchedMeters += along[i] - along[i - 1] }
                    if i > from, i < to, !rejected.contains(i), excess > (worst?.excess ?? 0) { worst = (i, excess) }
                }

                let span = along[to] - along[from]
                // The road across a gap is longer than the straight line between its ends.
                let gaps = (from..<to).map { along[$0 + 1] - along[$0] }.filter { $0 >= Self.gapSpacing }.reduce(0, +)
                let over = legLength * scale - span
                extra.append(over > 0 ? max(0, over - gaps) : over)
                if let worst {
                    fit.added.insert(worst.index)
                } else if to - from > 1, extra[leg] < -max(200, span * 0.15), !rejected.contains((from + to) / 2) {
                    fit.added.insert((from + to) / 2)
                }
                fit.detourMeters += max(0, extra[leg] - max(200, span * 0.15))

                var spot = max(0, lower + 60)
                while spot <= upper - 60 {
                    if isStray(spot, line: line, cumulative: cumulative, from: from, to: to) {
                        fit.strayMeters += 25
                        strays.insert(spot - lower < upper - spot ? from : to)
                    }
                    spot += 25
                }
            }

            for k in 1..<max(1, vias.count - 1) {
                let span = along[vias[k + 1]] - along[vias[k - 1]]
                if extra[k - 1] + extra[k] > max(200, span * 0.15) { fit.dropped.insert(vias[k]) }
            }
            // Only once the rest has settled: doing it sooner makes the rounds chase each other.
            if fit.added.isEmpty, fit.dropped.isEmpty {
                fit.dropped = strays.subtracting(rejected).subtracting([0, samples.count - 1])
            }
            return fit
        }

        private func isStray(
            _ distance: Double,
            line: [CLLocationCoordinate2D],
            cumulative: [Double],
            from: Int,
            to: Int
        ) -> Bool {
            guard let spot = RouteGeometry.coordinate(atDistance: distance, polyline: line, cumulative: cumulative) else { return false }
            var nearest = (index: from, distance: Double.greatestFiniteMagnitude)
            for i in max(0, from - 1)..<min(samples.count - 1, to + 1) {
                let off = RouteGeometry.projectOntoSegment(
                    point: spot, segStart: samples[i].coordinate, segEnd: samples[i + 1].coordinate
                ).distance
                if off < nearest.distance { nearest = (i, off) }
            }
            let insideGap = along[nearest.index + 1] - along[nearest.index] >= Self.gapSpacing
            return !insideGap && nearest.distance > max(35, samples[nearest.index].horizontalAccuracy * 2)
        }
    }
}

struct MatchedRoute {
    let encodedPolyline: String
    let coordinates: [CLLocationCoordinate2D]
    let distanceMeters: Double
    var steps: [DirectionsStep] = []
    var unmatchedMeters: Double = 0
    var gapMeters: Double = 0
    /// Where along the line, in meters, GPS was out and the road is a guess.
    var doubtful: [ClosedRange<Double>] = []
}

enum MapMatchingError: Error, LocalizedError, Equatable {
    case insufficientPoints
    case serverUnavailable
    case noMatch

    var errorDescription: String? {
        switch self {
        case .insufficientPoints: return "Not enough GPS to build a route."
        case .serverUnavailable: return "The route service didn't answer."
        case .noMatch: return "This drive couldn't be matched to mapped roads."
        }
    }
}

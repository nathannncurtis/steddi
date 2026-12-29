import Foundation
import CoreLocation

/// OSRM requests that turn a drawn stroke or a named road into road geometry.
struct ZoneRoadService: Sendable {
    /// Returns the response body, or throws when the server did not answer with success.
    typealias Transport = @Sendable (URLRequest) async throws -> Data
    typealias Pause = @Sendable () async throws -> Void

    private static let server = "https://router.project-osrm.org"
    private static let strokeSpacingMeters = 25.0
    private static let maximumStrokeSteps = 495.0
    private static let firstViaSpacingMeters = 1000.0
    private static let maximumVias = 40
    private static let maximumRounds = 5
    // A fingertip covers more map than the road it is tracing.
    private static let strokeToleranceMeters = 40.0
    private static let maximumStrayShare = 0.1
    private static let minimumNamedShare = 0.5

    private let transport: Transport
    private let pause: Pause

    init(
        transport: @escaping Transport = ZoneRoadService.download,
        pause: @escaping Pause = { try await Task.sleep(for: .seconds(1)) }
    ) {
        self.transport = transport
        self.pause = pause
    }

    static let download: Transport = { request in
        let (data, response) = try await URLSession.shared.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return data
        // OSRM answers 400 when it finds no road near the points.
        case 400: throw ZoneDrawingError.snapFailed
        default: throw URLError(.badServerResponse)
        }
    }

    // MARK: - Stroke

    /// The road under a drawn stroke.
    func match(stroke: [CLLocationCoordinate2D]) async throws -> [CLLocationCoordinate2D] {
        let points = Self.resample(stroke)
        guard points.count >= 2 else { throw ZoneDrawingError.insufficientStroke }
        do {
            return try await road(under: points)
        } catch let error as ZoneDrawingError {
            // A one-way road only routes in its own direction, and a zone has none.
            guard let line = try? await road(under: Array(points.reversed())) else { throw error }
            return line
        }
    }

    /// Routes through a few points of the stroke, adding more where the route leaves it. The
    /// public match endpoint fails beyond about ten points, so it cannot take a whole stroke.
    private func road(under points: [CLLocationCoordinate2D]) async throws -> [CLLocationCoordinate2D] {
        var vias = Self.firstVias(for: points)
        var rejected: Set<Int> = []
        var best: (line: [CLLocationCoordinate2D], strayShare: Double)?

        for round in 0..<Self.maximumRounds {
            if round > 0 { try await pause() }
            let line: [CLLocationCoordinate2D]
            do {
                line = try await route(through: vias, of: points)
            } catch ZoneDrawingError.snapFailed where best != nil {
                break
            }

            let misses = points.map { RouteGeometry.distance(from: $0, toPolyline: line) }
            let lineSamples = Self.resample(line)
            let strays = lineSamples.filter {
                RouteGeometry.distance(from: $0, toPolyline: points) > Self.strokeToleranceMeters
            }
            let missed = misses.filter { $0 > Self.strokeToleranceMeters }.count
            let share = max(
                Double(missed) / Double(points.count),
                Double(strays.count) / Double(max(lineSamples.count, 1))
            )
            if share < best?.strayShare ?? .infinity { best = (line, share) }
            if share == 0 { break }

            var next = Set(vias)
            for (from, to) in zip(vias, vias.dropFirst()) {
                let worst = (from..<to).dropFirst()
                    .filter { misses[$0] > Self.strokeToleranceMeters && !rejected.contains($0) }
                    .max { misses[$0] < misses[$1] }
                if let worst { next.insert(worst) }
            }
            if next.count == vias.count {
                // The route covers the stroke but wanders, so a point sits on the wrong road.
                for stray in strays {
                    let nearest = vias.min {
                        RouteGeometry.haversineDistance(from: points[$0], to: stray)
                            < RouteGeometry.haversineDistance(from: points[$1], to: stray)
                    }
                    if let nearest, nearest != 0, nearest != points.count - 1 {
                        next.remove(nearest)
                        rejected.insert(nearest)
                    }
                }
            }
            guard next != Set(vias), next.count <= Self.maximumVias else { break }
            vias = next.sorted()
        }

        guard let result = best else { throw ZoneDrawingError.snapFailed }
        guard result.strayShare <= Self.maximumStrayShare else { throw ZoneDrawingError.partialMatch }
        return result.line
    }

    private static func firstVias(for points: [CLLocationCoordinate2D]) -> [Int] {
        let last = points.count - 1
        let length = RouteGeometry.cumulativeDistances(points).last ?? 0
        let spacing = max(firstViaSpacingMeters, length / Double(maximumVias / 2))
        let step = max(1, Int(spacing / max(length / Double(last), 1)))
        return stride(from: 0, to: last, by: step).filter { $0 == 0 || last - $0 >= step / 2 } + [last]
    }

    private func route(
        through vias: [Int], of points: [CLLocationCoordinate2D]
    ) async throws -> [CLLocationCoordinate2D] {
        // Headings keep a point off the opposite side of a divided road.
        let bearings = vias
            .map { Self.heading(at: $0, of: points).map { "\(Int($0) % 360),60" } ?? "" }
            .joined(separator: ";")
        let request = try Self.request(points: vias.map { points[$0] }, query: [
            URLQueryItem(name: "continue_straight", value: "true"),
            URLQueryItem(name: "bearings", value: bearings),
        ])
        let data = try await transport(request)
        let response = try JSONDecoder().decode(ZoneRouteResponse.self, from: data)
        guard let geometry = response.routes?.first?.geometry else { throw ZoneDrawingError.snapFailed }
        let line = RouteGeometry.removeSpikes(PolylineEncoder.decode(geometry, precision: 6))
        guard line.count >= 2 else { throw ZoneDrawingError.snapFailed }
        return line
    }

    /// Direction of the stroke around a point, or nil at a corner.
    private static func heading(at index: Int, of points: [CLLocationCoordinate2D]) -> Double? {
        let before = max(0, index - 4), after = min(points.count - 1, index + 4)
        if before < index, after > index {
            let arriving = RouteGeometry.bearing(from: points[before], to: points[index])
            let leaving = RouteGeometry.bearing(from: points[index], to: points[after])
            guard abs((leaving - arriving).remainder(dividingBy: 360)) <= 30 else { return nil }
        }
        return RouteGeometry.bearing(from: points[before], to: points[after])
    }

    /// Evenly spaced points along the stroke, wider apart on very long ones so
    /// checking the route against them stays quick.
    static func resample(_ stroke: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
        let cumulative = RouteGeometry.cumulativeDistances(stroke)
        guard stroke.count >= 2, let length = cumulative.last, length > 0 else { return [] }
        let steps = Int(min(max((length / strokeSpacingMeters).rounded(.up), 1), maximumStrokeSteps))
        return (0...steps).compactMap {
            RouteGeometry.coordinate(
                atDistance: length * Double($0) / Double(steps), polyline: stroke, cumulative: cumulative
            )
        }
    }

    // MARK: - Named road

    /// The stretch of `roadName` driven between two places.
    func follow(
        roadName: String,
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D
    ) async throws -> [CLLocationCoordinate2D] {
        let request = try Self.request(
            points: [start, end], query: [URLQueryItem(name: "steps", value: "true")]
        )
        let data = try await transport(request)
        let response = try JSONDecoder().decode(ZoneRouteResponse.self, from: data)
        let steps = (response.routes?.first?.legs ?? []).flatMap { $0.steps ?? [] }
        let isNamed = steps.map { RoadName.matches(roadName, name: $0.name, ref: $0.ref) }
        let named = zip(steps, isNamed).reduce(0.0) { $0 + ($1.1 ? $1.0.distance : 0) }
        let total = steps.reduce(0.0) { $0 + $1.distance }
        guard total > 0, named > total * Self.minimumNamedShare,
              let first = isNamed.firstIndex(of: true), let last = isNamed.lastIndex(of: true) else {
            throw ZoneDrawingError.roadNotMatched
        }
        let line = steps[first...last].flatMap { PolylineEncoder.decode($0.geometry, precision: 6) }
        let clean = RouteGeometry.removeSpikes(line)
        guard clean.count >= 2 else { throw ZoneDrawingError.roadNotMatched }
        return clean
    }

    private static func request(
        points: [CLLocationCoordinate2D], query: [URLQueryItem]
    ) throws -> URLRequest {
        let path = points
            .map { String(format: "%.6f,%.6f", $0.longitude, $0.latitude) }
            .joined(separator: ";")
        guard var components = URLComponents(string: "\(server)/route/v1/driving/\(path)") else {
            throw ZoneDrawingError.snapFailed
        }
        components.queryItems = [
            URLQueryItem(name: "overview", value: "full"),
            URLQueryItem(name: "geometries", value: "polyline6"),
        ] + query
        guard let url = components.url else { throw ZoneDrawingError.snapFailed }
        var request = URLRequest(url: url)
        request.timeoutInterval = 25
        request.setValue("Steddi/1.0 (steddi.io)", forHTTPHeaderField: "User-Agent")
        return request
    }
}

private struct ZoneRouteResponse: Decodable {
    let routes: [Route]?

    struct Route: Decodable {
        let geometry: String?
        let legs: [Leg]
    }
    struct Leg: Decodable { let steps: [Step]? }
    struct Step: Decodable {
        let distance: Double
        let geometry: String
        let name: String
        let ref: String?
    }
}

/// Compares a typed road name with OpenStreetMap's name and route number.
enum RoadName {
    private static let shortForms = [
        "street": "st", "saint": "st", "avenue": "ave", "av": "ave", "boulevard": "blvd",
        "road": "rd", "drive": "dr", "doctor": "dr", "lane": "ln", "court": "ct", "place": "pl",
        "parkway": "pkwy", "highway": "hwy", "freeway": "fwy", "expressway": "expy",
        "turnpike": "tpke", "mount": "mt", "interstate": "i", "route": "rt", "rte": "rt",
        "north": "n", "south": "s", "east": "e", "west": "w",
    ]
    private static let numberedRoadWords: Set<String> = [
        "i", "us", "hwy", "fwy", "rt", "state", "sr", "n", "s", "e", "w",
    ]

    static func matches(_ typed: String, name: String, ref: String?) -> Bool {
        let wanted = words(typed).filter { $0 != "the" }
        guard !wanted.isEmpty else { return false }
        if Set(wanted).isSubset(of: words(name)) { return true }

        let numbers = wanted.filter { Int($0) != nil }
        let others = Set(wanted).subtracting(numbers)
        guard numbers.count == 1, let ref else { return false }
        return ref.split(separator: ";").map { words(String($0)) }.contains { route in
            guard route.contains(numbers[0]) else { return false }
            // The state prefix, as in "CA 85", counts as a road word.
            guard others.isSubset(of: numberedRoadWords.union(route)) else { return false }
            return others.intersection(["i", "us"]).isSubset(of: route)
        }
    }

    /// Lowercase words in short form, with "I91" split into "i" and "91".
    private static func words(_ text: String) -> [String] {
        var result: [String] = []
        var word = ""
        for character in text.lowercased() {
            if !character.isLetter && !character.isNumber {
                if character == "'" || character == "’" || character == "." { continue }
                result.append(word)
                word = ""
            } else {
                if character.isNumber, let last = word.last, last.isLetter {
                    result.append(word)
                    word = ""
                }
                word.append(character)
            }
        }
        result.append(word)
        return result.filter { !$0.isEmpty }.map { shortForms[$0] ?? $0 }
    }
}

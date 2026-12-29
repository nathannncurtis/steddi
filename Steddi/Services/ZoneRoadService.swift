import Foundation
import CoreLocation

/// OSRM requests that turn a drawn stroke or a named road into road geometry.
struct ZoneRoadService: Sendable {
    /// Returns the response body, or throws when the server did not answer with success.
    typealias Transport = @Sendable (URLRequest) async throws -> Data

    private static let server = "https://router.project-osrm.org"
    private static let coordinatesPerRequest = 100
    private static let maximumRequests = 5
    private static let strokeSpacingMeters = 25.0
    // A fingertip is far less accurate than the 5 m GPS error OSRM assumes.
    private static let strokeRadiusMeters = 25
    private static let minimumMatchedShare = 0.6
    private static let minimumNamedShare = 0.5

    private let transport: Transport

    init(transport: @escaping Transport = ZoneRoadService.download) {
        self.transport = transport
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

    /// Snaps a drawn stroke to roads, keeping every matched piece of it.
    func match(stroke: [CLLocationCoordinate2D]) async throws -> [CLLocationCoordinate2D] {
        let points = Self.resample(stroke)
        guard points.count >= 2 else { throw ZoneDrawingError.insufficientStroke }

        var line: [CLLocationCoordinate2D] = []
        var matchedMeters = 0.0
        var start = 0
        while start < points.count - 1 {
            let end = min(start + Self.coordinatesPerRequest, points.count)
            let chunk = Array(points[start..<end])
            let request = try Self.request(
                service: "match", points: chunk,
                query: [URLQueryItem(
                    name: "radiuses",
                    value: Array(repeating: "\(Self.strokeRadiusMeters)", count: chunk.count).joined(separator: ";")
                )]
            )
            let data = try await transport(request)
            let response = try JSONDecoder().decode(MapMatchingResponse.self, from: data)
            guard let matchings = response.matchings, !matchings.isEmpty else { throw ZoneDrawingError.snapFailed }
            for matching in matchings {
                line += PolylineEncoder.decode(matching.geometry, precision: 6)
                matchedMeters += matching.distance
            }
            start = end - 1
        }

        let drawnMeters = RouteGeometry.cumulativeDistances(points).last ?? 0
        guard matchedMeters >= drawnMeters * Self.minimumMatchedShare else { throw ZoneDrawingError.partialMatch }
        let clean = RouteGeometry.removeSpikes(line)
        guard clean.count >= 2 else { throw ZoneDrawingError.snapFailed }
        return clean
    }

    /// Evenly spaced points along the stroke, wider apart on very long ones so the
    /// whole stroke fits in a few requests.
    static func resample(_ stroke: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
        let cumulative = RouteGeometry.cumulativeDistances(stroke)
        guard stroke.count >= 2, let length = cumulative.last, length > 0 else { return [] }
        let mostSteps = Double(maximumRequests * (coordinatesPerRequest - 1))
        let steps = Int(min(max((length / strokeSpacingMeters).rounded(.up), 1), mostSteps))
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
            service: "route", points: [start, end], query: [URLQueryItem(name: "steps", value: "true")]
        )
        let data = try await transport(request)
        let response = try JSONDecoder().decode(NamedRouteResponse.self, from: data)
        let steps = (response.routes?.first?.legs ?? []).flatMap(\.steps)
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
        service: String, points: [CLLocationCoordinate2D], query: [URLQueryItem]
    ) throws -> URLRequest {
        let path = points
            .map { String(format: "%.6f,%.6f", $0.longitude, $0.latitude) }
            .joined(separator: ";")
        guard var components = URLComponents(string: "\(server)/\(service)/v1/driving/\(path)") else {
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

private struct NamedRouteResponse: Decodable {
    let routes: [Route]?

    struct Route: Decodable { let legs: [Leg] }
    struct Leg: Decodable { let steps: [Step] }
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
            // The state prefix, as in "CA 60", counts as a road word.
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

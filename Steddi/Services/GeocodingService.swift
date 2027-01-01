import Foundation
import CoreLocation
import MapKit

/// Wraps Apple's MKLocalSearch for place search (forward geocoding).
final class GeocodingService {

    init() {}

    /// Search for places matching a query string.
    /// Biases results toward the given proximity coordinate.
    func search(
        query: String,
        proximity: CLLocationCoordinate2D? = nil,
        limit: Int = 10
    ) async throws -> [GeocodingResult] {
        guard !query.isEmpty else { return [] }

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query

        if let prox = proximity {
            request.region = MKCoordinateRegion(
                center: prox,
                span: MKCoordinateSpan(latitudeDelta: 0.5, longitudeDelta: 0.5)
            )
        }

        let localSearch = MKLocalSearch(request: request)
        let response = try await localSearch.start()

        // Parse a wider window than `limit` so the proximity re-rank can pull a
        // nearby low-relevance result into the returned set. MKLocalSearch orders
        // by relevance, so truncating to `limit` BEFORE scoring would discard a
        // closer match Apple ranked just outside the cut. Cap the window so the
        // sort cost stays bounded for pathologically large responses.
        let window = limit * 3
        let parsed = response.mapItems.prefix(window).enumerated().compactMap { (index, mapItem) -> (result: GeocodingResult, apiRank: Int)? in
            let name = mapItem.name ?? "Unknown"
            let coordinate = mapItem.location.coordinate
            let address = mapItem.addressRepresentations?.fullAddress(includingRegion: false, singleLine: true) ?? name

            let geocodingResult = GeocodingResult(
                name: name,
                address: address,
                coordinate: coordinate
            )
            return (result: geocodingResult, apiRank: index)
        }

        return Self.rank(parsed, proximity: proximity, limit: limit, query: query)
    }

    /// Combined proximity + relevance ranking, applied over the FULL parsed
    /// window and truncated to `limit` only AFTER sorting — so a nearer result
    /// ranked just outside the relevance cut can still survive. Apple's first answer
    /// always stays, and a name typed exactly goes to the top. Pure and static
    /// so the ordering is unit-testable without MKLocalSearch.
    static func rank(
        _ parsed: [(result: GeocodingResult, apiRank: Int)],
        proximity: CLLocationCoordinate2D?,
        limit: Int,
        query: String = ""
    ) -> [GeocodingResult] {
        let ordered = nearestFirst(parsed, to: proximity)
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        func isExact(_ name: String) -> Bool {
            !typed.isEmpty && name.compare(typed, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
        let exact = ordered.filter { isExact($0.result.name) }
        var kept = Array((exact + ordered.filter { !isExact($0.result.name) }).prefix(limit))
        if let first = parsed.min(by: { $0.apiRank < $1.apiRank }), !kept.isEmpty,
           !kept.contains(where: { $0.apiRank == first.apiRank }) {
            kept[kept.count - 1] = first
        }
        return kept.map(\.result)
    }

    private static func nearestFirst(
        _ parsed: [(result: GeocodingResult, apiRank: Int)], to proximity: CLLocationCoordinate2D?
    ) -> [(result: GeocodingResult, apiRank: Int)] {
        // No proximity to bias toward: keep relevance order.
        guard let prox = proximity else { return parsed }

        let userLocation = CLLocation(latitude: prox.latitude, longitude: prox.longitude)
        let denominator = max(Double(parsed.count), 1.0)

        return parsed.sorted { a, b in
            let distA = userLocation.distance(from: CLLocation(latitude: a.result.coordinate.latitude, longitude: a.result.coordinate.longitude))
            let distB = userLocation.distance(from: CLLocation(latitude: b.result.coordinate.latitude, longitude: b.result.coordinate.longitude))

            // Combined score: API relevance (lower rank = more relevant) + distance penalty
            // Normalize distance to ~0-1 range (50km = 1.0)
            let distScoreA = min(distA / 50_000, 1.0)
            let distScoreB = min(distB / 50_000, 1.0)

            // API rank normalized to 0-1
            let relevanceA = Double(a.apiRank) / denominator
            let relevanceB = Double(b.apiRank) / denominator

            // Weight: 60% proximity, 40% relevance
            let scoreA = distScoreA * 0.6 + relevanceA * 0.4
            let scoreB = distScoreB * 0.6 + relevanceB * 0.4

            return scoreA < scoreB
        }
    }

}

struct GeocodingResult: Identifiable, Hashable {
    /// The same place keeps its id from one answer to the next.
    let id: String
    let name: String
    let address: String
    let coordinate: CLLocationCoordinate2D

    init(name: String, address: String, coordinate: CLLocationCoordinate2D) {
        self.name = name
        self.address = address
        self.coordinate = coordinate
        id = "\(name)|" + String(format: "%.4f,%.4f", coordinate.latitude, coordinate.longitude)
    }

    init(_ place: PinnedLocation) {
        self.init(name: place.name, address: place.address ?? "", coordinate: place.coordinate)
    }

    static func == (lhs: GeocodingResult, rhs: GeocodingResult) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

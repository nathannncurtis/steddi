import CoreLocation
import Foundation
import MapKit

/// What Apple calls a spot on the map.
enum PlaceLookup {
    struct Found: Equatable, Sendable {
        let name: String
        let address: String?
    }

    static let waitSeconds = 5.0

    /// Nil without a signal, and when the answer takes longer than a driver waits for a name.
    @MainActor
    static func name(at coordinate: CLLocationCoordinate2D) async -> Found? {
        await TimeLimit.value(within: waitSeconds) {
            guard let item = await mapItem(at: coordinate) else { return nil }
            let address = fullAddress(of: item)
            let name = item.name ?? ""
            let town = item.addressRepresentations?.cityName ?? ""
            // A business or a park is known by its name alone; a street needs its town.
            let parts = item.pointOfInterestCategory == nil ? [name, town == name ? "" : town] : [name]
            let words = parts.filter { !$0.isEmpty }.joined(separator: ", ")
            return words.isEmpty ? nil : Found(name: words, address: address)
        }
    }

    /// The name by itself and an address without its country, to fill in a place being saved.
    @MainActor
    static func at(_ coordinate: CLLocationCoordinate2D) async -> Found? {
        guard let item = await mapItem(at: coordinate) else { return nil }
        let address = item.addressRepresentations?.fullAddress(includingRegion: false, singleLine: true)
        return Found(name: item.name ?? "", address: address)
    }

    @MainActor
    static func address(at coordinate: CLLocationCoordinate2D) async -> String? {
        await mapItem(at: coordinate).flatMap(fullAddress)
    }

    @MainActor
    private static func mapItem(at coordinate: CLLocationCoordinate2D) async -> MKMapItem? {
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        guard let request = MKReverseGeocodingRequest(location: location) else { return nil }
        return try? await request.mapItems.first
    }

    private static func fullAddress(of item: MKMapItem) -> String? {
        item.addressRepresentations?.fullAddress(includingRegion: true, singleLine: true)
    }
}

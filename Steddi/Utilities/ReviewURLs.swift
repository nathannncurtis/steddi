import CoreLocation
import Foundation
import MapKit

/// Opens a saved place in Yelp, Google Maps or Apple Maps.
/// The two web links carry the place's name and address, never its coordinates.
enum ReviewURLs {

    /// `urlQueryAllowed` without the characters that split a query string.
    private static let queryValueAllowed: CharacterSet = {
        var set = CharacterSet.urlQueryAllowed
        set.remove(charactersIn: "&?#=+/")
        return set
    }()

    private static func escaped(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) ?? ""
    }

    static func yelpSearchURL(name: String, address: String) -> URL? {
        URL(string: "https://www.yelp.com/search?find_desc=\(escaped(name))&find_loc=\(escaped(address))")
    }

    static func googleMapsURL(name: String, address: String) -> URL? {
        let query = name.isEmpty ? address : "\(name), \(address)"
        return URL(string: "https://www.google.com/maps/search/?api=1&query=\(escaped(query))")
    }

    /// A pin with the place's name, at its exact position.
    static func appleMapsItem(name: String, coordinate: CLLocationCoordinate2D) -> MKMapItem {
        let item = MKMapItem(
            location: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude), address: nil
        )
        item.name = name
        return item
    }

    /// The saved address, or the one Apple has for the place's position. Nil when neither exists.
    @MainActor
    static func address(
        saved: String?,
        name: String,
        coordinate: CLLocationCoordinate2D,
        lookUp: @MainActor (CLLocationCoordinate2D) async -> String? = ReviewURLs.appleAddress
    ) async -> String? {
        // Search results without an address are saved with their name in its place.
        if let saved, !saved.isEmpty, saved != name { return saved }
        guard let found = await lookUp(coordinate), !found.isEmpty else { return nil }
        return found
    }

    @MainActor
    private static func appleAddress(at coordinate: CLLocationCoordinate2D) async -> String? {
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        guard let request = MKReverseGeocodingRequest(location: location),
              let item = try? await request.mapItems.first else { return nil }
        return item.addressRepresentations?.fullAddress(includingRegion: true, singleLine: true)
    }
}

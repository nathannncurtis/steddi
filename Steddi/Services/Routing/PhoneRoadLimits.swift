import Foundation
import CoreLocation

/// Speed limits along a line, read from the roads saved on the phone.
struct PhoneRoadLimits: Sendable {
    private static let radiusMeters = 35.0

    private let cache: RoadDataCache

    init(directory: URL) {
        cache = RoadDataCache(directory: directory, maxFiles: nil)
    }

    /// The document a map server gives for the limit query on this line, or nil unless every road there is saved.
    func document(along line: [CLLocationCoordinate2D], now: Date, allowExpired: Bool) -> Data? {
        let reach = RoadBand.sampleSpacing / 2 + Self.radiusMeters
        let needed = RoadBand.samples(along: line).reduce(into: Set<RoadTile>()) { tiles, point in
            for tier in RoadBand.tiers { tiles.formUnion(RoadBand.tiles(around: point, meters: reach, tier: tier)) }
        }
        let held = cache.savedFiles()
            .filter { allowExpired || now.timeIntervalSince($0.fetchedAt) < RoadDataCache.timeToLive }
            .reduce(into: Set<RoadTile>()) { $0.formUnion($1.tiles) }
        guard !needed.isEmpty, needed.isSubset(of: held) else { return nil }
        let roads = OverpassGraphResponse(
            combining: cache.downloads(covering: needed, now: now, allowExpired: allowExpired).map(\.roads)
        )
        var places: [Int64: CLLocationCoordinate2D] = [:]
        for element in roads.elements where element.type == "node" {
            if let lat = element.lat, let lon = element.lon {
                places[element.id] = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            }
        }
        return RoadFiles.limits(in: roads.elements, places: places, along: line, radiusMeters: Self.radiusMeters)
    }
}

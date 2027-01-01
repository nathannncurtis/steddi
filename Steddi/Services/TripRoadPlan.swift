import Foundation
import CoreLocation
import SwiftData

/// Where the driver is likely to go: saved routes, saved places, and the ways between them.
struct TripRoadNeeds: Sendable {
    struct Link: Sendable {
        let from: CLLocationCoordinate2D
        let to: CLLocationCoordinate2D
        /// The toll and highway choices of the drive, since they decide which roads it takes.
        var preferences = RoutePreferences(avoidsTolls: false, avoidsHighways: false)

        var ends: String {
            String(format: "%.4f,%.4f;%.4f,%.4f", from.latitude, from.longitude, to.latitude, to.longitude)
        }

        var key: String { ends + (preferences.avoidsTolls ? ";t" : "") + (preferences.avoidsHighways ? ";h" : "") }

        var meters: Double { RouteGeometry.haversineDistance(from: from, to: to) }
    }

    static let maxPlaces = 25
    static let maxLinks = 20
    private static let neighborsPerPlace = 3
    private static let neighborMeters = 100_000.0
    /// Closer than this, the roads around the two places already meet.
    private static let nearMeters = 2 * TripRoadPlan.placeMeters

    var savedRoutes: [[CLLocationCoordinate2D]] = []
    private(set) var places: [CLLocationCoordinate2D] = []
    private(set) var links: [Link] = []

    var isEmpty: Bool { savedRoutes.isEmpty && places.isEmpty }

    /// The most likely first, for both lists.
    init(
        savedRoutes: [[CLLocationCoordinate2D]], places: [CLLocationCoordinate2D], links: [Link],
        preferences: RoutePreferences = RoutePreferences(avoidsTolls: false, avoidsHighways: false)
    ) {
        self.savedRoutes = savedRoutes.filter { $0.count >= 2 }
        for place in places where self.places.count < Self.maxPlaces && !self.places.contains(where: {
            RouteGeometry.haversineDistance(from: $0, to: place) < 500
        }) {
            self.places.append(place)
        }
        var known = Set<String>()
        func add(_ link: Link) {
            guard self.links.count < Self.maxLinks, link.meters > Self.nearMeters,
                  link.meters <= PhoneRouteFinder.farthestTrip, known.insert(link.key).inserted else { return }
            self.links.append(link)
        }
        for link in links { add(link) }
        let linked = Set(self.links.flatMap { [$0.ends, Link(from: $0.to, to: $0.from).ends] })
        let between = self.places.indices.flatMap { index -> [Link] in
            let here = self.places[index]
            let near = self.places[..<index].map { Link(from: $0, to: here, preferences: preferences) }
                .filter { $0.meters <= Self.neighborMeters }
                .sorted { $0.meters < $1.meters }
            return Array(near.prefix(Self.neighborsPerPlace))
        }
        for link in between.sorted(by: { $0.meters < $1.meters })
        where !linked.contains(link.ends) { add(link) }
    }

    @MainActor
    init(in context: ModelContext) {
        var routes: [[CLLocationCoordinate2D]] = []
        var places: [CLLocationCoordinate2D] = []
        var links: [Link] = []
        func add(_ route: Route) { routes.append(PolylineEncoder.decode(route.encodedPolyline, precision: 6)) }

        for commute in (try? context.fetch(FetchDescriptor<Commute>(sortBy: [SortDescriptor(\.createdAt)]))) ?? [] {
            guard let origin = commute.origin?.coordinate, let destination = commute.destination?.coordinate else { continue }
            places += [origin, destination]
            for direction in [CommuteDirection.originToDestination, .destinationToOrigin] {
                let saved = commute.drivableRoutes(for: direction)
                for route in saved { add(route) }
                if saved.isEmpty {
                    let preferences = RoutePreferences.resolve(commute: commute)
                    links.append(direction == .originToDestination
                        ? Link(from: origin, to: destination, preferences: preferences)
                        : Link(from: destination, to: origin, preferences: preferences))
                }
            }
        }
        let trips = ((try? context.fetch(FetchDescriptor<Trip>())) ?? []).sorted { $0.lastUsedAt > $1.lastUsedAt }
        for trip in trips where !trip.isArchived {
            let stops = trip.orderedStops
            places += stops.map(\.coordinate)
            for route in stops.compactMap(\.savedRoute) { add(route) }
            for (stop, next) in zip(stops, stops.dropFirst()) where next.savedRoute == nil {
                links.append(Link(
                    from: stop.coordinate, to: next.coordinate, preferences: trip.routePreferences(for: next)
                ))
            }
        }
        let pins = (try? context.fetch(FetchDescriptor<PinnedLocation>(sortBy: [SortDescriptor(\.sortOrder)]))) ?? []
        places += pins.map(\.coordinate)
        self.init(savedRoutes: routes, places: places, links: links, preferences: .resolve())
    }
}

/// The roads to have on the phone ahead of time, in the order to fetch them.
struct TripRoadPlan: Sendable {
    static let placeMeters = 3_000.0
    private static let connectorMeters = 5_000.0
    private static let arterialMeters = 10_000.0

    private(set) var pieces: [Set<RoadTile>] = []
    private(set) var kept = RoadShelf.Kept()

    init(_ needs: TripRoadNeeds, lines: [[CLLocationCoordinate2D]]) {
        var claimed = Set<RoadTile>()
        func add(_ tiles: Set<RoadTile>) {
            let new = tiles.subtracting(claimed)
            guard !new.isEmpty else { return }
            claimed.formUnion(new)
            pieces.append(new)
        }
        for tiles in needs.savedRoutes.flatMap(Self.pieces(along:)) {
            kept.savedRoutes.formUnion(tiles)
            add(tiles)
        }
        for place in needs.places { add(Self.tiles(around: place)) }
        for tiles in lines.flatMap(Self.pieces(along:)) { add(tiles) }
        kept.ahead = claimed.subtracting(kept.savedRoutes)
    }

    static func tiles(around place: CLLocationCoordinate2D) -> Set<RoadTile> {
        RoadBand.tiles(around: place, meters: arterialMeters, tier: .arterial)
            .union(RoadBand.tiles(around: place, meters: connectorMeters, tier: .connector))
            .union(RoadBand.tiles(around: place, meters: placeMeters, tier: .local))
            .union(RoadBand.doorstepTiles(near: place))
    }

    private static func pieces(along line: [CLLocationCoordinate2D]) -> [Set<RoadTile>] {
        guard let first = line.first, let last = line.last, line.count >= 2 else { return [] }
        let points = RoadBand.samples(along: line)
        let perPiece = Int(RoadAheadCache.pieceMeters / RoadBand.sampleSpacing)
        var out = stride(from: 0, to: points.count, by: perPiece).map { start in
            points[start..<min(points.count, start + perPiece)]
                .reduce(into: Set<RoadTile>()) { $0.formUnion(RoadBand.tiles(near: $1)) }
        }
        out[0].formUnion(RoadBand.doorstepTiles(near: first))
        out[out.count - 1].formUnion(RoadBand.doorstepTiles(near: last))
        return out
    }
}

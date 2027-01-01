import Foundation
import CoreLocation

/// One drive to find a route for on the phone.
struct PhoneTrip: Sendable {
    let from: CLLocationCoordinate2D
    let to: CLLocationCoordinate2D
    /// Nil when the car is not moving.
    var heading: Double?
    var context = RoutingContext()

    /// Side streets count along the whole of a trip this short, and only near the ends of a longer one.
    static let shortMeters = 25_000.0
    private static let sideStreetMeters = 5_000.0

    var meters: Double { RouteGeometry.haversineDistance(from: from, to: to) }
    var isShort: Bool { meters <= Self.shortMeters }

    /// How far out of the way a place is, in meters.
    func detour(by point: CLLocationCoordinate2D) -> Double {
        RouteGeometry.haversineDistance(from: from, to: point)
            + RouteGeometry.haversineDistance(from: point, to: to) - meters
    }

    var maxDetour: Double { max(10_000, meters * 0.3) }

    func isNearEnd(_ point: CLLocationCoordinate2D) -> Bool {
        RouteGeometry.haversineDistance(from: from, to: point) <= Self.sideStreetMeters
            || RouteGeometry.haversineDistance(from: point, to: to) <= Self.sideStreetMeters
    }
}

/// The saved roads around one trip, joined into a graph.
struct PhoneRoads: Sendable {
    let graph: RoadGraph
    let tiles: Set<RoadTile>
    /// Side streets far from both ends were left out.
    let isThinned: Bool

    /// Files are compressed about seven to one, so this is what an older phone reads in a few seconds.
    static let maxFileBytes = 16 * 1024 * 1024
    static let maxNodes = 400_000

    func covers(_ point: CLLocationCoordinate2D) -> Bool {
        RoadBand.tiles(around: point, meters: 0, tier: .local).isSubset(of: tiles)
    }

    /// Reads the files that matter most first and stops at its limits, one file in memory at a time.
    static func load(for trip: PhoneTrip, from cache: RoadDataCache, everyRoad: Bool, until deadline: Date) -> PhoneRoads {
        var claimed = Set<RoadTile>()
        let wanted = cache.savedFiles().compactMap { file -> (file: RoadDataCache.SavedFile, detour: Double)? in
            var least = Double.infinity
            for tile in file.tiles where !claimed.contains(tile) {
                guard let tier = RoadTier(rawValue: tile.tier) else { continue }
                let scale = tier.cellsPerDegree
                let center = CLLocationCoordinate2D(
                    latitude: (Double(tile.row) + 0.5) / scale, longitude: (Double(tile.column) + 0.5) / scale
                )
                let halfTile = 80_000 / scale
                let detour = max(0, trip.detour(by: center) - 2 * halfTile)
                guard detour <= trip.maxDetour else { continue }
                least = min(least, trip.isNearEnd(center) ? 0 : detour)
                claimed.insert(tile)
            }
            return least.isFinite ? (file, least) : nil
        }.sorted { $0.detour < $1.detour }

        let thins = !everyRoad && !trip.isShort
        var pile = Pile()
        var tiles = Set<RoadTile>()
        var bytes = 0
        for (file, _) in wanted {
            guard !Task.isCancelled, Date() < deadline, pile.nodeCount < maxNodes, bytes + file.bytes <= maxFileBytes else { break }
            guard let roads = cache.roads(in: file) else { continue }
            bytes += file.bytes
            pile.add(roads, sideStreetsWhere: thins ? { trip.isNearEnd($0) } : nil)
            tiles.formUnion(file.tiles)
        }
        return PhoneRoads(graph: RoadGraphBuilder.buildGraph(from: pile.roads), tiles: tiles, isThinned: thins)
    }

    /// Joins files as they are read, so what is not wanted never adds up in memory.
    private struct Pile {
        private var elements: [OverpassGraphResponse.Element] = []
        private var nodes = Set<Int64>()
        private var ways: [Int64: Int] = [:]
        private var rules = Set<Int64>()

        var nodeCount: Int { nodes.count }
        var roads: OverpassGraphResponse { OverpassGraphResponse(elements: elements) }

        mutating func add(
            _ roads: OverpassGraphResponse, sideStreetsWhere isWanted: ((CLLocationCoordinate2D) -> Bool)?
        ) {
            var places: [Int64: CLLocationCoordinate2D] = [:]
            var needed: Set<Int64>?
            if isWanted != nil {
                for element in roads.elements where element.type == "node" {
                    if let lat = element.lat, let lon = element.lon {
                        places[element.id] = CLLocationCoordinate2D(latitude: lat, longitude: lon)
                    }
                }
                needed = []
            }
            for way in roads.elements where way.type == "way" {
                let line = way.nodes ?? []
                if let isWanted, OSMTagParsing.isSideStreet(way.tags),
                   !line.contains(where: { places[$0].map(isWanted) ?? false }) { continue }
                needed?.formUnion(line)
                if let index = ways[way.id] {
                    // The same road can be cut shorter in one file than in another.
                    if line.count > (elements[index].nodes?.count ?? 0) { elements[index] = way }
                } else {
                    ways[way.id] = elements.count
                    elements.append(way)
                }
            }
            for element in roads.elements {
                switch element.type {
                case "node":
                    guard needed?.contains(element.id) ?? true, nodes.insert(element.id).inserted else { continue }
                    elements.append(element)
                case "relation":
                    if rules.insert(element.id).inserted { elements.append(element) }
                default:
                    continue
                }
            }
        }
    }
}

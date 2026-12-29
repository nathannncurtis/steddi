import Foundation
import CoreLocation

// MARK: - Tiles

/// Road data for a set of tiles: the Overpass JSON document (`OverpassGraphResponse`) holding every
/// way of each tile's tier that touches the tile, whole, then the nodes of those ways with their
/// tags, then the turn restrictions on them. Tiles are `RoadTile`s on the `RoadTier` grids.
struct RoadTileData: Sendable {
    /// The document as received; this is what is kept on disk.
    let raw: Data
    let roads: OverpassGraphResponse
}

/// Where road tiles come from. One call is one polite request.
protocol RoadTileSource: Sendable {
    /// Nil when the tiles cannot be had right now.
    func roads(for tiles: Set<RoadTile>) async -> RoadTileData?
}

// MARK: - Road lookup

/// Roads held on the phone.
@MainActor
protocol RoadLookup: AnyObject {
    /// Roads already in memory within `radiusMeters` of a place. Never waits and never downloads.
    func roads(near coordinate: CLLocationCoordinate2D, radiusMeters: Double) -> RoadGraph?

    /// Roads along a line, from memory, then disk, then with `download` the tile source.
    /// Nil when part of the line has no roads to be had.
    func roads(along line: [CLLocationCoordinate2D], download: Bool) async -> RoadGraph?
}

// MARK: - Matching

/// One position report given to the matcher.
struct RoadFix: Sendable, Equatable {
    var coordinate: CLLocationCoordinate2D
    /// Horizontal accuracy in meters.
    var accuracy: Double
    /// Nil for a hand-drawn point, which has no real time.
    var timestamp: Date?
    /// Meters per second, nil when unknown.
    var speed: Double?
    /// Degrees from north, nil when unknown.
    var course: Double?

    static func == (lhs: RoadFix, rhs: RoadFix) -> Bool {
        lhs.coordinate.latitude == rhs.coordinate.latitude
            && lhs.coordinate.longitude == rhs.coordinate.longitude
            && lhs.accuracy == rhs.accuracy && lhs.timestamp == rhs.timestamp
            && lhs.speed == rhs.speed && lhs.course == rhs.course
    }
}

/// A place on a road, in one direction of travel.
struct RoadPosition: Sendable, Equatable {
    /// Index in the graph the match ran on. It means nothing in any other graph.
    let edge: EdgeIndex
    /// OpenStreetMap ids, which stay the same from one graph to the next.
    let wayID: OSMNodeID
    let fromNode: OSMNodeID
    let toNode: OSMNodeID
    /// 0 at `fromNode`, 1 at `toNode`.
    let fraction: Double
    let coordinate: CLLocationCoordinate2D
    /// Direction of travel along the road here, degrees from north.
    let bearing: Double
    /// How far the fix was from the road.
    let distanceMeters: Double
    /// 1 when no other road explains the fixes; 0.5 when another road is as likely as this one.
    let confidence: Double

    static func == (lhs: RoadPosition, rhs: RoadPosition) -> Bool {
        lhs.edge == rhs.edge && lhs.wayID == rhs.wayID && lhs.fromNode == rhs.fromNode
            && lhs.toNode == rhs.toNode && lhs.fraction == rhs.fraction
            && lhs.coordinate.latitude == rhs.coordinate.latitude
            && lhs.coordinate.longitude == rhs.coordinate.longitude
            && lhs.bearing == rhs.bearing && lhs.distanceMeters == rhs.distanceMeters
            && lhs.confidence == rhs.confidence
    }
}

/// A whole trace placed on roads.
struct RoadMatch: Sendable {
    /// Part of one road, in travel order.
    struct Stretch: Sendable, Equatable {
        let edge: EdgeIndex
        let wayID: OSMNodeID
        let fromNode: OSMNodeID
        let toNode: OSMNodeID
        /// Fractions of the edge where the drive entered and left it.
        let start: Double
        let end: Double
        /// True when no fix fell here and the stretch joins the roads on either side.
        let isFilled: Bool
    }

    let line: [CLLocationCoordinate2D]
    let stretches: [Stretch]
    /// One entry per fix given, nil for a fix that was set aside.
    let positions: [RoadPosition?]
    let distanceMeters: Double
    /// Length driven without fixes and joined along connected roads.
    let filledMeters: Double
    /// Part of `filledMeters` where another way through was about as likely.
    let uncertainMeters: Double
    /// Length of trace that had no road within reach.
    let offRoadMeters: Double
    /// The lowest confidence of any stretch with fixes.
    let confidence: Double
}

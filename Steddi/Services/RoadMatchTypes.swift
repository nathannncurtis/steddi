import Foundation
import CoreLocation

/// `raw` is the Overpass JSON that `RoadTiles.overpassQuery` returns, decoded in `roads`.
struct RoadTileData: Sendable {
    /// Tiles answered in full; a tile with no roads counts. The caller asks elsewhere for the rest.
    let tiles: Set<RoadTile>
    let raw: Data
    let roads: OverpassGraphResponse
}

protocol RoadTileSource: Sendable {
    func roads(for tiles: Set<RoadTile>) async -> RoadTileData?
}

@MainActor
protocol RoadLookup: AnyObject {
    /// Tiles behind the roads now in memory, so a caller can tell a dead end from the edge of what is held.
    var loadedTiles: Set<RoadTile> { get }

    /// Never waits and never downloads.
    func roads(near coordinate: CLLocationCoordinate2D, radiusMeters: Double) -> RoadGraph?

    func roads(along line: [CLLocationCoordinate2D], download: Bool) async -> RoadGraph?
}

struct RoadFix: Sendable, Equatable {
    var coordinate: CLLocationCoordinate2D
    var accuracy: Double
    /// Nil for a hand-drawn point, which has no real time.
    var timestamp: Date?
    var speed: Double?
    var course: Double?

    static func == (lhs: RoadFix, rhs: RoadFix) -> Bool {
        lhs.coordinate.latitude == rhs.coordinate.latitude
            && lhs.coordinate.longitude == rhs.coordinate.longitude
            && lhs.accuracy == rhs.accuracy && lhs.timestamp == rhs.timestamp
            && lhs.speed == rhs.speed && lhs.course == rhs.course
    }
}

struct RoadPosition: Sendable, Equatable {
    /// Index in the graph the match ran on. It means nothing in any other graph.
    let edge: EdgeIndex
    let wayID: OSMNodeID
    let fromNode: OSMNodeID
    let toNode: OSMNodeID
    let fraction: Double
    let coordinate: CLLocationCoordinate2D
    let bearing: Double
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

struct RoadMatch: Sendable {
    struct Stretch: Sendable, Equatable {
        let edge: EdgeIndex
        let wayID: OSMNodeID
        let fromNode: OSMNodeID
        let toNode: OSMNodeID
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
    let filledMeters: Double
    /// Part of `filledMeters` where another way through was about as likely.
    let uncertainMeters: Double
    let offRoadMeters: Double
    let confidence: Double
    /// Where along `line`, in meters, the filled stretches run, and which of them are in doubt.
    var filledSpans: [ClosedRange<Double>] = []
    var uncertainSpans: [ClosedRange<Double>] = []
}

/// One second of what the phone felt, recorded through a drive.
struct RoadMotion: Sendable, Codable, Equatable {
    var timestamp: Date
    /// Degrees turned clockwise, seen from above, since recording began.
    var yawDegrees: Double
    var isStopped: Bool
    /// False while the phone itself was being moved, when its turning says nothing about the car's.
    var isSteady: Bool
}

import Foundation
import CoreLocation

/// The roads a route drives, in driving order.
struct RoadPath: Sendable, Equatable {
    struct Piece: Sendable, Equatable {
        let edge: EdgeIndex
        let start: Double
        let end: Double
    }

    let pieces: [Piece]

    init(_ pieces: [Piece], in graph: RoadGraph) {
        var kept: [Piece] = []
        for piece in pieces where piece.edge >= 0 && Int(piece.edge) < graph.edges.count {
            let start = min(1, max(0, piece.start)), end = min(1, max(0, piece.end))
            guard end - start > 1e-6 else { continue }
            if let last = kept.last, last.edge == piece.edge, start >= last.end - 1e-6 {
                kept[kept.count - 1] = Piece(edge: last.edge, start: last.start, end: end)
            } else {
                kept.append(Piece(edge: piece.edge, start: start, end: end))
            }
        }
        self.pieces = kept
    }

    /// One searched leg per plot point; a plot point in the middle of a road does not split it.
    init(legs: [SearchResult], in graph: RoadGraph) {
        self.init(legs.flatMap { leg -> [Piece] in
            leg.edgePath.indices.map { i in
                Piece(
                    edge: leg.edgePath[i],
                    start: i == 0 ? leg.startFraction : 0,
                    end: i == leg.edgePath.count - 1 ? leg.endFraction : 1
                )
            }
        }, in: graph)
    }

    init(_ match: RoadMatch, in graph: RoadGraph) {
        self.init(match.stretches.map { Piece(edge: $0.edge, start: $0.start, end: $0.end) }, in: graph)
    }
}

/// One maneuver read off the road network. It happens at `coordinate`; the lead values cover the way there.
struct RoadTurn: Sendable {
    enum Kind: String, Sendable {
        case depart, turn, bear, sharp, uturn, merge, rampOn, exit, fork, roundabout, arrive
    }

    enum Side: String, Sendable {
        case left, right, none
    }

    let along: Double
    let leadDistance: Double
    /// Free-flow driving time, nil when a road on the way has no speed.
    let leadSeconds: TimeInterval?
    let coordinate: CLLocationCoordinate2D
    let bearingIn: Double?
    let bearingOut: Double?
    let kind: Kind
    let side: Side
    let roadAfter: String?
    let display: String

    var symbol: String {
        switch kind {
        case .depart: return "location.fill"
        case .arrive: return "flag.fill"
        case .uturn: return "arrow.uturn.down"
        case .roundabout: return "arrow.triangle.2.circlepath"
        case .merge: return "arrow.merge"
        case .rampOn, .exit: return side == .left ? "arrow.up.left" : "arrow.up.right"
        case .turn, .bear, .sharp, .fork:
            switch side {
            case .left: return "arrow.turn.up.left"
            case .right: return "arrow.turn.up.right"
            case .none: return "arrow.up"
            }
        }
    }

    var navStep: NavStep {
        NavStep(instruction: display, distance: leadDistance, coordinate: coordinate, maneuverSymbol: symbol)
    }
}

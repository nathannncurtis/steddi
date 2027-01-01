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

extension Maneuver {
    var navStep: NavStep {
        NavStep(
            instruction: display, distance: leadDistance, coordinate: coordinate,
            maneuverSymbol: symbol, duration: plannedLeadSeconds,
            kind: kind, side: side, roadAfter: roadAfter, trait: trait
        )
    }
}

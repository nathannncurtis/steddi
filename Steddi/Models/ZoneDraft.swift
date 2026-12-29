import Foundation
import CoreLocation

/// The zone being made in the editor. What is on screen and what Save stores both come from here.
struct ZoneDraft {
    enum TapResult: Equatable {
        case handled
        /// The taps changed and need a new road-snapped line.
        case needsRoute([CLLocationCoordinate2D])

        static func == (lhs: TapResult, rhs: TapResult) -> Bool {
            switch (lhs, rhs) {
            case (.handled, .handled): return true
            case let (.needsRoute(a), .needsRoute(b)):
                return a.count == b.count && zip(a, b).allSatisfy {
                    $0.latitude == $1.latitude && $0.longitude == $1.longitude
                }
            default: return false
            }
        }
    }

    private static let closingTapMeters = 50.0

    private(set) var mode: ZoneEditorMode = .circlePin
    private(set) var taps: [CLLocationCoordinate2D] = []
    /// The finished shape Save stores; nil while the drawing is incomplete.
    private(set) var geometry: ZoneGeometry?
    /// Identifies the drawing a road lookup was started for, so a late answer is dropped.
    private(set) var revision = 0

    var radiusMeters: Double = 200 {
        didSet { placeCircle() }
    }

    var preview: ZoneGeometry? {
        if let geometry { return geometry }
        guard mode == .polygonDraw, taps.count >= 3 else { return nil }
        return .polygon(encodedPolyline: PolylineEncoder.encode(taps, precision: 6))
    }

    /// A downward stroke on the map would otherwise pull the sheet away and lose the drawing.
    var keepsEditorOpen: Bool { mode == .freehandDraw || !taps.isEmpty || geometry != nil }

    var canClosePolygon: Bool { mode == .polygonDraw && taps.count >= 3 && geometry == nil }

    mutating func select(_ newMode: ZoneEditorMode) {
        guard newMode != mode else { return }
        mode = newMode
        clear()
    }

    mutating func clear() {
        taps = []
        invalidate()
    }

    /// Drops the finished shape because the drawing is changing.
    mutating func invalidate() {
        geometry = nil
        revision += 1
    }

    mutating func tap(_ coordinate: CLLocationCoordinate2D) -> TapResult {
        switch mode {
        case .circlePin:
            invalidate()
            taps = [coordinate]
            placeCircle()
        case .dotToDot:
            invalidate()
            taps.append(coordinate)
            if taps.count >= 2 { return .needsRoute(taps) }
        case .polygonDraw:
            if canClosePolygon, let first = taps.first,
               RouteGeometry.haversineDistance(from: first, to: coordinate) < Self.closingTapMeters {
                closePolygon()
            } else {
                invalidate()
                taps.append(coordinate)
            }
        case .freehandDraw, .namedRoad:
            break
        }
        return .handled
    }

    mutating func closePolygon() {
        guard canClosePolygon else { return }
        revision += 1
        geometry = .polygon(encodedPolyline: PolylineEncoder.encode(taps + [taps[0]], precision: 6))
    }

    /// Takes a road lookup's answer unless the drawing has changed since it was asked for.
    mutating func accept(_ snapped: ZoneGeometry, for askedRevision: Int) -> Bool {
        guard askedRevision == revision else { return false }
        geometry = snapped
        return true
    }

    /// A time window with no days would never apply, so it cannot be saved.
    func canSave(timeWindow: TimeWindow?) -> Bool {
        geometry != nil && timeWindow?.daysOfWeek.isEmpty != true
    }

    private mutating func placeCircle() {
        guard mode == .circlePin, let center = taps.first else { return }
        geometry = .circle(center: center, radiusMeters: radiusMeters)
    }
}

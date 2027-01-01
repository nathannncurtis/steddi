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

    private struct Drawing {
        var mode: ZoneEditorMode
        var taps: [CLLocationCoordinate2D] = []
        var geometry: ZoneGeometry?
        /// Set while the road for the newest tap or stroke is being looked up.
        var awaitsRoad = false
    }

    /// A tap this close to the first corner means "close it here", not one more corner.
    static let closingTapPoints = 22.0

    private(set) var mode: ZoneEditorMode = .circlePin
    /// Stays from the last mode until something is drawn in the new one.
    private var drawing = Drawing(mode: .circlePin)
    private var history: [Drawing] = []
    private var original: ZoneGeometry?
    /// The finger's own line, until the road it follows takes its place.
    private(set) var stroke: [CLLocationCoordinate2D] = []
    private(set) var strokeFailed = false
    /// Identifies the drawing a road lookup was started for, so a late answer is dropped.
    private(set) var revision = 0

    var radiusMeters: Double = 200 {
        didSet { placeCircle() }
    }

    init() {}

    /// A saved zone, ready to change.
    init(editing geometry: ZoneGeometry) {
        original = geometry
        switch geometry {
        case .circle(let center, let radius):
            drawing = Drawing(mode: .circlePin, taps: [center], geometry: geometry)
            radiusMeters = radius
        case .corridor:
            mode = .dotToDot
            drawing = Drawing(mode: .freehandDraw, geometry: geometry)
        case .polygon(let encodedPolyline):
            mode = .polygonDraw
            var corners = PolylineEncoder.decode(encodedPolyline, precision: 6)
            if let first = corners.first, let last = corners.last, corners.count > 3,
               first.latitude == last.latitude, first.longitude == last.longitude { corners.removeLast() }
            drawing = Drawing(mode: .polygonDraw, taps: corners, geometry: geometry)
        }
    }

    var taps: [CLLocationCoordinate2D] { drawing.taps }

    /// What Save stores; nil while the drawing is incomplete.
    var geometry: ZoneGeometry? { drawing.awaitsRoad ? nil : drawing.geometry }

    /// What the map shows: also the road so far while the next stretch is looked up.
    var preview: ZoneGeometry? { drawing.geometry }

    var isEmpty: Bool { drawing.taps.isEmpty && drawing.geometry == nil }
    var canUndo: Bool { !history.isEmpty }
    var showsRadius: Bool { mode == .circlePin && drawing.mode == .circlePin && !drawing.taps.isEmpty }

    var hasChanges: Bool {
        original == nil ? !isEmpty || !stroke.isEmpty : drawing.geometry != original
    }

    /// A downward stroke on the map would otherwise pull the sheet away and lose the drawing.
    var keepsEditorOpen: Bool { mode == .freehandDraw || hasChanges }

    mutating func select(_ newMode: ZoneEditorMode) {
        mode = newMode
    }

    mutating func clear() {
        guard !isEmpty || !stroke.isEmpty else { return }
        begin(Drawing(mode: mode))
    }

    /// Takes back the last tap, line or clear. A road that was still missing then is asked for again.
    mutating func undo() -> TapResult {
        guard let earlier = history.popLast() else { return .handled }
        replace(with: earlier)
        if case .circle(_, let radius)? = earlier.geometry { radiusMeters = radius }
        return earlier.awaitsRoad ? .needsRoute(earlier.taps) : .handled
    }

    /// `metersPerPoint` is the map's scale where the tap landed.
    mutating func tap(_ coordinate: CLLocationCoordinate2D, metersPerPoint: Double = 0) -> TapResult {
        let taps = drawing.mode == mode ? drawing.taps : []
        switch mode {
        case .circlePin:
            begin(Drawing(mode: mode, taps: [coordinate]))
            placeCircle()
        case .dotToDot:
            let line = taps.isEmpty ? nil : drawing.geometry
            begin(Drawing(mode: mode, taps: taps + [coordinate], geometry: line, awaitsRoad: !taps.isEmpty))
            if !taps.isEmpty { return .needsRoute(drawing.taps) }
        case .polygonDraw:
            if taps.count >= 3, RouteGeometry.haversineDistance(from: taps[0], to: coordinate)
                < Self.closingTapPoints * metersPerPoint { return .handled }
            let corners = taps + [coordinate]
            begin(Drawing(mode: mode, taps: corners, geometry: Self.closedShape(corners)))
        case .freehandDraw, .namedRoad:
            break
        }
        return .handled
    }

    /// Starts looking for the road under a drawn line, or for a named one when nothing was drawn.
    mutating func findRoad(under stroke: [CLLocationCoordinate2D] = []) {
        begin(Drawing(mode: mode, awaitsRoad: true))
        self.stroke = stroke
    }

    /// Takes a road lookup's answer unless the drawing has changed since it was asked for.
    mutating func accept(_ snapped: ZoneGeometry, for askedRevision: Int) -> Bool {
        guard askedRevision == revision, drawing.awaitsRoad else { return false }
        drawing.geometry = snapped
        drawing.awaitsRoad = false
        stroke = []
        return true
    }

    /// A line no road was found for stays on the map, and what was there before it comes back.
    mutating func roadNotFound(for askedRevision: Int) -> Bool {
        guard askedRevision == revision else { return false }
        guard drawing.mode != .dotToDot else { return true }
        let line = stroke
        replace(with: history.popLast() ?? Drawing(mode: mode))
        stroke = line
        strokeFailed = !line.isEmpty
        return true
    }

    /// A time window with no days would never apply, so it cannot be saved.
    func canSave(timeWindow: TimeWindow?) -> Bool {
        geometry != nil && timeWindow?.daysOfWeek.isEmpty != true
    }

    private mutating func begin(_ next: Drawing) {
        // A road still being looked up was never on the map, so there is nothing to go back to.
        if !drawing.awaitsRoad || drawing.mode == .dotToDot { history.append(drawing) }
        replace(with: next)
    }

    private mutating func replace(with next: Drawing) {
        drawing = next
        stroke = []
        strokeFailed = false
        revision += 1
    }

    private mutating func placeCircle() {
        guard drawing.mode == .circlePin, let center = drawing.taps.first else { return }
        drawing.geometry = .circle(center: center, radiusMeters: radiusMeters)
    }

    private static func closedShape(_ corners: [CLLocationCoordinate2D]) -> ZoneGeometry? {
        guard corners.count >= 3 else { return nil }
        return .polygon(encodedPolyline: PolylineEncoder.encode(corners + [corners[0]], precision: 6))
    }
}

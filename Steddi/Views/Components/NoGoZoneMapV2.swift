import SwiftUI
import MapKit
import CoreLocation

/// Drawing modes for the v2 no-go zone editor. Shared by the editor view and
/// its interactive map.
enum ZoneEditorMode: CaseIterable {
    case circlePin     // Original: tap to place a circle
    case freehandDraw  // Draw freely, snap to roads
    case dotToDot      // Tap waypoints, route between them
    case polygonDraw   // Tap points to build a closed shape
    case namedRoad     // Text input for a road name + bounds
}

/// Map for the zone editor: shows saved zones and the one being made, and reports taps
/// or, in draw mode, the finished stroke.
struct NoGoZoneMapV2: UIViewRepresentable {
    /// Close enough for a fingertip to follow one street.
    nonisolated static let drawingMeters = 2000.0
    nonisolated private static let openingMeters = 5000.0
    /// A shorter touch is a slip, not a line.
    nonisolated static let shortestStrokePoints: CGFloat = 40

    let previewGeometry: ZoneGeometry?
    let savedZones: [ZoneGeometry]
    let mode: ZoneEditorMode
    let inProgressPoints: [CLLocationCoordinate2D]
    let stroke: [CLLocationCoordinate2D]
    let strokeFailed: Bool
    let startCoordinate: CLLocationCoordinate2D?
    /// A saved zone being changed; the map opens on it.
    let openingGeometry: ZoneGeometry?
    /// False once the driver has chosen a place, so a late first fix does not move the map.
    let followsFirstFix: Bool
    /// The tapped place and how many meters one point of the screen covers there.
    let onTapMap: (CLLocationCoordinate2D, Double) -> Void
    let onDrawStroke: ([CLLocationCoordinate2D]) -> Void
    @Binding var mapViewRef: MKMapView?

    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView(frame: .zero)
        mapView.overrideUserInterfaceStyle = SteddiTheme.currentThemeMode.mapInterfaceStyle
        mapView.delegate = context.coordinator
        mapView.preferredConfiguration = SteddiTheme.mapConfiguration(traffic: false)
        mapView.showsUserLocation = true
        mapView.showsCompass = false
        mapView.showsScale = false

        // The map's own double tap zooms; it must not also add a corner.
        let doubleTap = UITapGestureRecognizer()
        doubleTap.numberOfTapsRequired = 2
        doubleTap.cancelsTouchesInView = false
        doubleTap.delegate = context.coordinator
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.require(toFail: doubleTap)
        mapView.addGestureRecognizer(doubleTap)
        mapView.addGestureRecognizer(tap)

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.delegate = context.coordinator
        pan.maximumNumberOfTouches = 1
        mapView.addGestureRecognizer(pan)
        context.coordinator.drawPan = pan

        let move = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleMove(_:)))
        move.delegate = context.coordinator
        move.minimumNumberOfTouches = 2
        move.maximumNumberOfTouches = 2
        mapView.addGestureRecognizer(move)
        context.coordinator.movePan = move

        mapView.layer.addSublayer(context.coordinator.liveStroke)

        context.coordinator.mapView = mapView
        DispatchQueue.main.async { mapViewRef = mapView }
        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        context.coordinator.onTapMap = onTapMap
        context.coordinator.onDrawStroke = onDrawStroke
        context.coordinator.followsFirstFix = followsFirstFix
        if let openingGeometry { context.coordinator.open(on: openingGeometry) }
        let startsDrawing = mode == .freehandDraw && context.coordinator.mode != .freehandDraw
        context.coordinator.mode = mode
        context.coordinator.centerOnce(on: startCoordinate)
        if startsDrawing { context.coordinator.zoomInToDraw() }
        context.coordinator.drawPan?.isEnabled = (mode == .freehandDraw)
        context.coordinator.movePan?.isEnabled = (mode == .freehandDraw)
        mapView.isScrollEnabled = (mode != .freehandDraw)

        let content = Content(
            preview: previewGeometry, saved: savedZones, dots: inProgressPoints.map(Spot.init),
            stroke: stroke.map(Spot.init), strokeFailed: strokeFailed
        )
        guard content != context.coordinator.content else { return }
        context.coordinator.content = content
        context.coordinator.clearLiveStroke()
        mapView.removeOverlays(mapView.overlays)
        for zone in savedZones { addOverlay(for: zone, title: savedZoneTitle, to: mapView) }
        addGuideOverlay(to: mapView)
        if let previewGeometry { addOverlay(for: previewGeometry, title: nil, to: mapView) }
        if stroke.count >= 2 {
            let line = StrokePolyline(coordinates: stroke, count: stroke.count)
            line.isFaded = strokeFailed
            mapView.addOverlay(line, level: .aboveRoads)
        }
        mapView.removeAnnotations(mapView.annotations.filter { $0 is ZoneDot })
        mapView.addAnnotations(inProgressPoints.map(ZoneDot.init))
    }

    /// What is drawn, so that typing a name does not draw every zone again.
    struct Content: Equatable {
        let preview: ZoneGeometry?
        let saved: [ZoneGeometry]
        let dots: [Spot]
        let stroke: [Spot]
        let strokeFailed: Bool
    }

    struct Spot: Equatable {
        let latitude: Double
        let longitude: Double

        init(_ coordinate: CLLocationCoordinate2D) {
            latitude = coordinate.latitude
            longitude = coordinate.longitude
        }
    }

    /// nil until there is a usable fix; the map then keeps its own default region.
    nonisolated static func openingRegion(around coordinate: CLLocationCoordinate2D?) -> MKCoordinateRegion? {
        guard let coordinate, CLLocationCoordinate2DIsValid(coordinate),
              coordinate.latitude != 0 || coordinate.longitude != 0 else { return nil }
        return MKCoordinateRegion(
            center: coordinate, latitudinalMeters: openingMeters, longitudinalMeters: openingMeters
        )
    }

    /// The region to draw in, or nil when the map is already that close.
    nonisolated static func drawingRegion(from region: MKCoordinateRegion) -> MKCoordinateRegion? {
        let center = region.center
        let west = CLLocationCoordinate2D(
            latitude: center.latitude, longitude: center.longitude - region.span.longitudeDelta / 2
        )
        let across = RouteGeometry.haversineDistance(from: west, to: center) * 2
        guard across > drawingMeters else { return nil }
        return MKCoordinateRegion(
            center: center, latitudinalMeters: drawingMeters, longitudinalMeters: drawingMeters
        )
    }

    nonisolated static func isStroke(_ points: [CGPoint]) -> Bool {
        let length = zip(points, points.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
        return length >= shortestStrokePoints
    }

    private func addGuideOverlay(to mapView: MKMapView) {
        guard inProgressPoints.count >= 2 else { return }
        let line = GuidePolyline(coordinates: inProgressPoints, count: inProgressPoints.count)
        mapView.addOverlay(line, level: .aboveRoads)
    }

    private func addOverlay(for geometry: ZoneGeometry, title: String?, to mapView: MKMapView) {
        let shape: MKShape & MKOverlay
        switch geometry {
        case .circle(let center, let radiusMeters):
            shape = MKCircle(center: center, radius: radiusMeters)
        case .corridor(let encodedPolyline, _):
            let coords = PolylineEncoder.decode(encodedPolyline, precision: 6)
            guard coords.count >= 2 else { return }
            shape = MKPolyline(coordinates: coords, count: coords.count)
        case .polygon(let encodedPolyline):
            let coords = PolylineEncoder.decode(encodedPolyline, precision: 6)
            guard coords.count >= 3 else { return }
            shape = MKPolygon(coordinates: coords, count: coords.count)
        }
        shape.title = title
        mapView.addOverlay(shape, level: .aboveRoads)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    // MARK: - Coordinator

    final class Coordinator: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate {
        weak var mapView: MKMapView?
        weak var drawPan: UIPanGestureRecognizer?
        weak var movePan: UIPanGestureRecognizer?
        var content: Content?
        let liveStroke: CAShapeLayer = {
            let layer = CAShapeLayer()
            layer.fillColor = nil
            layer.strokeColor = zoneRed.withAlphaComponent(0.8).cgColor
            layer.lineWidth = 5
            layer.lineCap = .round
            layer.lineJoin = .round
            return layer
        }()
        var onTapMap: ((CLLocationCoordinate2D, Double) -> Void)?
        var onDrawStroke: (([CLLocationCoordinate2D]) -> Void)?
        var mode: ZoneEditorMode = .circlePin
        var followsFirstFix = true
        /// True once the map shows a place on purpose: the driver's, a zone's, or where a finger moved it.
        private var hasCentered = false

        private var strokePoints: [CGPoint] = []

        func centerOnce(on coordinate: CLLocationCoordinate2D?) {
            guard followsFirstFix, !hasCentered, let mapView,
                  let region = NoGoZoneMapV2.openingRegion(around: coordinate) else { return }
            hasCentered = true
            mapView.setRegion(
                (mode == .freehandDraw ? NoGoZoneMapV2.drawingRegion(from: region) : nil) ?? region, animated: false
            )
        }

        func open(on geometry: ZoneGeometry) {
            guard !hasCentered, let mapView else { return }
            let rect: MKMapRect
            switch geometry {
            case .circle(let center, let radiusMeters):
                rect = MKCircle(center: center, radius: radiusMeters).boundingMapRect
            case .corridor(let encodedPolyline, _), .polygon(let encodedPolyline):
                let line = PolylineEncoder.decode(encodedPolyline, precision: 6)
                rect = MKPolyline(coordinates: line, count: line.count).boundingMapRect
            }
            guard !rect.isNull else { return }
            hasCentered = true
            var region = MKCoordinateRegion(rect)
            region.span.latitudeDelta = max(region.span.latitudeDelta * 2.5, 0.01)
            region.span.longitudeDelta = max(region.span.longitudeDelta * 2.5, 0.01)
            mapView.setRegion(region, animated: false)
        }

        func zoomInToDraw() {
            guard hasCentered || !followsFirstFix, let mapView,
                  let region = NoGoZoneMapV2.drawingRegion(from: mapView.region) else { return }
            mapView.setRegion(region, animated: true)
        }

        func mapView(_ mapView: MKMapView, regionWillChangeAnimated animated: Bool) {
            let touches = mapView.subviews.first?.gestureRecognizers ?? []
            if touches.contains(where: { $0.state == .began || $0.state == .changed || $0.state == .ended }) {
                hasCentered = true
            }
        }

        func mapView(_ mapView: MKMapView, didUpdate userLocation: MKUserLocation) {
            centerOnce(on: userLocation.location?.coordinate)
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let mapView, gesture.state == .ended, mode != .freehandDraw, mode != .namedRoad else { return }
            let point = gesture.location(in: mapView)
            let coordinate = mapView.convert(point, toCoordinateFrom: mapView)
            let beside = mapView.convert(CGPoint(x: point.x + 10, y: point.y), toCoordinateFrom: mapView)
            onTapMap?(coordinate, RouteGeometry.haversineDistance(from: coordinate, to: beside) / 10)
        }

        /// Map scrolling is off while drawing, so two fingers move it here.
        @objc func handleMove(_ gesture: UIPanGestureRecognizer) {
            guard let mapView, mode == .freehandDraw, gesture.state == .changed else { return }
            let moved = gesture.translation(in: mapView)
            gesture.setTranslation(.zero, in: mapView)
            let middle = CGPoint(x: mapView.bounds.midX - moved.x, y: mapView.bounds.midY - moved.y)
            hasCentered = true
            mapView.setCenter(mapView.convert(middle, toCoordinateFrom: mapView), animated: false)
        }

        func clearLiveStroke() {
            setLiveStroke([])
        }

        private func setLiveStroke(_ points: [CGPoint]) {
            let path = UIBezierPath()
            if let first = points.first { path.move(to: first) }
            for point in points.dropFirst() { path.addLine(to: point) }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            liveStroke.path = points.isEmpty ? nil : path.cgPath
            CATransaction.commit()
        }

        @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard let mapView, mode == .freehandDraw else { return }
            let point = gesture.location(in: mapView)
            switch gesture.state {
            case .began:
                strokePoints = [point]
            case .changed:
                strokePoints.append(point)
                setLiveStroke(strokePoints)
            case .ended:
                let points = strokePoints + [point]
                strokePoints = []
                if NoGoZoneMapV2.isStroke(points) {
                    onDrawStroke?(points.map { mapView.convert($0, toCoordinateFrom: mapView) })
                } else {
                    clearLiveStroke()
                }
            case .cancelled, .failed:
                strokePoints = []
                clearLiveStroke()
            default:
                break
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            mode != .freehandDraw || (gestureRecognizer !== drawPan && other !== drawPan)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let dot = annotation as? ZoneDot else { return nil }
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: "ZoneDot")
                ?? MKAnnotationView(annotation: dot, reuseIdentifier: "ZoneDot")
            view.annotation = dot
            view.isEnabled = false
            view.displayPriority = .required
            let size = CGSize(width: 14, height: 14)
            view.image = UIGraphicsImageRenderer(size: size).image { context in
                let rect = CGRect(origin: .zero, size: size).insetBy(dx: 1, dy: 1)
                context.cgContext.setFillColor(zoneRed.cgColor)
                context.cgContext.setStrokeColor(UIColor.white.cgColor)
                context.cgContext.setLineWidth(2)
                context.cgContext.addEllipse(in: rect)
                context.cgContext.drawPath(using: .fillStroke)
            }
            return view
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            let isSaved = (overlay as? MKShape)?.title == savedZoneTitle
            let red = isSaved ? UIColor.systemGray : zoneRed
            if let circle = overlay as? MKCircle {
                let r = MKCircleRenderer(circle: circle)
                r.fillColor = red.withAlphaComponent(0.2)
                r.strokeColor = red.withAlphaComponent(0.8)
                r.lineWidth = 2
                return r
            }
            if let polygon = overlay as? MKPolygon {
                let r = MKPolygonRenderer(polygon: polygon)
                r.fillColor = red.withAlphaComponent(0.2)
                r.strokeColor = red.withAlphaComponent(0.8)
                r.lineWidth = 2
                return r
            }
            if overlay is GuidePolyline {
                let r = MKPolylineRenderer(overlay: overlay)
                r.strokeColor = red.withAlphaComponent(0.4)
                r.lineWidth = 2
                r.lineDashPattern = [4, 6]
                return r
            }
            if let stroke = overlay as? StrokePolyline {
                let r = MKPolylineRenderer(polyline: stroke)
                r.strokeColor = red.withAlphaComponent(stroke.isFaded ? 0.35 : 0.8)
                r.lineWidth = 5
                r.lineCap = .round
                return r
            }
            if let line = overlay as? MKPolyline {
                let r = MKPolylineRenderer(polyline: line)
                r.strokeColor = red.withAlphaComponent(0.4)
                r.lineWidth = 12
                r.lineCap = .round
                return r
            }
            return MKOverlayRenderer(overlay: overlay)
        }
    }
}

private let savedZoneTitle = "saved"

private let zoneRed = UIColor(red: 0.91, green: 0.30, blue: 0.24, alpha: 1)

private final class GuidePolyline: MKPolyline {}

private final class StrokePolyline: MKPolyline {
    var isFaded = false
}

private final class ZoneDot: NSObject, MKAnnotation {
    let coordinate: CLLocationCoordinate2D

    init(_ coordinate: CLLocationCoordinate2D) {
        self.coordinate = coordinate
    }
}

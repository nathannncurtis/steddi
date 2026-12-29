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
    let previewGeometry: ZoneGeometry?
    let savedZones: [ZoneGeometry]
    let mode: ZoneEditorMode
    let inProgressPoints: [CLLocationCoordinate2D]
    let startCoordinate: CLLocationCoordinate2D?
    /// False once the driver has chosen a place, so a late first fix does not move the map.
    let followsFirstFix: Bool
    let onTapMap: (CLLocationCoordinate2D) -> Void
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

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        mapView.addGestureRecognizer(tap)

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.delegate = context.coordinator
        pan.maximumNumberOfTouches = 1
        mapView.addGestureRecognizer(pan)
        context.coordinator.drawPan = pan

        context.coordinator.mapView = mapView
        DispatchQueue.main.async { mapViewRef = mapView }
        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        context.coordinator.onTapMap = onTapMap
        context.coordinator.onDrawStroke = onDrawStroke
        context.coordinator.mode = mode
        context.coordinator.drawPan?.isEnabled = (mode == .freehandDraw)
        mapView.isScrollEnabled = (mode != .freehandDraw)
        context.coordinator.followsFirstFix = followsFirstFix
        context.coordinator.centerOnce(on: startCoordinate)

        mapView.removeOverlays(mapView.overlays)
        for zone in savedZones { addOverlay(for: zone, title: savedZoneTitle, to: mapView) }
        addGuideOverlay(to: mapView)
        if let previewGeometry { addOverlay(for: previewGeometry, title: nil, to: mapView) }
    }

    /// nil until there is a usable fix; the map then keeps its own default region.
    nonisolated static func openingRegion(around coordinate: CLLocationCoordinate2D?) -> MKCoordinateRegion? {
        guard let coordinate, CLLocationCoordinate2DIsValid(coordinate),
              coordinate.latitude != 0 || coordinate.longitude != 0 else { return nil }
        return MKCoordinateRegion(center: coordinate, latitudinalMeters: 5000, longitudinalMeters: 5000)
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
        var onTapMap: ((CLLocationCoordinate2D) -> Void)?
        var onDrawStroke: (([CLLocationCoordinate2D]) -> Void)?
        var mode: ZoneEditorMode = .circlePin
        var followsFirstFix = true
        private var hasCentered = false

        private var strokePoints: [CLLocationCoordinate2D] = []

        func centerOnce(on coordinate: CLLocationCoordinate2D?) {
            guard followsFirstFix, !hasCentered, let mapView,
                  let region = NoGoZoneMapV2.openingRegion(around: coordinate) else { return }
            hasCentered = true
            mapView.setRegion(region, animated: false)
        }

        func mapView(_ mapView: MKMapView, didUpdate userLocation: MKUserLocation) {
            centerOnce(on: userLocation.location?.coordinate)
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let mapView, gesture.state == .ended, mode != .freehandDraw, mode != .namedRoad else { return }
            let point = gesture.location(in: mapView)
            onTapMap?(mapView.convert(point, toCoordinateFrom: mapView))
        }

        @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard let mapView, mode == .freehandDraw else { return }
            let point = gesture.location(in: mapView)
            let coord = mapView.convert(point, toCoordinateFrom: mapView)
            switch gesture.state {
            case .began:
                strokePoints = [coord]
            case .changed:
                strokePoints.append(coord)
            case .ended:
                strokePoints.append(coord)
                if strokePoints.count >= 2 { onDrawStroke?(strokePoints) }
                strokePoints = []
            case .cancelled, .failed:
                strokePoints = []
            default:
                break
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            mode == .freehandDraw ? false : true
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            let isSaved = (overlay as? MKShape)?.title == savedZoneTitle
            let red = isSaved ? UIColor.systemGray : UIColor(red: 0.91, green: 0.30, blue: 0.24, alpha: 1)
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

private final class GuidePolyline: MKPolyline {}

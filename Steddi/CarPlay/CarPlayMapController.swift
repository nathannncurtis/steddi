import UIKit
import MapKit
import CarPlay
import CoreLocation

/// Hosts the map in the CarPlay window. The drive itself runs on the same follower as the phone.
class CarPlayMapController: UIViewController, MKMapViewDelegate {

    /// CarPlay can connect mid-drive and start navigation before UIKit loads this view.
    private var mapView: MKMapView?
    private(set) var follower: NavMapFollower?
    private var isInNavigation = false
    private var pendingRoute: [CLLocationCoordinate2D] = []
    private var hasReceivedLocation = false
    private let panTouch = NSObject()

    var engine: @MainActor () -> NavigationEngine? = { NavigationStateManager.shared.activeEngine }
    /// The car's own day or night setting.
    lazy var carStyle: @MainActor () -> UIUserInterfaceStyle = { [weak self] in
        (self?.view.window as? CPWindow)?.templateApplicationScene?.contentStyle ?? .unspecified
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()

        let map = MKMapView(frame: view.bounds)
        map.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        map.delegate = self
        map.preferredConfiguration = SteddiTheme.mapConfiguration(traffic: true, poiFilter: .excludingAll)
        map.showsUserLocation = true
        map.showsCompass = false
        map.showsScale = false

        view.backgroundColor = .black
        view.addSubview(map)
        mapView = map

        let follower = NavMapFollower(map: map, tracesRoute: false, publishesState: false)
        follower.engine = { [weak self] in self?.engine() }
        follower.onNewFix = { [weak self] in self?.applyMapStyle() }
        self.follower = follower
        applyMapStyle()

        if isInNavigation {
            follower.start(route: pendingRoute)
        } else {
            map.setUserTrackingMode(.follow, animated: false)
        }

        NotificationCenter.default.addObserver(self, selector: #selector(accentColorChanged), name: .steddiAccentColorChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(themeModeChanged), name: .steddiThemeModeChanged, object: nil)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        applyMapStyle()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        mapView?.frame = view.bounds
    }

    @objc private func themeModeChanged() {
        applyMapStyle()
    }

    @objc private func accentColorChanged() {
        follower?.refreshColors()
    }

    // MARK: - Day and night

    /// A fixed theme wins; the Dynamic theme follows the car, and the sun only when the car does not say.
    static func mapStyle(mode: ThemeMode, carStyle: UIUserInterfaceStyle) -> UIUserInterfaceStyle {
        guard mode == .dynamic, carStyle != .unspecified else { return mode.mapInterfaceStyle }
        return carStyle
    }

    func applyMapStyle() {
        guard let mapView else { return }
        let style = Self.mapStyle(mode: SteddiTheme.currentThemeMode, carStyle: carStyle())
        guard mapView.overrideUserInterfaceStyle != style else { return }
        mapView.overrideUserInterfaceStyle = style
        follower?.refreshColors()
    }

    // MARK: - Navigation

    func startNavigation(routeCoords: [CLLocationCoordinate2D]) {
        guard !isInNavigation else { return }
        isInNavigation = true
        pendingRoute = routeCoords
        follower?.start(route: routeCoords)
    }

    func stopNavigation() {
        guard isInNavigation else { return }
        isInNavigation = false
        pendingRoute = []
        follower?.stop()
    }

    // The follower reads the engine on every frame. These two stay until CarPlaySceneDelegate stops calling them.
    func updateNavigationPose(_ pose: NavPose, headingDegrees: Double?) {}
    func syncRoute(_ coords: [CLLocationCoordinate2D]) {}

    /// Nil until the first fix.
    var currentUserCoordinate: CLLocationCoordinate2D? {
        guard let coordinate = mapView?.userLocation.location?.coordinate,
              CLLocationCoordinate2DIsValid(coordinate) else { return nil }
        return coordinate
    }

    // MARK: - Free look

    func setFreeLook(_ enabled: Bool) {
        if enabled {
            follower?.touchBegan(ObjectIdentifier(panTouch), zooms: false)
        } else {
            follower?.touchEnded(ObjectIdentifier(panTouch))
        }
    }

    func panMap(latDelta: CLLocationDegrees, lngDelta: CLLocationDegrees) {
        guard let mapView else { return }
        let center = mapView.centerCoordinate
        moveCenter(to: CLLocationCoordinate2D(
            latitude: center.latitude + latDelta,
            longitude: center.longitude + lngDelta
        ), animated: true)
    }

    /// Drag the map by a distance on screen, whichever way it is turned.
    func panMap(translation: CGPoint) {
        guard let mapView else { return }
        let middle = mapView.convert(mapView.centerCoordinate, toPointTo: mapView)
        moveCenter(to: mapView.convert(
            CGPoint(x: middle.x - translation.x, y: middle.y - translation.y),
            toCoordinateFrom: mapView
        ), animated: false)
    }

    /// Pinch the map; above 1 moves closer.
    func zoomMap(scale: CGFloat) {
        guard scale > 0 else { return }
        scaleCamera(by: 1 / Double(scale), animated: false)
    }

    func recenter() {
        guard let mapView else { return }
        if isInNavigation {
            follower?.recenter()
        } else if currentUserCoordinate != nil {
            mapView.setUserTrackingMode(.follow, animated: true)
        }
    }

    // MARK: - Zoom buttons

    func zoomIn() { zoom(by: 0.5) }
    func zoomOut() { zoom(by: 2) }

    private func zoom(by factor: Double) {
        if let follower, follower.isActive, !follower.isFreeLook {
            follower.scaleZoom(by: factor)
        } else {
            scaleCamera(by: factor, animated: true)
        }
    }

    private func scaleCamera(by factor: Double, animated: Bool) {
        guard let mapView else { return }
        let distance = min(max(mapView.camera.centerCoordinateDistance * factor, 100), 200_000)
        setCamera(center: mapView.centerCoordinate, distance: distance, animated: animated)
    }

    private func moveCenter(to center: CLLocationCoordinate2D, animated: Bool) {
        guard let mapView, CLLocationCoordinate2DIsValid(center) else { return }
        setCamera(center: center, distance: mapView.camera.centerCoordinateDistance, animated: animated)
    }

    private func setCamera(center: CLLocationCoordinate2D, distance: Double, animated: Bool) {
        guard let mapView else { return }
        mapView.setCamera(
            MKMapCamera(
                lookingAtCenter: center,
                fromDistance: distance,
                pitch: mapView.camera.pitch,
                heading: mapView.camera.heading
            ),
            animated: animated
        )
    }

    // MARK: - MKMapViewDelegate

    func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
        follower?.puckView(for: annotation)
    }

    func mapView(_ mapView: MKMapView, didAdd views: [MKAnnotationView]) {
        for view in views where view.annotation is MKUserLocation {
            view.isHidden = follower?.isActive ?? false
        }
    }

    func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
        follower?.lineRenderer(for: overlay) ?? MKOverlayRenderer(overlay: overlay)
    }

    func mapView(_ mapView: MKMapView, didUpdate userLocation: MKUserLocation) {
        guard !hasReceivedLocation, !isInNavigation else { return }
        hasReceivedLocation = true
        if let coordinate = userLocation.location?.coordinate, CLLocationCoordinate2DIsValid(coordinate) {
            let region = MKCoordinateRegion(center: coordinate, latitudinalMeters: 2000, longitudinalMeters: 2000)
            mapView.setRegion(region, animated: true)
        }
    }
}

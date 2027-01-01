import UIKit
import MapKit
import CarPlay
import CoreLocation

/// Hosts the map in the CarPlay window. The drive itself runs on the same follower as the phone.
class CarPlayMapController: UIViewController, MKMapViewDelegate {

    /// CarPlay can connect mid-drive and start navigation before UIKit loads this view.
    private var mapView: CarPlayMapView?
    private(set) var follower: NavMapFollower?
    private var isInNavigation = false
    private var pendingRoute: [CLLocationCoordinate2D] = []
    private var hasReceivedLocation = false
    private var course: Double = 0
    private let panTouch = NSObject()
    private(set) var previewLines: [MKPolyline] = []
    private(set) var openedAt: CLLocationCoordinate2D?
    private var selectedPreview = 0
    private(set) var followsInPreview = false
    private var idleLookAt: TimeInterval?
    private(set) var speedometer: CarPlaySpeedometer?
    private(set) var weather: CarPlayWeather?
    private var weatherLeading: NSLayoutConstraint?
    private(set) var compass: CarPlayCompass?

    var engine: @MainActor () -> NavigationEngine? = { NavigationStateManager.shared.activeEngine }
    /// The car's own day or night setting.
    lazy var carStyle: @MainActor () -> UIUserInterfaceStyle = { [weak self] in
        (self?.view.window as? CPWindow)?.templateApplicationScene?.contentStyle ?? .unspecified
    }

    /// True on the full car screen, false on the small dashboard map.
    var isFullScreen = false
    /// From iOS 27 the speed sits in CarPlay's arrival card instead.
    var showsSpeed = {
        if #available(iOS 27.0, *) { return false }
        return true
    }()
    var location: @MainActor () -> LocationService? = { nil }
    /// Where the phone last was, for a map that opens before its own first position.
    var lastPosition: @MainActor () -> CLLocation? = { nil }
    /// Nil on the small dashboard map, which has no song card.
    var songs: SongCardService?
    private(set) var songCard: CarPlaySongCardSlot?
    var songCardRoom = SongCardLayout.Room() {
        didSet { songCard?.layout(in: view, room: songCardRoom) }
    }

    /// False while another app fills the car's screen.
    var isOnScreen: @MainActor () -> Bool = { true }
    /// Called with true when the driver looks away from the car, false when the map follows it again.
    var onFreeLookChanged: (@MainActor (Bool) -> Void)?
    /// Every position while no drive runs.
    var onIdlePosition: (@MainActor (CLLocation) -> Void)?

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()

        let map = CarPlayMapView(frame: view.bounds)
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
        follower.isVisible = { [weak self] in self?.isOnScreen() ?? false }
        follower.onNewFix = { [weak self] in self?.applyMapStyle() }
        follower.onFollowingChanged = { [weak self] in
            guard let self else { return }
            self.onFreeLookChanged?(self.follower?.isFreeLook ?? false)
        }
        self.follower = follower
        if isFullScreen {
            if showsSpeed { addSpeedometer() }
            addWeather()
            addCompass()
            follower.onHeading = { [weak self] in self?.compass?.show(degrees: $0) }
        }
        if let songs { songCard = CarPlaySongCardSlot(songs: songs, in: view) }
        applyMapStyle()

        if isInNavigation {
            startSongs()
            follower.start(route: pendingRoute)
        } else {
            if let fix = lastPosition(), Date().timeIntervalSince(fix.timestamp) < CarPlayBrowser.maxLocationAge {
                openMap(at: fix.coordinate)
            }
            map.setUserTrackingMode(.follow, animated: false)
        }

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (controller: CarPlayMapController, _: UITraitCollection) in
            controller.applyMapStyle()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(accentColorChanged), name: .steddiAccentColorChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(themeModeChanged), name: .steddiThemeModeChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(themeUpdated), name: .steddiDynamicThemeUpdated, object: nil)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        applyMapStyle()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        mapView?.frame = view.bounds
        mapView?.directionalLayoutMargins = Self.mapMargins(isFullScreen: isFullScreen)
        placeReadouts()
        songCard?.layout(in: view, room: songCardRoom)
    }

    /// CarPlay's cards change the safe area when a drive starts, and the song card depends on it.
    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        view.setNeedsLayout()
    }

    /// The margins set the map's middle. The car's buttons are not in the safe area, so it moves left for them.
    static func mapMargins(isFullScreen: Bool) -> NSDirectionalEdgeInsets {
        guard isFullScreen else { return NSDirectionalEdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8) }
        return NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 36)
    }

    @objc private func themeModeChanged() {
        applyMapStyle()
    }

    @objc private func themeUpdated() {
        traitOverrides[ThemeRevisionTrait.self] = ThemeEngine.revision
    }

    @objc private func accentColorChanged() {
        follower?.refreshColors()
        if let mapView { mapView.view(for: mapView.userLocation)?.image = SteddiMapContainer.makePuckImage() }
    }

    private func addSpeedometer() {
        let speed = CarPlaySpeedometer(
            engine: { [weak self] in self?.engine() }, location: { [weak self] in self?.location() }
        )
        speed.isHidden = !isInNavigation
        view.addSubview(speed)
        speedometer = speed
    }

    private func addWeather() {
        let chip = CarPlayWeather()
        view.addSubview(chip)
        let leading = chip.leadingAnchor.constraint(equalTo: view.leadingAnchor)
        NSLayoutConstraint.activate([
            leading,
            chip.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
        ])
        weather = chip
        weatherLeading = leading
    }

    private func addCompass() {
        let compass = CarPlayCompass()
        view.addSubview(compass)
        self.compass = compass
    }

    /// The car's buttons stand 4 points from the edge, and the compass lines up with them.
    private func placeReadouts() {
        let bounds = view.bounds
        let safe = view.safeAreaInsets
        let column = isInNavigation ? SongCardLayout.columnEnd(in: bounds, safeArea: safe) : safe.left
        weatherLeading?.constant = column + 8
        speedometer?.frame.origin = CGPoint(
            x: column + 8, y: bounds.maxY - min(safe.bottom, 12) - 4 - CarPlaySpeedometer.size
        )
        let sidebar = SongCardLayout.hasSidebarOnRight(in: bounds, safeArea: safe) ? safe.right : 0
        // The bar with the End button covers the corner while it shows.
        let bar = safe.top > 24 ? safe.top : 0
        compass?.frame.origin = CGPoint(
            x: bounds.maxX - sidebar - Self.edge - CarPlayCompass.size, y: bar + Self.edge
        )
        mapView?.labelEnd = isFullScreen ? labelEnd(sidebar: sidebar) : nil
    }

    private static let edge: CGFloat = 4
    private static let buttonColumn: CGFloat = 40

    private func labelEnd(sidebar: CGFloat) -> CGFloat {
        let beside = view.bounds.maxX - sidebar - Self.buttonColumn
        guard let guide = (view.window as? CPWindow)?.mapButtonSafeAreaLayoutGuide.layoutFrame,
              guide.width > 0 else { return beside - 8 }
        return max(view.bounds.midX, min(beside, guide.maxX)) - 8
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
        clearPreview()
        isInNavigation = true
        idleLookAt = nil
        pendingRoute = routeCoords
        speedometer?.refresh()
        speedometer?.isHidden = false
        viewIfLoaded?.setNeedsLayout()
        compass?.forget()
        startSongs()
        follower?.start(route: routeCoords)
    }

    func stopNavigation() {
        guard isInNavigation else { return }
        isInNavigation = false
        pendingRoute = []
        speedometer?.isHidden = true
        viewIfLoaded?.setNeedsLayout()
        compass?.forget()
        songCard?.stop()
        follower?.stop()
    }

    private func startSongs() {
        songCard?.start(isOnScreen: { [weak self] in self?.isOnScreen() ?? false })
    }

    /// Nil until the first fix.
    var currentUserLocation: CLLocation? {
        guard let location = mapView?.userLocation.location,
              CLLocationCoordinate2DIsValid(location.coordinate) else { return nil }
        return location
    }

    // MARK: - Route preview

    func showPreview(routes: [[CLLocationCoordinate2D]], selected: Int) {
        guard let mapView, !isInNavigation else { return }
        // The live minutes arrive a moment later and change nothing on the map.
        guard previewLines.count != routes.count || selectedPreview != selected
            || zip(previewLines, routes).contains(where: { $0.pointCount != $1.count }) else { return }
        mapView.removeOverlays(previewLines)
        previewLines = routes.map { MKPolyline(coordinates: $0, count: $0.count) }
        selectedPreview = selected
        // The chosen line goes on last so it sits on top.
        for (index, line) in previewLines.enumerated() where index != selected {
            mapView.addOverlay(line, level: .aboveRoads)
        }
        guard previewLines.indices.contains(selected) else { return }
        mapView.addOverlay(previewLines[selected], level: .aboveRoads)

        let area = previewLines.reduce(MKMapRect.null) { $0.union($1.boundingMapRect) }
        guard !area.isNull, !followsInPreview else { return }
        let inset = view.safeAreaInsets
        mapView.setUserTrackingMode(.none, animated: false)
        mapView.setVisibleMapRect(
            area,
            edgePadding: UIEdgeInsets(
                top: inset.top + 24, left: inset.left + 24, bottom: inset.bottom + 24, right: inset.right + 24
            ),
            animated: true
        )
    }

    /// The car drives off with the routes still on screen.
    func followPreview() {
        guard !previewLines.isEmpty, !followsInPreview else { return }
        followsInPreview = true
        mapView?.setUserTrackingMode(.follow, animated: true)
    }

    func clearPreview() {
        guard !previewLines.isEmpty else { return }
        mapView?.removeOverlays(previewLines)
        previewLines = []
        followsInPreview = false
        idleLookAt = nil
        if !isInNavigation { mapView?.setUserTrackingMode(.follow, animated: true) }
    }

    private func previewRenderer(for overlay: MKOverlay) -> MKOverlayRenderer? {
        guard let line = overlay as? MKPolyline,
              let index = previewLines.firstIndex(where: { $0 === line }) else { return nil }
        let renderer = MKPolylineRenderer(polyline: line)
        renderer.strokeColor = index == selectedPreview ? SteddiTheme.accentUIColor : .systemGray
        renderer.lineWidth = index == selectedPreview ? 8 : 5
        return renderer
    }

    // MARK: - Free look

    /// With no drive the follower is off, so the last touch is remembered here.
    private func noteIdleLook(at now: TimeInterval = CACurrentMediaTime()) {
        if !isInNavigation { idleLookAt = now }
    }

    /// The map returns to the car ten seconds after the last touch, once the car is moving.
    @discardableResult
    func followAgain(speedMPS: Double, at now: TimeInterval = CACurrentMediaTime()) -> Bool {
        guard !isInNavigation, previewLines.isEmpty, let idleLookAt,
              speedMPS >= 1, now - idleLookAt >= FreeLookTimer.idleSeconds else { return false }
        recenter()
        onFreeLookChanged?(false)
        return true
    }

    func setFreeLook(_ enabled: Bool, zooms: Bool = false) {
        if enabled {
            follower?.touchBegan(ObjectIdentifier(panTouch), zooms: zooms)
        } else {
            follower?.touchEnded(ObjectIdentifier(panTouch))
        }
    }

    /// Drag the map by a distance on screen, whichever way it is turned.
    func panMap(translation: CGPoint, animated: Bool = false) {
        guard let mapView else { return }
        noteIdleLook()
        if !isInNavigation { mapView.setUserTrackingMode(.none, animated: false) }
        let middle = mapView.convert(mapView.centerCoordinate, toPointTo: mapView)
        moveCenter(to: mapView.convert(
            CGPoint(x: middle.x - translation.x, y: middle.y - translation.y),
            toCoordinateFrom: mapView
        ), animated: animated)
    }

    /// Pinch the map; above 1 moves closer.
    func zoomMap(scale: CGFloat) {
        guard scale > 0 else { return }
        scaleCamera(by: 1 / Double(scale), animated: false)
    }

    func recenter() {
        guard let mapView else { return }
        idleLookAt = nil
        if isInNavigation {
            follower?.recenter()
        } else if currentUserLocation != nil {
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
        noteIdleLook()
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
        guard annotation is MKUserLocation else { return follower?.puckView(for: annotation) }
        let identifier = "SteddiPuck"
        let view = mapView.dequeueReusableAnnotationView(withIdentifier: identifier)
            ?? MKAnnotationView(annotation: annotation, reuseIdentifier: identifier)
        view.annotation = annotation
        view.image = SteddiMapContainer.makePuckImage()
        view.canShowCallout = false
        view.isHidden = follower?.isActive ?? false
        turn(view, on: mapView)
        return view
    }

    func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) {
        guard !isInNavigation, let view = mapView.view(for: mapView.userLocation) else { return }
        turn(view, on: mapView)
    }

    /// The arrow outside a drive points the way the car last moved.
    private func turn(_ view: MKAnnotationView, on mapView: MKMapView) {
        view.transform = CGAffineTransform(rotationAngle: (course - mapView.camera.heading) * .pi / 180)
    }

    func mapView(_ mapView: MKMapView, didAdd views: [MKAnnotationView]) {
        for view in views where view.annotation is MKUserLocation {
            view.isHidden = follower?.isActive ?? false
        }
    }

    func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
        follower?.lineRenderer(for: overlay) ?? previewRenderer(for: overlay) ?? MKOverlayRenderer(overlay: overlay)
    }

    func mapView(_ mapView: MKMapView, didUpdate userLocation: MKUserLocation) {
        if let location = userLocation.location, location.course >= 0, location.speed > 1 {
            course = location.course
            if !isInNavigation, let view = mapView.view(for: userLocation) { turn(view, on: mapView) }
        }
        if let location = userLocation.location, !isInNavigation {
            onIdlePosition?(location)
            if location.speed >= 0 { followAgain(speedMPS: location.speed) }
        }
        guard !hasReceivedLocation, !isInNavigation, previewLines.isEmpty else { return }
        hasReceivedLocation = true
        if let coordinate = userLocation.location?.coordinate, CLLocationCoordinate2DIsValid(coordinate) {
            openMap(at: coordinate)
        }
    }

    private func openMap(at place: CLLocationCoordinate2D) {
        openedAt = place
        mapView?.setRegion(
            MKCoordinateRegion(center: place, latitudinalMeters: 2000, longitudinalMeters: 2000), animated: false
        )
    }
}

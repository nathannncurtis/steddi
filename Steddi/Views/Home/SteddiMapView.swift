import SwiftUI
import MapKit
import UIKit
import CoreLocation

/// Whether the Home map has been moved off the driver's position, and the way back.
@Observable
@MainActor
final class HomeMapState {
    private(set) var isAway = false
    @ObservationIgnored fileprivate var onRecenter: (@MainActor () -> Void)?

    @ObservationIgnored fileprivate var onMark: (@MainActor (CLLocationCoordinate2D?) -> Void)?

    func recenter() { onRecenter?() }

    /// Marks a spot and keeps it in view above the form that names it.
    func mark(_ coordinate: CLLocationCoordinate2D) { onMark?(coordinate) }

    /// Takes the mark away and puts the map back.
    func unmark() { onMark?(nil) }

    /// During a drive the camera is not MapKit's to follow, and the driving screen has its own recenter.
    func trackingChanged(to mode: MKUserTrackingMode, isDriving: Bool) {
        let isAway = mode == .none && !isDriving
        if self.isAway != isAway { self.isAway = isAway }
    }
}

/// The way the car last moved. Outside a drive the arrow points there, as it does in the car.
struct PuckCourse: Equatable {
    static let movingMPS = 1.0

    private(set) var degrees: Double?

    mutating func note(_ fix: CLLocation) {
        if fix.course >= 0, fix.speed > Self.movingMPS { degrees = fix.course }
    }

    /// Straight up until the car has moved.
    func turn(mapHeading: Double) -> CGFloat {
        degrees.map { CGFloat(($0 - mapHeading) * .pi / 180) } ?? 0
    }
}

/// Manages the map in a single UIKit view controller.
/// Navigation uses the same map — Steddi's custom SwiftUI overlay replaces Apple's stock UI.
struct SteddiMapView: UIViewControllerRepresentable {
    @Binding var isNavigating: Bool
    @Binding var is3DView: Bool
    let navigationRoute: MKRoute?
    var savedRoutePolyline: [CLLocationCoordinate2D]?
    var engine: NavigationEngine?
    /// Active conditions for the displayed route, rendered as map badges.
    var roadConditions: [RoadCondition] = []
    var home: HomeMapState?
    /// The panels over the map, so that Apple's label stays clear of them.
    var cover = MapCover()
    /// Where the map is when it first appears. Without it, the map flies in once there is a position.
    var opensAt: CLLocationCoordinate2D?
    let onLongPress: (CLLocationCoordinate2D) -> Void

    func makeUIViewController(context: Context) -> SteddiMapContainer {
        let vc = SteddiMapContainer()
        vc.onLongPress = onLongPress
        vc.home = home
        vc.opensAt = opensAt
        home?.onRecenter = { [weak vc] in vc?.recenter() }
        home?.onMark = { [weak vc] in vc?.mark($0) }
        vc.view.insetsLayoutMarginsFromSafeArea = false
        return vc
    }

    func updateUIViewController(_ vc: SteddiMapContainer, context: Context) {
        apply(to: vc)
    }

    func apply(to vc: SteddiMapContainer) {
        vc.navigationEngine = engine
        vc.setRoadConditions(roadConditions)
        vc.setCover(cover, isDriving: isNavigating)
        guard isNavigating else {
            vc.stopNavigation()
            return
        }
        vc.set3DView(is3DView)
        if !vc.isInNavigation { vc.startNavigation(route: routeToDraw) }
    }

    /// The engine's route is what guidance follows, and all that is left after the view is rebuilt mid-drive.
    private var routeToDraw: [CLLocationCoordinate2D] {
        if let engine, engine.isNavigating, engine.routePolylineCoordinates.count >= 2 {
            return engine.routePolylineCoordinates
        }
        if let savedRoutePolyline, savedRoutePolyline.count >= 2 { return savedRoutePolyline }
        guard let polyline = navigationRoute?.polyline else { return [] }
        return NavigationEngine.extractCoordinates(from: polyline)
    }
}

class SteddiMapContainer: UIViewController, UIGestureRecognizerDelegate {

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }

    private var mapView: MKMapView!
    var home: HomeMapState?
    var opensAt: CLLocationCoordinate2D?
    private(set) var follower: NavMapFollower?
    var isInNavigation: Bool { follower?.isActive ?? false }
    private var currentIs3D = true
    private var cover = MapCover()
    private var coversDrive = false
    private var cardSlide = MapCardSlide()
    private var puckCourse = PuckCourse()
    private var spot: MKPointAnnotation?
    private var mapBeforeSpot: (camera: MKMapCamera, follows: Bool)?

    weak var navigationEngine: NavigationEngine?

    private var roadConditionAnnotations: [UUID: RoadConditionAnnotation] = [:]
    private var pendingRoadConditions: [RoadCondition] = []

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    var onLongPress: ((CLLocationCoordinate2D) -> Void)?

    /// The car's position: an arrow with a notched tail, pointing up.
    /// The arrow, or a plain dot while nobody knows which way the car faces.
    static func makePuckImage(showsDirection: Bool = true) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 44, height: 44)).image { _ in
            let path = UIBezierPath()
            if showsDirection {
                path.move(to: CGPoint(x: 22, y: 5))
                path.addLine(to: CGPoint(x: 37, y: 38))
                path.addLine(to: CGPoint(x: 22, y: 30))
                path.addLine(to: CGPoint(x: 7, y: 38))
                path.close()
            } else {
                path.append(UIBezierPath(ovalIn: CGRect(x: 12, y: 12, width: 20, height: 20)))
            }
            path.lineJoinStyle = .round
            path.lineWidth = 3
            UIColor.white.setStroke()
            path.stroke()
            SteddiTheme.accentUIColor.setFill()
            path.fill()
        }
    }

    override var prefersHomeIndicatorAutoHidden: Bool { false }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let insets = view.safeAreaInsets
        mapView?.frame = CGRect(
            x: -insets.left,
            y: -insets.top,
            width: view.bounds.width + insets.left + insets.right,
            height: view.bounds.height + insets.top
        )
        applyMargins()
    }

    func setCover(_ cover: MapCover, isDriving: Bool) {
        guard cover != self.cover || isDriving != coversDrive else { return }
        let startsDrive = isDriving && !coversDrive
        self.cover = cover
        coversDrive = isDriving
        // Sideways the cards are beside the car.
        if !isDriving || cover.leading > 0 { cardSlide = MapCardSlide() }
        applyMargins(keepsPicture: startsDrive)
    }

    /// True when the map has moved to or from its place above the faster route card.
    func slideForCard(isHandled: Bool, metersToTurn: Double?, at now: TimeInterval) -> Bool {
        guard coversDrive, let mapView, cardSlide.update(
            wanted: cover.cardRoom(mapHeight: mapView.bounds.height), isHandled: isHandled,
            metersToTurn: metersToTurn, animates: SteddiMotion.shouldAnimate, at: now
        ) else { return false }
        applyMargins()
        return true
    }

    /// The margins move the map's middle. `keepsPicture` leaves the map where it is on screen all the same,
    /// so the driving camera glides from what the driver sees.
    private func applyMargins(keepsPicture: Bool = false) {
        guard let mapView, !mapView.bounds.isEmpty else { return }
        let insets = view.safeAreaInsets
        let margins = cover.margins(
            mapSize: mapView.bounds.size,
            overhang: UIEdgeInsets(top: insets.top, left: insets.left, bottom: 0, right: insets.right),
            isDriving: coversDrive,
            cardRoom: cardSlide.room
        )
        guard mapView.layoutMargins != margins else { return }
        guard keepsPicture, let camera = mapView.camera.copy() as? MKMapCamera else {
            mapView.layoutMargins = margins
            return
        }
        let room = mapView.bounds.inset(by: margins)
        let middle = mapView.convert(CGPoint(x: room.midX, y: room.midY), toCoordinateFrom: mapView)
        mapView.layoutMargins = margins
        guard CLLocationCoordinate2DIsValid(middle) else { return }
        camera.centerCoordinate = middle
        mapView.setCamera(camera, animated: false)
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        mapView = MKMapView(frame: view.bounds)
        mapView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        mapView.insetsLayoutMarginsFromSafeArea = false
        mapView.delegate = self

        mapView.preferredConfiguration = SteddiTheme.mapConfiguration(traffic: true, poiFilter: .excludingAll)
        applyThemeStyle()

        // Show user location with custom puck (handled in delegate)
        mapView.showsUserLocation = true
        mapView.tintColor = .systemBlue

        // Hide ornaments that clash with Steddi UI
        mapView.showsCompass = false
        mapView.showsScale = false

        // Match the bottom sheet color so there's no visible gap below the sheet
        view.backgroundColor = UIColor(SteddiTheme.surfacePrimary)

        view.addSubview(mapView)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        mapView.addGestureRecognizer(longPress)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleMapZoom(_:)))
        doubleTap.numberOfTapsRequired = 2
        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleMapZoom(_:)))
        twoFingerTap.numberOfTouchesRequired = 2
        let recognizers: [UIGestureRecognizer] = [
            UIPanGestureRecognizer(target: self, action: #selector(handleMapDrag(_:))),
            UIRotationGestureRecognizer(target: self, action: #selector(handleMapDrag(_:))),
            UIPinchGestureRecognizer(target: self, action: #selector(handleMapZoom(_:))),
            doubleTap,
            twoFingerTap
        ]
        for recognizer in recognizers {
            recognizer.delegate = self
            recognizer.cancelsTouchesInView = false
            mapView.addGestureRecognizer(recognizer)
        }

        NotificationCenter.default.addObserver(self, selector: #selector(accentColorChanged), name: .steddiAccentColorChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(themeModeChanged), name: .steddiThemeModeChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appDidEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appWillEnterForeground), name: UIApplication.willEnterForegroundNotification, object: nil)

        if let opensAt {
            mapView.setRegion(
                MKCoordinateRegion(center: opensAt, latitudinalMeters: 1500, longitudinalMeters: 1500), animated: false
            )
        }
        mapView.setUserTrackingMode(.follow, animated: false)

        let follower = NavMapFollower(map: mapView, tracesRoute: true, publishesState: true)
        follower.engine = { [weak self] in self?.navigationEngine }
        // Locking the phone with CarPlay connected backgrounds only this scene, not the app.
        follower.isVisible = { [weak self] in
            Self.isSeen(
                sceneState: self?.view.window?.windowScene?.activationState,
                isCarPlayActive: NavigationStateManager.shared.carHasMap
            )
        }
        follower.onNewFix = { [weak self] in self?.applyThemeStyle() }
        follower.movesMiddle = { [weak self] isHandled, metersToTurn, now in
            self?.slideForCard(isHandled: isHandled, metersToTurn: metersToTurn, at: now) ?? false
        }
        self.follower = follower
    }

    /// While CarPlay has the map, the phone's list of turns covers this one.
    static func isSeen(sceneState: UIScene.ActivationState?, isCarPlayActive: Bool) -> Bool {
        sceneState == .foregroundActive && !isCarPlayActive
    }

    /// Day and night can change without a theme notification, so this also runs on every fix.
    private func applyThemeStyle() {
        let style = SteddiTheme.currentThemeMode.mapInterfaceStyle
        guard mapView.overrideUserInterfaceStyle != style else { return }
        // The container needs it too: before the map is in a window it loads tiles in the inherited style.
        view.overrideUserInterfaceStyle = style
        mapView.overrideUserInterfaceStyle = style
        follower?.refreshColors()
    }

    @objc private func themeModeChanged() {
        applyThemeStyle()
    }

    @objc private func accentColorChanged() {
        mapView.view(for: mapView.userLocation)?.image = Self.makePuckImage()
        follower?.refreshColors()
    }

    @objc private func handleMapDrag(_ gesture: UIGestureRecognizer) {
        handleMapTouch(gesture, zooms: false)
    }

    @objc private func handleMapZoom(_ gesture: UIGestureRecognizer) {
        handleMapTouch(gesture, zooms: true)
    }

    private func handleMapTouch(_ gesture: UIGestureRecognizer, zooms: Bool) {
        let id = ObjectIdentifier(gesture)
        switch gesture.state {
        case .began:
            follower?.touchBegan(id, zooms: zooms)
        case .ended:
            // Tap recognizers go straight to .ended.
            if gesture is UITapGestureRecognizer { follower?.touchBegan(id, zooms: zooms) }
            follower?.touchEnded(id)
        case .cancelled, .failed:
            follower?.touchEnded(id)
        default:
            break
        }
    }

    // MARK: - Road Condition Badges

    /// Update the route-scoped condition badges shown on the map. Diffs against
    /// what's already displayed so unchanged badges aren't recreated.
    func setRoadConditions(_ conditions: [RoadCondition]) {
        guard mapView != nil else { return }
        pendingRoadConditions = conditions
        syncRoadConditionAnnotations()
    }

    /// Reconcile on-map condition annotations with `pendingRoadConditions`.
    private func syncRoadConditionAnnotations() {
        guard mapView != nil else { return }

        let desired = Dictionary(uniqueKeysWithValues: pendingRoadConditions.map { ($0.id, $0) })

        // Remove badges no longer present, or confirmed since they were drawn.
        let stale = roadConditionAnnotations.filter { desired[$0.key]?.lastConfirmedAt != $0.value.lastConfirmedAt }
        if !stale.isEmpty {
            mapView.removeAnnotations(Array(stale.values))
            for key in stale.keys { roadConditionAnnotations[key] = nil }
        }

        // Add badges not yet on the map.
        for (id, condition) in desired where roadConditionAnnotations[id] == nil {
            let annotation = RoadConditionAnnotation(condition: condition)
            roadConditionAnnotations[id] = annotation
            mapView.addAnnotation(annotation)
        }
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        let point = gesture.location(in: mapView)
        let coordinate = mapView.convert(point, toCoordinateFrom: mapView)
        onLongPress?(coordinate)
    }

    func set3DView(_ is3D: Bool) {
        currentIs3D = is3D
        follower?.set3D(is3D)
    }

    func recenter() {
        guard !isInNavigation else { return }
        mapView.setUserTrackingMode(.follow, animated: SteddiMotion.shouldAnimate)
    }

    func mark(_ coordinate: CLLocationCoordinate2D?) {
        guard mapView != nil else { return }
        if let spot { mapView.removeAnnotation(spot) }
        spot = nil
        guard let coordinate else {
            if let before = mapBeforeSpot, !isInNavigation, !coversDrive {
                if before.follows { recenter() } else {
                    mapView.setCamera(before.camera, animated: SteddiMotion.shouldAnimate)
                }
            }
            mapBeforeSpot = nil
            return
        }
        let added = MKPointAnnotation()
        added.coordinate = coordinate
        spot = added
        mapView.addAnnotation(added)

        guard let camera = mapView.camera.copy() as? MKMapCamera else { return }
        mapBeforeSpot = (mapView.camera, mapView.userTrackingMode != .none)
        let point = mapView.convert(coordinate, toPointTo: mapView)
        let wanted = CGPoint(x: point.x, y: Self.heightAboveForm(of: point.y, in: mapView.bounds.size))
        guard wanted != point else { return }
        let under = MKMapPoint(mapView.convert(wanted, toCoordinateFrom: mapView))
        let from = MKMapPoint(coordinate), middle = MKMapPoint(camera.centerCoordinate)
        camera.centerCoordinate = MKMapPoint(
            x: middle.x + from.x - under.x, y: middle.y + from.y - under.y
        ).coordinate
        mapView.setCamera(camera, animated: SteddiMotion.shouldAnimate)
    }

    /// The form takes the lower half of an upright phone, and all of one held sideways.
    static func heightAboveForm(of y: CGFloat, in size: CGSize) -> CGFloat {
        guard size.height > size.width else { return y }
        return min(max(y, size.height * 0.2), size.height * 0.4)
    }

    func startNavigation(route: [CLLocationCoordinate2D]) {
        follower?.start(route: route, is3D: currentIs3D)
    }

    func stopNavigation() {
        follower?.stop()
        turnPuck()
    }

    private func turnPuck() {
        guard let mapView, !isInNavigation, let view = mapView.view(for: mapView.userLocation) else { return }
        view.transform = CGAffineTransform(rotationAngle: puckCourse.turn(mapHeading: mapView.camera.heading))
    }

    @objc private func appDidEnterBackground() {
        follower?.isPaused = true
    }

    @objc private func appWillEnterForeground() {
        follower?.isPaused = false
    }
}

// MARK: - MKMapViewDelegate

extension SteddiMapContainer: MKMapViewDelegate {

    func mapView(_ mapView: MKMapView, didChange mode: MKUserTrackingMode, animated: Bool) {
        home?.trackingChanged(to: mode, isDriving: isInNavigation || coversDrive)
    }

    func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
        if let view = follower?.annotationView(for: annotation) { return view }

        if annotation is RoadConditionAnnotation {
            let view = mapView.dequeueReusableAnnotationView(
                withIdentifier: RoadConditionMarkerView.reuseIdentifier
            ) as? RoadConditionMarkerView
                ?? RoadConditionMarkerView(
                    annotation: annotation,
                    reuseIdentifier: RoadConditionMarkerView.reuseIdentifier
                )
            view.annotation = annotation
            return view
        }

        if annotation === spot {
            let marker = MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: nil)
            marker.markerTintColor = SteddiTheme.accentUIColor
            marker.glyphImage = UIImage(systemName: "mappin")
            marker.displayPriority = .required
            return marker
        }

        guard annotation is MKUserLocation else { return nil }

        let identifier = "SteddiPuck"
        let annotationView = mapView.dequeueReusableAnnotationView(withIdentifier: identifier)
            ?? MKAnnotationView(annotation: annotation, reuseIdentifier: identifier)
        annotationView.image = Self.makePuckImage()
        annotationView.canShowCallout = false
        annotationView.centerOffset = .zero
        annotationView.isHidden = isInNavigation
        annotationView.transform = CGAffineTransform(
            rotationAngle: puckCourse.turn(mapHeading: mapView.camera.heading)
        )
        return annotationView
    }

    func mapView(_ mapView: MKMapView, didUpdate userLocation: MKUserLocation) {
        guard let fix = userLocation.location else { return }
        puckCourse.note(fix)
        turnPuck()
    }

    func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) {
        turnPuck()
    }

    func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
        follower?.lineRenderer(for: overlay) ?? MKOverlayRenderer(overlay: overlay)
    }
}

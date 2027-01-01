import MapKit
import UIKit
import Observation

/// What the map is showing right now, for controls drawn over it.
@Observable
@MainActor
final class NavDisplayState {
    static let shared = NavDisplayState()

    /// Heading of the driving map, updated in whole degrees.
    fileprivate(set) var headingDegrees: Double?
    fileprivate(set) var isFreeLook = false

    @ObservationIgnored fileprivate var onRecenter: (@MainActor () -> Void)?

    func recenter() { onRecenter?() }
}

/// Drives one map during navigation: route line, puck, camera and free look, on one clock.
/// The phone and CarPlay each own one, so both screens behave the same.
@MainActor
final class NavMapFollower {

    static let zoomRange: ClosedRange<Double> = 0.25...32
    static let rememberedZoomRange: ClosedRange<Double> = 0.5...3
    private static let lineWidth: CGFloat = 8
    private static let traveledInterval: TimeInterval = 0.15
    /// Redrawing the line takes a moment, so it is cut where the car will be by then.
    private static let traveledLead: TimeInterval = 0.2
    private static let settledInterval: TimeInterval = 1
    private static let lineScaleInterval: TimeInterval = 0.25
    private static let lineScaleStep = 0.08

    /// The engine to follow, asked on every frame because a drive can swap it.
    var engine: @MainActor () -> NavigationEngine? = { nil }
    /// False while nobody can see this map.
    var isVisible: @MainActor () -> Bool = { true }
    var onFollowingChanged: (@MainActor () -> Void)?
    var onNewFix: (@MainActor () -> Void)?
    /// The way this map faces, in degrees.
    var onHeading: (@MainActor (Double) -> Void)?

    private(set) var isActive = false
    private(set) var routeOverlay: MKPolyline?
    private(set) var cameraWrites = 0
    var isFreeLook: Bool { freeLook.isActive }
    var zoom: Double { rig.zoom }
    var puckCoordinate: CLLocationCoordinate2D? { puck?.coordinate }

    private let map: MKMapView
    private let tracesRoute: Bool
    private let publishesState: Bool

    private var motion = NavMotionModel()
    private var rig = NavCameraRig()
    private var gate = NavCameraGate()
    private var freeLook = FreeLookTimer()
    private var zoomedInFreeLook = false

    private var puck: SteddiPuckAnnotation?
    private(set) var destinationMark: DestinationAnnotation?
    private weak var renderer: NavRouteRenderer?
    private var traceStart: TimeInterval?
    private var traceProgress: CGFloat = 1
    private var traveled: Double = 0
    private var traveledTime: TimeInterval = 0
    private var metersPerPoint: Double?
    private var lineScaleTime: TimeInterval = 0

    private var link: CADisplayLink?
    private var isIdle = false
    private var lastCameraWrite: TimeInterval = 0

    init(map: MKMapView, tracesRoute: Bool, publishesState: Bool) {
        self.map = map
        self.tracesRoute = tracesRoute
        self.publishesState = publishesState
    }

    deinit {
        link?.invalidate()
    }

    var isPaused: Bool {
        get { link?.isPaused ?? true }
        set { link?.isPaused = newValue }
    }

    // MARK: - Drive

    func start(route: [CLLocationCoordinate2D], is3D: Bool = true, at now: TimeInterval = CACurrentMediaTime()) {
        guard !isActive, route.count >= 2 else { return }
        isActive = true
        motion = NavMotionModel()
        rig = NavCameraRig()
        rig.set3D(is3D)
        freeLook.end()
        zoomedInFreeLook = false

        map.setUserTrackingMode(.none, animated: false)
        map.view(for: map.userLocation)?.isHidden = true
        motion.setRoute(route, at: now)
        if let location = map.userLocation.location, CLLocationCoordinate2DIsValid(location.coordinate) {
            motion.open(
                at: location.coordinate,
                courseDegrees: location.course,
                speedMPS: location.speed,
                now: now
            )
        }
        traceStart = tracesRoute && SteddiMotion.shouldAnimate ? now : nil
        traceProgress = traceStart == nil ? 1 : 0
        showLine(route)
        glide()
        startLink()

        if publishesState {
            NavDisplayState.shared.onRecenter = { [weak self] in self?.recenter() }
        }
    }

    func stop() {
        guard isActive else { return }
        isActive = false
        link?.invalidate()
        link = nil
        hideLine()
        if let puck { map.removeAnnotation(puck) }
        puck = nil
        markDestination(at: nil)
        map.view(for: map.userLocation)?.isHidden = false
        freeLook.end()
        if publishesState {
            NavDisplayState.shared.headingDegrees = nil
            NavDisplayState.shared.isFreeLook = false
            NavDisplayState.shared.onRecenter = nil
        }
        onFollowingChanged?()
        map.setUserTrackingMode(.follow, animated: true)
    }

    func set3D(_ is3D: Bool) {
        guard isActive, rig.is3D != is3D else { return }
        rig.set3D(is3D)
        resumeFollowing(at: CACurrentMediaTime())
    }

    // MARK: - Free look

    func touchBegan(_ id: ObjectIdentifier, zooms: Bool, at now: TimeInterval = CACurrentMediaTime()) {
        guard isActive else { return }
        let wasFollowing = !freeLook.isActive
        freeLook.touchBegan(id, at: now)
        zoomedInFreeLook = zoomedInFreeLook || zooms
        if wasFollowing { followingChanged() }
    }

    func touchEnded(_ id: ObjectIdentifier, at now: TimeInterval = CACurrentMediaTime()) {
        freeLook.touchEnded(id, at: now)
    }

    /// Back to the car with the standard framing.
    func recenter(at now: TimeInterval = CACurrentMediaTime()) {
        guard isActive else { return }
        rig.setZoom(1, in: Self.zoomRange)
        resumeFollowing(at: now)
    }

    func resumeFollowing(at now: TimeInterval) {
        zoomedInFreeLook = false
        glide()
        guard freeLook.isActive else { return }
        freeLook.end()
        followingChanged()
    }

    /// Scale the driver's zoom; above 1 shows more road.
    func scaleZoom(by factor: Double) {
        rig.setZoom(rig.zoom * factor, in: Self.zoomRange)
    }

    private func followingChanged() {
        if publishesState { NavDisplayState.shared.isFreeLook = freeLook.isActive }
        onFollowingChanged?()
    }

    private func glide() {
        gate.reset()
        guard SteddiMotion.shouldAnimate else { return }
        let camera = map.camera
        rig.glide(from: NavCameraState(
            center: camera.centerCoordinate,
            distance: camera.centerCoordinateDistance,
            pitch: Double(camera.pitch),
            heading: camera.heading
        ))
    }

    // MARK: - Frame

    func step(at now: TimeInterval, wallClock: Date = Date()) {
        guard isActive else { return }
        advanceTrace(at: now)
        guard let engine = self.engine(), engine.isNavigating else { return }

        let engineRoute = engine.routePolylineCoordinates
        if engineRoute.count >= 2, !motion.isFollowing(engineRoute) {
            motion.setRoute(engineRoute, at: now)
            traceStart = nil
            traceProgress = 1
            hideLine()
            showLine(engineRoute)
        }
        markDestination(at: engine.destinationMark)

        if let fix = NavFix(engine: engine, mapLocation: map.userLocation.location),
           motion.push(fix, at: now, wallClock: wallClock) {
            map.view(for: map.userLocation)?.isHidden = true
            onNewFix?()
        }
        guard let frame = motion.frame(at: now) else { return }

        if let distance = frame.distanceAlongRoute, now - traveledTime >= Self.traveledInterval,
           abs(distance - traveled) >= 1 {
            traveledTime = now
            traveled = distance
            renderer?.traveledDistance = distance + frame.speedMPS * Self.traveledLead
        }

        if freeLook.shouldResume(at: now, speedMPS: frame.speedMPS) {
            if zoomedInFreeLook {
                rig.setZoom(map.camera.centerCoordinateDistance / rig.standardDistance, in: Self.rememberedZoomRange)
            }
            resumeFollowing(at: now)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        movePuck(to: frame.coordinate)
        let state = rig.camera(for: frame, distanceToTurn: engine.stepDistanceRaw, at: now)
        if !freeLook.isActive, gate.shouldWrite(state) {
            map.setCamera(
                MKMapCamera(
                    lookingAtCenter: state.center,
                    fromDistance: state.distance,
                    pitch: CGFloat(state.pitch),
                    heading: state.heading
                ),
                animated: false
            )
            cameraWrites += 1
            lastCameraWrite = now
        }
        if let puck, let view = map.view(for: puck) {
            view.transform = CGAffineTransform(rotationAngle: puckAngle(for: frame))
        }
        CATransaction.commit()
        scaleLine(at: now)

        publish(heading: frame.headingDegrees)
        setIdle(!freeLook.isActive && now - lastCameraWrite > Self.settledInterval)
    }

    /// The road's direction as it looks on screen. The tilted camera slants a road that is not in the middle
    /// of the view, so the compass alone leaves the arrow crooked on it.
    private func puckAngle(for frame: NavDisplayFrame) -> CGFloat {
        let degrees = frame.roadDegrees ?? frame.headingDegrees
        let ahead = RouteGeometry.offsetCoordinate(frame.coordinate, distanceMeters: 15, bearingDegrees: degrees)
        return Self.screenAngle(
            from: map.convert(frame.coordinate, toPointTo: map), to: map.convert(ahead, toPointTo: map)
        ) ?? (degrees - map.camera.heading) * .pi / 180
    }

    /// Clockwise from straight up. Nil when the points are too close to tell.
    static func screenAngle(from start: CGPoint, to end: CGPoint) -> CGFloat? {
        let across = end.x - start.x
        let up = start.y - end.y
        guard across.isFinite, up.isFinite, hypot(across, up) > 2 else { return nil }
        return atan2(across, up)
    }

    private func publish(heading: Double) {
        onHeading?(heading)
        guard publishesState else { return }
        let state = NavDisplayState.shared
        if let shown = state.headingDegrees, RouteGeometry.angleBetween(shown, heading) < 1 { return }
        state.headingDegrees = heading
    }

    private func movePuck(to coordinate: CLLocationCoordinate2D) {
        guard let puck else {
            let created = SteddiPuckAnnotation(coordinate: coordinate)
            puck = created
            map.addAnnotation(created)
            return
        }
        if RouteGeometry.haversineDistance(from: puck.coordinate, to: coordinate) > 0.02 {
            puck.coordinate = coordinate
        }
    }

    private func markDestination(at coordinate: CLLocationCoordinate2D?) {
        let shown = destinationMark?.coordinate
        guard shown?.latitude != coordinate?.latitude || shown?.longitude != coordinate?.longitude else { return }
        if let destinationMark { map.removeAnnotation(destinationMark) }
        destinationMark = coordinate.map(DestinationAnnotation.init(coordinate:))
        if let destinationMark { map.addAnnotation(destinationMark) }
    }

    private func startLink() {
        link?.invalidate()
        isIdle = false
        let created = CADisplayLink(target: FollowerLinkProxy(self), selector: #selector(FollowerLinkProxy.tick(_:)))
        created.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        created.add(to: .main, forMode: .common)
        link = created
    }

    /// A stopped car needs only enough frames to notice the next fix.
    private func setIdle(_ idle: Bool) {
        guard idle != isIdle else { return }
        isIdle = idle
        link?.preferredFrameRateRange = idle
            ? CAFrameRateRange(minimum: 4, maximum: 10, preferred: 5)
            : CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
    }

    fileprivate func tick(_ link: CADisplayLink) {
        guard isVisible() else { return }
        step(at: link.timestamp)
    }

    // MARK: - Route line

    private func showLine(_ coords: [CLLocationCoordinate2D]) {
        let polyline = MKPolyline(coordinates: coords, count: coords.count)
        routeOverlay = polyline
        traveled = 0
        map.addOverlay(polyline, level: .aboveRoads)
    }

    private func hideLine() {
        if let routeOverlay { map.removeOverlay(routeOverlay) }
        routeOverlay = nil
        renderer = nil
    }

    private func advanceTrace(at now: TimeInterval) {
        guard let traceStart, let renderer else { return }
        let elapsed = (now - traceStart) / TransitionKit.routeDrawDuration
        if elapsed >= 1 || traveled > 5 {
            self.traceStart = nil
            traceProgress = 1
        } else {
            traceProgress = CGFloat(RouteDrawGeometry.easeOut(max(0, elapsed)))
        }
        renderer.animationProgress = traceProgress
    }

    /// Keeps the line the same width on screen while the camera moves closer and farther.
    private func scaleLine(at now: TimeInterval) {
        guard renderer != nil, abs(now - lineScaleTime) >= Self.lineScaleInterval else { return }
        lineScaleTime = now
        var middle = CGPoint(x: map.bounds.midX, y: map.bounds.midY)
        if !freeLook.isActive, let puck {
            let car = map.convert(puck.coordinate, toPointTo: map)
            if map.bounds.contains(car) { middle = car }
        }
        let measured = RouteGeometry.haversineDistance(
            from: map.convert(CGPoint(x: middle.x - 50, y: middle.y), toCoordinateFrom: map),
            to: map.convert(CGPoint(x: middle.x + 50, y: middle.y), toCoordinateFrom: map)
        ) / 100
        guard let next = Self.lineScale(shown: metersPerPoint, measured: measured) else { return }
        metersPerPoint = next
        applyLineScale()
    }

    /// The scale to draw at, or nil to keep the one shown. Small steps are not worth a redraw.
    static func lineScale(shown: Double?, measured: Double) -> Double? {
        guard measured.isFinite, measured > 0 else { return nil }
        if let shown, abs(measured / shown - 1) < lineScaleStep { return nil }
        return measured
    }

    private func applyLineScale() {
        guard let renderer, let metersPerPoint, let latitude = routeOverlay?.coordinate.latitude else { return }
        renderer.groundWidth = Self.lineWidth * CGFloat(metersPerPoint * MKMapPointsPerMeterAtLatitude(latitude))
    }

    func lineRenderer(for overlay: MKOverlay) -> MKOverlayRenderer? {
        guard let polyline = overlay as? MKPolyline, polyline === routeOverlay else { return nil }
        let created = NavRouteRenderer(polyline: polyline)
        created.strokeColor = SteddiTheme.accentUIColor
        created.casingColor = .clear
        created.lineWidth = Self.lineWidth
        created.animationProgress = traceProgress
        created.traveledDistance = traveled
        renderer = created
        applyLineScale()
        return created
    }

    /// Pick up an accent or map style change without replacing the line.
    func refreshColors() {
        if let puck { map.view(for: puck)?.image = SteddiMapContainer.makePuckImage() }
        if let destinationMark { map.view(for: destinationMark)?.image = DestinationAnnotation.image() }
        guard let renderer else { return }
        renderer.strokeColor = SteddiTheme.accentUIColor
        renderer.setNeedsDisplay()
    }

    func annotationView(for annotation: MKAnnotation) -> MKAnnotationView? {
        if annotation is DestinationAnnotation { return destinationView(for: annotation) }
        guard annotation is SteddiPuckAnnotation else { return nil }
        let identifier = "SteddiNavPuck"
        let view = map.dequeueReusableAnnotationView(withIdentifier: identifier)
            ?? MKAnnotationView(annotation: annotation, reuseIdentifier: identifier)
        view.annotation = annotation
        view.image = SteddiMapContainer.makePuckImage()
        view.canShowCallout = false
        view.centerOffset = .zero
        view.zPriority = .max
        return view
    }

    private func destinationView(for annotation: MKAnnotation) -> MKAnnotationView {
        let identifier = "SteddiDestination"
        let view = map.dequeueReusableAnnotationView(withIdentifier: identifier)
            ?? MKAnnotationView(annotation: annotation, reuseIdentifier: identifier)
        view.annotation = annotation
        let image = DestinationAnnotation.image()
        view.image = image
        view.canShowCallout = false
        view.displayPriority = .required
        // The foot of the pin stands on the place.
        view.centerOffset = CGPoint(x: 0, y: -(image?.size.height ?? 0) * 0.35)
        return view
    }
}

/// CADisplayLink retains its target; this breaks the cycle.
@MainActor
private final class FollowerLinkProxy: NSObject {
    private weak var follower: NavMapFollower?

    init(_ follower: NavMapFollower) {
        self.follower = follower
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let follower else {
            link.invalidate()
            return
        }
        follower.tick(link)
    }
}

/// Marks the place being driven to.
final class DestinationAnnotation: NSObject, MKAnnotation {
    let coordinate: CLLocationCoordinate2D

    init(coordinate: CLLocationCoordinate2D) {
        self.coordinate = coordinate
        super.init()
    }

    @MainActor
    static func image() -> UIImage? {
        UIImage(
            systemName: NavigationAttributes.arrivalSymbol,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 32, weight: .semibold)
        )?.withTintColor(SteddiTheme.accentUIColor, renderingMode: .alwaysOriginal)
    }
}

/// Backs the navigation puck. `coordinate` is observable so MapKit moves the view with it.
final class SteddiPuckAnnotation: NSObject, MKAnnotation {
    @objc dynamic var coordinate: CLLocationCoordinate2D

    init(coordinate: CLLocationCoordinate2D) {
        self.coordinate = coordinate
        super.init()
    }
}

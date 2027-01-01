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
    /// A pinch that ends in here, without moving the map away, sets the zoom instead of starting a look.
    static let adjustedZoomRange: ClosedRange<Double> = 0.5...3
    private static let adjustedCenterShare: CGFloat = 0.2
    private static let shortestPinch: TimeInterval = 0.1
    private static let lineWidth: CGFloat = 8
    private static let longestGlide: Double = 5_000
    private static let traveledInterval: TimeInterval = 0.15
    /// Redrawing the line takes a moment, so it is cut where the car will be by then.
    private static let traveledLead: TimeInterval = 0.2
    private static let settledInterval: TimeInterval = 1
    private static let lineScaleInterval: TimeInterval = 0.25
    private static let lineScaleStep = 0.08
    private static let fadeDuration: TimeInterval = 0.25

    /// The engine to follow, asked on every frame because a drive can swap it.
    var engine: @MainActor () -> NavigationEngine? = { nil }
    /// False while nobody can see this map.
    var isVisible: @MainActor () -> Bool = { true }
    /// The screen that times the frames. The default follows the phone's own, which stops when it is locked.
    var screen: @MainActor () -> UIScreen? = { nil }
    private(set) weak var timingScreen: UIScreen?
    var onFollowingChanged: (@MainActor () -> Void)?
    var onNewFix: (@MainActor () -> Void)?
    /// Asked on every frame with whether the driver moved the map by hand, the meters to the next turn
    /// and the time. True when the margins, and so the map's middle, have moved.
    var movesMiddle: (@MainActor (Bool, Double?, TimeInterval) -> Bool)?
    /// The way this map faces, in degrees.
    var onHeading: (@MainActor (Double) -> Void)?

    private(set) var isActive = false
    private(set) var routeOverlay: MKPolyline?
    private(set) var cameraWrites = 0
    var isFreeLook: Bool { freeLook.isActive }
    var zoom: Double { rig.zoom }
    var puckCoordinate: CLLocationCoordinate2D? { puck?.coordinate }

    var turnTightening = NavCameraPolicy.turnTightening

    private let map: MKMapView
    private let tracesRoute: Bool
    private let publishesState: Bool

    private var motion = NavMotionModel()
    private var rig = NavCameraRig()
    private var gate = NavCameraGate()
    private var freeLook = FreeLookTimer()
    private var lostView = NavLostView()
    private var approachView = NavApproachView()
    private var pinch: (center: CLLocationCoordinate2D, began: TimeInterval, zooms: Bool)?

    private var puck: SteddiPuckAnnotation?
    private(set) var destinationMark: DestinationAnnotation?
    private weak var renderer: NavRouteRenderer?
    private var fading: (overlay: MKPolyline, renderer: NavRouteRenderer, since: TimeInterval)?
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
        rig.turnTightening = turnTightening
        rig.set3D(is3D)
        freeLook.end()
        lostView = NavLostView()
        approachView = NavApproachView()
        pinch = nil

        map.setUserTrackingMode(.none, animated: false)
        map.view(for: map.userLocation)?.isHidden = true
        motion.setRoute(route, at: now)
        if let location = map.userLocation.location, CLLocationCoordinate2DIsValid(location.coordinate) {
            motion.open(
                at: location.coordinate,
                courseDegrees: location.course,
                speedMPS: location.speed,
                lastCourse: LocationService.lastCourse(near: location.coordinate),
                now: now
            )
        } else if engine()?.currentCoordinate == nil {
            showStart(of: route, at: now)
        }
        traceStart = tracesRoute && SteddiMotion.shouldAnimate ? now : nil
        traceProgress = traceStart == nil ? 1 : 0
        showLine(route)
        if let coordinate = engine()?.snappedCoordinate ?? engine()?.currentCoordinate { movePuck(to: coordinate) }
        if isNearby(map.userLocation.location?.coordinate ?? route[0]) { glide() } else { gate.reset() }
        startLink()

        if publishesState {
            NavDisplayState.shared.onRecenter = { [weak self] in self?.recenter() }
        }
    }

    /// Nobody knows where the car is yet, so the map waits at the start of the route, without an arrow.
    private func showStart(of route: [CLLocationCoordinate2D], at now: TimeInterval) {
        var opening = NavCameraRig()
        opening.set3D(rig.is3D)
        let heading = RouteGeometry.bearing(
            atDistance: 0, polyline: route, cumulative: RouteGeometry.cumulativeDistances(route)
        ) ?? 0
        show(opening.camera(
            for: NavDisplayFrame(coordinate: route[0], headingDegrees: heading, speedMPS: 0, distanceAlongRoute: nil),
            at: now
        ))
    }

    private func show(_ state: NavCameraState) {
        map.setCamera(
            MKMapCamera(
                lookingAtCenter: state.center, fromDistance: state.distance,
                pitch: CGFloat(state.pitch), heading: state.heading
            ),
            animated: false
        )
    }

    func stop() {
        guard isActive else { return }
        isActive = false
        link?.invalidate()
        link = nil
        endFade()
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
        freeLook.touchBegan(id, zooms: zooms, at: now)
        if wasFollowing { pinch = (map.centerCoordinate, now, false) }
        if zooms { pinch?.zooms = true }
        if wasFollowing { followingChanged() }
    }

    func touchEnded(_ id: ObjectIdentifier, at now: TimeInterval = CACurrentMediaTime()) {
        freeLook.touchEnded(id, at: now)
        guard isActive, freeLook.isActive, !freeLook.isTouched, let pinch else { return }
        self.pinch = nil
        guard pinch.zooms, now - pinch.began >= Self.shortestPinch else { return }
        let start = map.convert(pinch.center, toPointTo: map)
        let room = map.bounds.inset(by: map.layoutMargins)
        let shift = hypot(start.x - room.midX, start.y - room.midY)
        let zoom = map.camera.centerCoordinateDistance / rig.standardDistance
        guard shift <= min(map.bounds.width, map.bounds.height) * Self.adjustedCenterShare,
              Self.adjustedZoomRange.contains(zoom) else { return }
        rig.setZoom(zoom, in: Self.adjustedZoomRange)
        resumeFollowing(at: now)
    }

    /// A button that moves the map starts a look, or its wait over again.
    func pressed(at now: TimeInterval = CACurrentMediaTime()) {
        guard isActive else { return }
        let wasFollowing = !freeLook.isActive
        freeLook.pressed(at: now)
        pinch = nil
        if wasFollowing { followingChanged() }
    }

    /// Back to the car with the standard framing.
    func recenter(at now: TimeInterval = CACurrentMediaTime()) {
        guard isActive else { return }
        rig.setZoom(1, in: Self.zoomRange)
        resumeFollowing(at: now)
    }

    func resumeFollowing(at now: TimeInterval, byItself: Bool = false) {
        pinch = nil
        glide()
        guard freeLook.isActive else { return }
        freeLook.end(returnedAt: byItself ? now : nil)
        followingChanged()
    }

    /// Scale the driver's zoom; above 1 shows more road.
    func scaleZoom(by factor: Double) {
        lostView.dismiss()
        approachView.dismiss()
        rig.setZoom(rig.zoom * factor, in: Self.zoomRange)
    }

    private func followingChanged() {
        if freeLook.isActive {
            lostView.dismiss()
            approachView.dismiss()
        }
        if publishesState { NavDisplayState.shared.isFreeLook = freeLook.isActive }
        onFollowingChanged?()
    }

    /// A new map starts with a whole continent in view, and flying in from there takes the eyes off the road.
    private func isNearby(_ car: CLLocationCoordinate2D) -> Bool {
        map.camera.centerCoordinateDistance < Self.longestGlide
            && RouteGeometry.haversineDistance(from: map.camera.centerCoordinate, to: car) < Self.longestGlide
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
            rig.routeChanged()
            traceStart = nil
            traceProgress = 1
            fadeLine(at: now)
            showLine(engineRoute)
        }
        markDestination(at: engine.destinationMark)
        advanceFade(at: now)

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

        if freeLook.shouldResume(at: now, speedMPS: frame.speedMPS, isNearTurn: isNearTurn(engine, frame)) {
            resumeFollowing(at: now, byItself: true)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if movesMiddle?(freeLook.isActive, metersToTurn(engine, frame), now) == true { gate.reset() }
        movePuck(to: frame.coordinate)
        lostView.update(isLost: engine.isOffRoute, car: frame.coordinate, route: engineRoute, at: now)
        approachView.update(
            isOnRoute: frame.distanceAlongRoute != nil, speedMPS: frame.speedMPS,
            car: frame.coordinate, route: engineRoute, at: now
        )
        let state = rig.camera(
            for: frame, turns: turnView(engine, frame), showing: lostView.target ?? approachView.target,
            aspect: map.bounds.height > 0 ? map.bounds.width / map.bounds.height : 1,
            widest: lostView.target == nil ? NavApproachView.widest : nil, at: now
        )
        if !freeLook.isActive, gate.shouldWrite(state) {
            show(state)
            cameraWrites += 1
            lastCameraWrite = now
        }
        if let puck, let view = map.view(for: puck) {
            view.transform = CGAffineTransform(rotationAngle: puckAngle(for: frame))
            let opacity = Self.puckOpacity(engine.signal)
            if view.alpha != opacity { view.alpha = opacity }
        }
        CATransaction.commit()
        scaleLine(at: now)

        publish(heading: freeLook.isActive ? map.camera.heading : frame.headingDegrees)
        setIdle(!freeLook.isActive && now - lastCameraWrite > Self.settledInterval)
    }

    /// A step that only says to continue is nothing to look at up close.
    private func turnView(_ engine: NavigationEngine, _ frame: NavDisplayFrame) -> NavTurnView {
        guard engine.guidanceState == .onRoute, let along = frame.distanceAlongRoute else { return NavTurnView() }
        let turns = engine.upcomingManeuvers.lazy.filter { $0.kind != .continueOn }.map(\.along).prefix(2)
        return NavTurnView(along: along, turns: Array(turns))
    }

    private func nextTurn(_ engine: NavigationEngine, _ frame: NavDisplayFrame) -> Maneuver? {
        guard engine.guidanceState == .onRoute, let along = frame.distanceAlongRoute else { return nil }
        return engine.upcomingManeuvers.first { $0.kind != .continueOn && $0.along > along }
    }

    private func metersToTurn(_ engine: NavigationEngine, _ frame: NavDisplayFrame) -> Double? {
        guard let along = frame.distanceAlongRoute else { return nil }
        return nextTurn(engine, frame).map { $0.along - along }
    }

    /// From where the voice makes its near call.
    private func isNearTurn(_ engine: NavigationEngine, _ frame: NavDisplayFrame) -> Bool {
        guard freeLook.isActive, let along = frame.distanceAlongRoute, let turn = nextTurn(engine, frame)
        else { return false }
        return turn.along - along <= GuidanceAnnouncer.thresholds(
            speed: frame.speedMPS, kind: turn.kind, leadDistance: turn.leadDistance
        ).near
    }

    /// Half as strong while nobody knows where the car really is.
    static func puckOpacity(_ signal: GPSSignal) -> CGFloat { signal == .lost ? 0.5 : 1 }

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

    /// A drive can begin before this map has a window, and so before its screen is known.
    func screenChanged() {
        guard isActive, let now = screen(), now !== timingScreen else { return }
        let wasPaused = isPaused
        startLink()
        isPaused = wasPaused
    }

    private func startLink() {
        link?.invalidate()
        isIdle = false
        let proxy = FollowerLinkProxy(self)
        let tick = #selector(FollowerLinkProxy.tick(_:))
        timingScreen = screen()
        let created = timingScreen?.displayLink(withTarget: proxy, selector: tick)
            ?? CADisplayLink(target: proxy, selector: tick)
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

    /// The old line goes as the new one comes, so the change is seen.
    private func fadeLine(at now: TimeInterval) {
        endFade()
        guard let routeOverlay, let renderer, SteddiMotion.shouldAnimate else { return hideLine() }
        fading = (routeOverlay, renderer, now)
        self.routeOverlay = nil
        self.renderer = nil
    }

    private func advanceFade(at now: TimeInterval) {
        guard let fading else { return }
        let progress = (now - fading.since) / Self.fadeDuration
        guard progress < 1 else { return endFade() }
        fading.renderer.alpha = CGFloat(1 - max(0, progress))
        renderer?.alpha = CGFloat(max(0, progress))
    }

    private func endFade() {
        guard let fading else { return }
        map.removeOverlay(fading.overlay)
        self.fading = nil
        renderer?.alpha = 1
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
        guard renderer != nil else { return }
        if rig.isGliding, !freeLook.isActive, let distance = rig.easedDistance {
            let final = NavCameraPolicy.metersPerPoint(
                distance: distance, pitch: rig.is3D ? NavCameraPolicy.tiltedPitch : 0, viewHeight: map.bounds.height
            )
            if let next = Self.lineScale(shown: metersPerPoint, measured: final) {
                metersPerPoint = next
                applyLineScale()
            }
            return
        }
        guard abs(now - lineScaleTime) >= Self.lineScaleInterval else { return }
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
        created.strokeColor = RouteLook.line(onDarkMap: map.isDark)
        created.lineWidth = Self.lineWidth
        created.animationProgress = traceProgress
        created.traveledDistance = traveled
        if fading != nil { created.alpha = 0 }
        renderer = created
        applyLineScale()
        return created
    }

    /// Pick up an accent or map style change without replacing the line.
    func refreshColors() {
        if let puck { map.view(for: puck)?.image = SteddiMapContainer.makePuckImage() }
        if let destinationMark { map.view(for: destinationMark)?.image = DestinationAnnotation.image() }
        guard let renderer else { return }
        renderer.strokeColor = RouteLook.line(onDarkMap: map.isDark)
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

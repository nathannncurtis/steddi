import Testing
import SwiftUI
import MapKit
@testable import Steddi

@MainActor
@Suite("NavMapFollower")
struct NavMapFollowerTests {

    private let epoch = Date(timeIntervalSince1970: 1_750_000_000)

    private func north(_ from: Double, _ to: Double, east: Double = 0) -> [CLLocationCoordinate2D] {
        stride(from: from, through: to, by: 100).map { TestGrid.at(east, $0) }
    }

    private func steps(_ route: [CLLocationCoordinate2D]) -> [NavStep] {
        [
            NavStep(instruction: "", distance: 1000, coordinate: route[0], maneuverSymbol: "arrow.up"),
            NavStep(instruction: "", distance: 0, coordinate: route[route.count - 1], maneuverSymbol: "flag.fill")
        ]
    }

    private func start(_ engine: NavigationEngine, on route: [CLLocationCoordinate2D]) {
        engine.startNavigation(polyline: route, steps: steps(route))
    }

    private func feed(_ engine: NavigationEngine, _ point: CLLocationCoordinate2D, speed: Double, t: TimeInterval) {
        engine.updateLocation(CLLocation(
            coordinate: point, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 0, courseAccuracy: 5, speed: speed, speedAccuracy: 1,
            timestamp: epoch.addingTimeInterval(t)
        ))
    }

    private func makeFollower(for engine: NavigationEngine) -> (NavMapFollower, MKMapView) {
        let map = MKMapView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let follower = NavMapFollower(map: map, tracesRoute: true, publishesState: false)
        follower.engine = { engine }
        return (follower, map)
    }

    private func step(_ follower: NavMapFollower, _ t: TimeInterval) {
        follower.step(at: t, wallClock: epoch.addingTimeInterval(t))
    }

    private func expectLine(_ follower: NavMapFollower, matches engine: NavigationEngine) {
        let drawn = follower.routeOverlay.map { NavigationEngine.extractCoordinates(from: $0) } ?? []
        let expected = engine.routePolylineCoordinates
        #expect(drawn.count == expected.count)
        for (a, b) in zip(drawn, expected) { #expect(TestGrid.meters(a, b) < 0.1) }
    }

    @Test("The drawn line is the engine's line after start, splice and reroute")
    func lineFollowsEngine() {
        let engine = NavigationEngine()
        start(engine, on: north(0, 2000))
        let (follower, map) = makeFollower(for: engine)
        follower.start(route: engine.routePolylineCoordinates, at: 0)
        defer { follower.stop(); engine.stopNavigation() }
        step(follower, 0)
        expectLine(follower, matches: engine)

        start(engine, on: [TestGrid.at(60, 500), TestGrid.at(60, 700)] + north(800, 2000))
        step(follower, 1)
        expectLine(follower, matches: engine)

        engine.stopNavigation()
        step(follower, 1.5)
        start(engine, on: [TestGrid.at(60, 500), TestGrid.at(400, 500), TestGrid.at(400, 2000)])
        step(follower, 2)
        expectLine(follower, matches: engine)
        #expect(map.overlays.count == 1)
    }

    @Test("A reroute with the same ends and vertex count still replaces the line")
    func sameEndsDifferentRoad() {
        let engine = NavigationEngine()
        start(engine, on: [TestGrid.at(0, 0), TestGrid.at(0, 500), TestGrid.at(500, 500)])
        let (follower, _) = makeFollower(for: engine)
        follower.start(route: engine.routePolylineCoordinates, at: 0)
        defer { follower.stop(); engine.stopNavigation() }
        start(engine, on: [TestGrid.at(0, 0), TestGrid.at(500, 0), TestGrid.at(500, 500)])
        step(follower, 1)
        expectLine(follower, matches: engine)
    }

    @Test("The pin stands on the map near the place and leaves with the drive")
    func destinationPin() {
        let engine = NavigationEngine()
        start(engine, on: north(0, 300))
        engine.marksDestination = true
        let (follower, map) = makeFollower(for: engine)
        follower.start(route: engine.routePolylineCoordinates, at: 0)
        defer { engine.stopNavigation() }
        step(follower, 0)
        step(follower, 0.1)
        #expect(map.annotations.filter { $0 is DestinationAnnotation }.count == 1)
        engine.marksDestination = false
        step(follower, 0.2)
        #expect(follower.destinationMark == nil)
        engine.marksDestination = true
        step(follower, 0.3)
        follower.stop()
        #expect(!map.annotations.contains { $0 is DestinationAnnotation })
    }

    @Test("Two kilometers of driving never takes the line down")
    func lineSurvivesProgress() throws {
        let engine = NavigationEngine()
        start(engine, on: north(0, 4000))
        let (follower, map) = makeFollower(for: engine)
        follower.start(route: engine.routePolylineCoordinates, at: 0)
        defer { follower.stop(); engine.stopNavigation() }
        let overlay = try #require(follower.routeOverlay)
        let renderer = try #require(follower.lineRenderer(for: overlay) as? NavRouteRenderer)
        for second in 0..<65 {
            let t = Double(second)
            feed(engine, TestGrid.at(0, 31 * t), speed: 31, t: t)
            step(follower, t)
            step(follower, t + 0.5)
            #expect(map.overlays.count == 1)
            #expect(map.overlays.first === overlay)
            if second > 1 { #expect(abs(renderer.traveledDistance - 31 * (t + 0.5)) < 20) }
        }
    }

    @Test("A recovery before the next fix keeps the camera at the car")
    func recoveryKeepsCamera() {
        let engine = NavigationEngine()
        start(engine, on: north(0, 9000))
        let (follower, map) = makeFollower(for: engine)
        follower.start(route: engine.routePolylineCoordinates, at: 0)
        defer { follower.stop(); engine.stopNavigation() }
        let car = TestGrid.at(0, 4000)
        feed(engine, car, speed: 0, t: 0)
        for index in 0..<60 { step(follower, Double(index) / 30) }

        start(engine, on: [car, TestGrid.at(9000, 4000)])
        step(follower, 2.1)
        #expect(TestGrid.meters(map.camera.centerCoordinate, car) < 200)
        if let puck = follower.puckCoordinate { #expect(TestGrid.meters(puck, car) < 5) }
    }

    @Test("Off the route with no course reported, the puck still tracks the car")
    func puckTracksDetour() throws {
        let engine = NavigationEngine()
        start(engine, on: [TestGrid.at(0, 0), TestGrid.at(0, 300), TestGrid.at(1000, 300)])
        let (follower, map) = makeFollower(for: engine)
        follower.start(route: engine.routePolylineCoordinates, at: 0)
        defer { follower.stop(); engine.stopNavigation() }
        for index in 0..<900 {
            let t = Double(index) / 30
            if index % 30 == 0 { feed(engine, TestGrid.at(0, 15 * t), speed: 15, t: t) }
            step(follower, t)
            if t > 23 {
                let puck = try #require(follower.puckCoordinate)
                #expect(TestGrid.meters(puck, TestGrid.at(0, 15 * t)) < 5)
            }
        }
        #expect(TestGrid.meters(map.camera.centerCoordinate, TestGrid.at(0, 450)) < 200)
    }

    @Test("At a red light the camera is left alone")
    func stationaryCameraWrites() {
        let engine = NavigationEngine()
        start(engine, on: north(0, 9000))
        let (follower, _) = makeFollower(for: engine)
        follower.start(route: engine.routePolylineCoordinates, at: 0)
        defer { follower.stop(); engine.stopNavigation() }
        var writesWhenSettled = 0
        for index in 0..<450 {
            let t = Double(index) / 30
            if index % 30 == 0 { feed(engine, TestGrid.at(index % 60 == 0 ? 2 : -2, 1000), speed: 0, t: t) }
            step(follower, t)
            if index == 300 { writesWhenSettled = follower.cameraWrites }
        }
        #expect(writesWhenSettled > 0)
        #expect(follower.cameraWrites - writesWhenSettled <= 3)
    }

    @Test("Free look ends by itself while driving, and when the view is switched")
    func freeLookEnds() {
        let engine = NavigationEngine()
        start(engine, on: north(0, 4000))
        let (follower, _) = makeFollower(for: engine)
        follower.start(route: engine.routePolylineCoordinates, at: 0)
        defer { follower.stop(); engine.stopNavigation() }
        let finger = NSObject()
        for second in 0..<15 {
            let t = Double(second)
            feed(engine, TestGrid.at(0, 20 * t), speed: 20, t: t)
            step(follower, t)
            if second == 1 { follower.touchBegan(ObjectIdentifier(finger), zooms: false, at: t) }
            if second == 2 { follower.touchEnded(ObjectIdentifier(finger), at: t) }
            if second == 11 { #expect(follower.isFreeLook) }
        }
        #expect(!follower.isFreeLook)

        follower.touchBegan(ObjectIdentifier(finger), zooms: false, at: 15)
        follower.set3D(false)
        #expect(!follower.isFreeLook)
    }

    private func pinch(
        to factor: Double, center offset: Double = 0, _ check: (NavMapFollower, MKMapView) -> Void
    ) {
        let engine = NavigationEngine()
        start(engine, on: north(0, 4000))
        let (follower, map) = makeFollower(for: engine)
        follower.start(route: engine.routePolylineCoordinates, at: 0)
        defer { follower.stop(); engine.stopNavigation() }
        for second in 0..<3 {
            feed(engine, TestGrid.at(0, 10 * Double(second)), speed: 10, t: Double(second))
            step(follower, Double(second))
        }
        let finger = NSObject()
        follower.touchBegan(ObjectIdentifier(finger), zooms: true, at: 2.1)
        map.setCamera(MKMapCamera(
            lookingAtCenter: RouteGeometry.offsetCoordinate(
                map.centerCoordinate, distanceMeters: offset, bearingDegrees: 90
            ),
            fromDistance: map.camera.centerCoordinateDistance * factor, pitch: map.camera.pitch, heading: map.camera.heading
        ), animated: false)
        follower.touchEnded(ObjectIdentifier(finger), at: 2.8)
        check(follower, map)
    }

    @Test("A small pinch sets the zoom and the map keeps following")
    func smallPinch() {
        pinch(to: 1.5) { follower, _ in
            #expect(!follower.isFreeLook)
            #expect(abs(follower.zoom - 1.5) < 0.15)
        }
    }

    @Test("A big pinch, or one that moves the map away, is a look and leaves the zoom alone")
    func bigPinch() {
        pinch(to: 6) { follower, _ in #expect(follower.isFreeLook && follower.zoom == 1) }
        pinch(to: 1.5, center: 2_000) { follower, _ in #expect(follower.isFreeLook && follower.zoom == 1) }
    }

    @Test("After arrival the map's own location carries the puck")
    func followsAfterArrival() throws {
        let engine = NavigationEngine()
        start(engine, on: north(0, 500))
        defer { engine.stopNavigation() }
        for second in 0...24 { feed(engine, TestGrid.at(0, 20 * Double(second)), speed: 20, t: Double(second)) }
        #expect(engine.hasArrived)

        let lot = TestGrid.at(40, 510)
        let location = CLLocation(
            coordinate: lot, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 90, courseAccuracy: 5, speed: 3, speedAccuracy: 1, timestamp: epoch.addingTimeInterval(30)
        )
        let fix = try #require(NavFix(engine: engine, mapLocation: location))
        #expect(fix.pose == nil)
        #expect(TestGrid.meters(fix.coordinate, lot) < 0.1)
    }

    @Test("A rebuilt phone view picks up the running drive")
    func rebuiltViewAdoptsDrive() throws {
        let engine = NavigationEngine()
        start(engine, on: north(0, 2000))
        defer { engine.stopNavigation() }
        let container = SteddiMapContainer()
        container.loadViewIfNeeded()
        SteddiMapView(
            isNavigating: .constant(true), is3DView: .constant(true),
            navigationRoute: nil, savedRoutePolyline: nil, engine: engine,
            onLongPress: { _ in }
        ).apply(to: container)
        defer { container.stopNavigation() }
        #expect(container.isInNavigation)
        let follower = try #require(container.follower)
        expectLine(follower, matches: engine)
    }
}

@MainActor
@Suite("CarPlay map")
struct CarPlayMapControllerTests {

    private func makeController() -> CarPlayMapController {
        let controller = CarPlayMapController()
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 800, height: 480)
        controller.view.layoutIfNeeded()
        return controller
    }

    private func mapView(in controller: CarPlayMapController) throws -> MKMapView {
        try #require(controller.view.subviews.compactMap { $0 as? MKMapView }.first)
    }

    @Test("Connecting mid-drive, before the view loads, still draws the route")
    func startBeforeLoad() throws {
        let controller = CarPlayMapController()
        controller.engine = { nil }
        controller.startNavigation(routeCoords: [TestGrid.at(0, 0), TestGrid.at(0, 500)])
        controller.loadViewIfNeeded()
        defer { controller.stopNavigation() }
        let map = try mapView(in: controller)
        #expect(map.overlays.count == 1)
    }

    @Test("Outside a drive the car is still the arrow, not Apple's dot")
    func arrowOutsideDrive() throws {
        let controller = makeController()
        let map = try mapView(in: controller)
        let view = try #require(controller.mapView(map, viewFor: map.userLocation))
        #expect(!(view is MKUserLocationView))
        #expect(view.image != nil)
        #expect(!view.isHidden)
    }

    @Test("Dragging moves the map, and recentering follows the car again")
    func dragAndRecenter() throws {
        let controller = makeController()
        controller.engine = { nil }
        controller.startNavigation(routeCoords: [TestGrid.at(0, 0), TestGrid.at(0, 500)])
        defer { controller.stopNavigation() }
        let map = try mapView(in: controller)
        map.setCamera(
            MKMapCamera(lookingAtCenter: TestGrid.at(0, 0), fromDistance: 1000, pitch: 0, heading: 0),
            animated: false
        )
        let before = map.camera.centerCoordinate
        controller.setFreeLook(true)
        controller.panMap(translation: CGPoint(x: 0, y: 100))
        #expect(map.camera.centerCoordinate.latitude > before.latitude)
        #expect(controller.follower?.isFreeLook == true)
        controller.setFreeLook(false)
        controller.recenter()
        #expect(controller.follower?.isFreeLook == false)
    }

    @Test("Pinching keeps the place between the fingers there")
    func pinchAroundFingers() throws {
        let controller = makeController()
        controller.engine = { nil }
        controller.startNavigation(routeCoords: [TestGrid.at(0, 0), TestGrid.at(0, 500)])
        defer { controller.stopNavigation() }
        controller.setFreeLook(true, zooms: true)
        let map = try mapView(in: controller)
        map.setCamera(
            MKMapCamera(lookingAtCenter: TestGrid.at(0, 0), fromDistance: 2_000, pitch: 0, heading: 0),
            animated: false
        )
        let fingers = CGPoint(x: 700, y: 100)
        let place = map.convert(fingers, toCoordinateFrom: map)
        controller.zoomMap(scale: 2, around: fingers)
        let after = map.convert(place, toPointTo: map)
        #expect(hypot(after.x - fingers.x, after.y - fingers.y) < 10)
        #expect(abs(map.camera.centerCoordinateDistance - 1_000) < 20)
    }

    @Test("A flick slides to a stop within a third of the screen; a held arrow moves steadily")
    func mapSlides() {
        func travel(_ slide: CarPlayMapSlide, seconds: Double) -> (distance: CGFloat, hasStopped: Bool) {
            var slide = slide
            var distance: CGFloat = 0
            for _ in 0..<Int(seconds * 60) {
                guard let move = slide.move(after: 1 / 60) else { return (distance, true) }
                distance += move.x
            }
            return (distance, false)
        }
        let size = CGSize(width: 800, height: 480)
        let flick = travel(.flick(CGPoint(x: 5_000, y: 0), in: size), seconds: 3)
        #expect(flick.hasStopped && flick.distance > 200 && flick.distance < 800 / 3)
        let gentle = travel(.flick(CGPoint(x: 100, y: 0), in: size), seconds: 3)
        #expect(gentle.hasStopped && gentle.distance < 33)
        let held = travel(.held(CGPoint(x: 320, y: 0)), seconds: 2)
        #expect(!held.hasStopped && abs(held.distance - 640) < 1)
    }

    @Test("Before the car has moved it is a dot without a direction, then the arrow")
    func dotUntilMoving() throws {
        let controller = makeController()
        let map = try mapView(in: controller)
        let view = try #require(controller.mapView(map, viewFor: map.userLocation))
        #expect(view.image?.pngData() == SteddiMapContainer.makePuckImage(showsDirection: false).pngData())
        #expect(view.transform == .identity)
    }

    @Test("The car says when the time knows nothing of traffic")
    func trafficNote() throws {
        func controller(lacksTraffic: Bool) -> CarPlayMapController {
            let made = CarPlayMapController()
            made.isFullScreen = true
            made.lacksLiveTraffic = { lacksTraffic }
            made.loadViewIfNeeded()
            return made
        }
        let hidden = try #require(controller(lacksTraffic: false).trafficNote).isHidden
        let shown = try #require(controller(lacksTraffic: true).trafficNote).isHidden
        #expect(hidden && !shown)
        #expect(makeController().trafficNote == nil)
    }

    @Test("With no route running, the map follows again ten seconds after the last touch, once the car moves")
    func followsAgainWithoutRoute() {
        let controller = makeController()
        var returned = 0
        controller.onFreeLookChanged = { if !$0 { returned += 1 } }
        let now = CACurrentMediaTime()
        #expect(!controller.followAgain(speedMPS: 15, at: now + 60))
        controller.panMap(translation: CGPoint(x: 0, y: 100))
        #expect(!controller.followAgain(speedMPS: 15, at: now + 5))
        #expect(!controller.followAgain(speedMPS: 0, at: now + 60))
        #expect(controller.followAgain(speedMPS: 15, at: now + 60))
        #expect(!controller.followAgain(speedMPS: 15, at: now + 90))
        #expect(returned == 1)
    }

    @Test("Zoom buttons keep following the car")
    func zoomButtons() {
        let controller = makeController()
        controller.engine = { nil }
        controller.startNavigation(routeCoords: [TestGrid.at(0, 0), TestGrid.at(0, 500)])
        defer { controller.stopNavigation() }
        controller.zoomOut()
        #expect(controller.follower?.zoom == 2)
        #expect(controller.follower?.isFreeLook == false)
        controller.noteLook()
        controller.zoomOut()
        #expect(controller.follower?.zoom == 2 && controller.follower?.isFreeLook == true)
        controller.endLook()
        #expect(controller.follower?.zoom == 2 && controller.follower?.isFreeLook == false)
        controller.recenter()
        #expect(controller.follower?.zoom == 1)
    }

    @Test("With no drive running the car's map opens where the phone last was, if that is recent")
    func opensAtLastPosition() {
        let place = TestGrid.at(0, 0)
        func opened(secondsAgo: TimeInterval) -> Double {
            let controller = CarPlayMapController()
            controller.engine = { nil }
            controller.lastPosition = {
                CLLocation(
                    coordinate: place, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                    timestamp: Date().addingTimeInterval(-secondsAgo)
                )
            }
            controller.loadViewIfNeeded()
            return controller.openedAt.map { TestGrid.meters($0, place) } ?? .infinity
        }
        #expect(opened(secondsAgo: 10) < 1)
        #expect(opened(secondsAgo: 300) == .infinity)
    }

    @Test("The live minutes do not move the route card's map, and driving off makes it follow the car")
    func previewKeepsStill() throws {
        let controller = makeController()
        controller.engine = { nil }
        let routes = [[TestGrid.at(0, 0), TestGrid.at(0, 500)], [TestGrid.at(0, 0), TestGrid.at(500, 500)]]
        controller.showPreview(routes: routes, selected: 0)
        let first = try #require(controller.previewLines.first)
        controller.showPreview(routes: routes, selected: 0)
        #expect(controller.previewLines.first === first)
        #expect(!controller.followsInPreview)
        controller.followPreview()
        #expect(controller.followsInPreview)
        controller.clearPreview()
        #expect(!controller.followsInPreview)
    }

    @Test("Before iOS 27 the car's map shows the speed, only during a drive, and the small dashboard map never does")
    func speedometer() throws {
        #expect(makeController().speedometer == nil)
        #expect(makeController().weather == nil)
        let controller = CarPlayMapController()
        controller.engine = { nil }
        controller.isFullScreen = true
        controller.showsSpeed = true
        controller.loadViewIfNeeded()
        let speedometer = try #require(controller.speedometer)
        #expect(speedometer.isHidden)
        #expect(controller.weather?.isHidden == false)
        controller.startNavigation(routeCoords: [TestGrid.at(0, 0), TestGrid.at(0, 500)])
        #expect(!speedometer.isHidden)
        controller.view.frame = CGRect(x: 0, y: 0, width: 800, height: 480)
        controller.view.layoutIfNeeded()
        #expect(speedometer.frame.width >= 60 && speedometer.frame.width < 100)
        #expect(controller.view.bounds.contains(speedometer.frame))
        controller.stopNavigation()
        #expect(speedometer.isHidden)
    }

    @Test("The car's map runs on the car's screen, also when the drive began before the map had one")
    func carScreen() throws {
        let screens = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }
        let screen = try #require(screens.first)
        var current: UIScreen?
        let controller = CarPlayMapController()
        controller.engine = { nil }
        controller.screen = { current }
        controller.loadViewIfNeeded()
        controller.startNavigation(routeCoords: [TestGrid.at(0, 0), TestGrid.at(0, 500)])
        defer { controller.stopNavigation() }
        let follower = try #require(controller.follower)
        #expect(follower.timingScreen == nil && !follower.isPaused)
        current = screen
        controller.viewDidLayoutSubviews()
        #expect(follower.timingScreen === screen && !follower.isPaused)
        current = nil
        controller.viewDidLayoutSubviews()
        #expect(follower.timingScreen === screen)
    }

    @Test("The arrow is there as soon as a map joins a running drive, before the first frame")
    func arrowAtOnce() {
        let engine = NavigationEngine()
        let route = [TestGrid.at(0, 0), TestGrid.at(0, 500), TestGrid.at(0, 1_000)]
        engine.startNavigation(polyline: route, steps: [
            NavStep(instruction: "", distance: 1_000, coordinate: route[0], maneuverSymbol: "arrow.up"),
            NavStep(instruction: "", distance: 0, coordinate: route[2], maneuverSymbol: "flag.fill")
        ])
        defer { engine.stopNavigation() }
        engine.updateLocation(CLLocation(
            coordinate: TestGrid.at(0, 200), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 0, courseAccuracy: 5, speed: 10, speedAccuracy: 1, timestamp: Date()
        ))
        let controller = CarPlayMapController()
        controller.engine = { engine }
        controller.loadViewIfNeeded()
        controller.startNavigation(routeCoords: route)
        defer { controller.stopNavigation() }
        #expect(controller.follower?.puckCoordinate != nil)
    }

    @Test("The compass shows in the top right corner during a drive, once the direction is known")
    func compass() throws {
        #expect(makeController().compass == nil)
        let controller = CarPlayMapController()
        controller.engine = { nil }
        controller.isFullScreen = true
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 800, height: 300)
        let compass = try #require(controller.compass)
        #expect(compass.isHidden)
        controller.startNavigation(routeCoords: [TestGrid.at(0, 0), TestGrid.at(0, 500)])
        controller.view.layoutIfNeeded()
        #expect(compass.isHidden)
        #expect(compass.frame == CGRect(x: 760, y: 4, width: 36, height: 36))
        controller.follower?.onHeading?(268)
        #expect(!compass.isHidden)
        #expect(compass.text == "W")
        controller.follower?.onHeading?(2)
        #expect(compass.text == "N")

        controller.stopNavigation()
        controller.startNavigation(routeCoords: [TestGrid.at(0, 0), TestGrid.at(0, 500)])
        defer { controller.stopNavigation() }
        #expect(compass.isHidden)
        controller.follower?.onHeading?(2)
        #expect(!compass.isHidden)
        #expect(compass.text == "N")
    }

    @Test("Apple's label sits at the bottom right, clear of the car's buttons, and is never hidden")
    func labelPlace() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 775, height: 291)
        defer { window.isHidden = true }
        let controller = CarPlayMapController()
        controller.engine = { nil }
        controller.isFullScreen = true
        window.rootViewController = controller
        window.isHidden = false
        controller.view.layoutIfNeeded()
        let map = try #require(controller.view.subviews.compactMap { $0 as? CarPlayMapView }.first)
        map.layoutIfNeeded()
        let names = map.subviews.map { "\(type(of: $0)) \($0.frame)" }.joined(separator: ", ")
        #expect(!map.labelParts.isEmpty, "\(names)")
        for part in map.labelParts {
            #expect(part.frame.minX > 500 && part.frame.maxX <= 735, "\(names)")
            #expect(part.frame.minY > 200 && part.frame.maxY <= 291, "\(names)")
            #expect(!part.isHidden && part.alpha > 0)
        }
    }

    @Test("The Dynamic theme follows the car's day and night setting")
    func mapStyle() {
        #expect(CarPlayMapController.mapStyle(mode: .dynamic, carStyle: .light) == .light)
        #expect(CarPlayMapController.mapStyle(mode: .dynamic, carStyle: .dark) == .dark)
        #expect(CarPlayMapController.mapStyle(mode: .dark, carStyle: .light) == .dark)
        #expect(CarPlayMapController.mapStyle(mode: .light, carStyle: .dark) == .light)
    }
}

@MainActor
@Suite("Phone map")
struct PhoneMapTests {
    @Test("The phone map draws only while someone can see it")
    func seen() {
        let inFront: Bool = SteddiMapContainer.isSeen(sceneState: .foregroundActive, isCarPlayActive: false)
        let underTurnList: Bool = SteddiMapContainer.isSeen(sceneState: .foregroundActive, isCarPlayActive: true)
        let inBackground: Bool = SteddiMapContainer.isSeen(sceneState: .background, isCarPlayActive: false)
        let withoutScene: Bool = SteddiMapContainer.isSeen(sceneState: nil, isCarPlayActive: false)
        #expect(inFront)
        #expect(!underTurnList)
        #expect(!inBackground)
        #expect(!withoutScene)
    }

    @Test("The way back shows once the map is moved on Home, and never during a drive")
    func away() {
        let home = HomeMapState()
        #expect(!home.isAway)
        home.trackingChanged(to: .none, isDriving: false)
        #expect(home.isAway)
        home.trackingChanged(to: .follow, isDriving: false)
        #expect(!home.isAway)
        home.trackingChanged(to: .none, isDriving: true)
        #expect(!home.isAway)
    }

    @Test("The Home map reports being moved to its controls")
    func delegateReports() throws {
        let container = SteddiMapContainer()
        let home = HomeMapState()
        container.home = home
        container.loadViewIfNeeded()
        let map = try #require(container.view.subviews.compactMap { $0 as? MKMapView }.first)
        container.mapView(map, didChange: .none, animated: false)
        #expect(home.isAway)
        container.mapView(map, didChange: .follow, animated: false)
        #expect(!home.isAway)
    }
}

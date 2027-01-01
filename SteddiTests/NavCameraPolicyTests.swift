import Testing
import Foundation
import MapKit
@testable import Steddi

@Suite("NavCameraPolicy")
struct NavCameraPolicyTests {

    private let mph = 0.44704

    private func frame(north: Double, speed: Double) -> NavDisplayFrame {
        NavDisplayFrame(
            coordinate: TestGrid.at(0, north), headingDegrees: 0, speedMPS: speed, distanceAlongRoute: north
        )
    }

    @Test("Faster driving shows more road", arguments: [(0.0, 450.0), (25, 450), (70, 1400), (90, 1400)])
    func distanceBySpeed(speed: Double, expected: Double) {
        #expect(abs(NavCameraPolicy.cruising(speedMPS: speed * mph) - expected) < 5)
    }

    private func distance(speed: Double, toTurn: Double) -> Double {
        NavCameraPolicy.distance(
            speedMPS: speed, cruiseMPS: speed,
            nearness: NavCameraPolicy.nearness(speedMPS: speed, distanceToTurn: toTurn)
        )
    }

    @Test("A point far off is shown by moving the camera out, and a near one changes nothing")
    func showsPoint() {
        func distance(_ ahead: Double, _ aside: Double) -> Double {
            NavCameraPolicy.distance(showing: (ahead: ahead, aside: aside), pitch: 45, aspect: 0.5, within: 450...15_000)
        }
        #expect(distance(50, 0) == 450)
        #expect(distance(0, 800) > 2_000)
        #expect(distance(-800, 0) > 2_000)
        #expect(distance(0, 1_600) > distance(0, 800))
        #expect(distance(0, 50_000) == 15_000)
    }

    @Test("Ten seconds off the route the nearest part of it comes into view, until the driver moves the map")
    func lostView() throws {
        let route = [TestGrid.at(0, 0), TestGrid.at(0, 5_000)]
        let car = TestGrid.at(400, 1_000)
        var view = NavLostView()
        view.update(isLost: true, car: car, route: route, at: 0)
        view.update(isLost: true, car: car, route: route, at: 9)
        #expect(view.target == nil)
        view.update(isLost: true, car: car, route: route, at: 10)
        let target = try #require(view.target)
        #expect(RouteGeometry.haversineDistance(from: target, to: TestGrid.at(0, 1_000)) < 5)
        view.dismiss()
        view.update(isLost: true, car: car, route: route, at: 20)
        #expect(view.target == nil)
        view.update(isLost: false, car: car, route: route, at: 21)
        view.update(isLost: true, car: car, route: route, at: 22)
        view.update(isLost: true, car: car, route: route, at: 33)
        #expect(view.target != nil)
    }

    @Test("In a parking lot the view opens to the route beside it, and closes 2 seconds after the car reaches it")
    func approach() {
        let route = [TestGrid.at(0, 0), TestGrid.at(0, 5_000)]
        func look(east: Double, speed: Double = 3) -> NavApproachView {
            var view = NavApproachView()
            view.update(isOnRoute: false, speedMPS: speed, car: TestGrid.at(east, 500), route: route, at: 0)
            return view
        }
        #expect(look(east: 200).target == nil)
        #expect(look(east: 80, speed: 12).target == nil)
        var view = look(east: 80)
        #expect(view.target.map { TestGrid.meters($0, TestGrid.at(0, 500)) < 2 } == true)
        view.update(isOnRoute: true, speedMPS: 3, car: TestGrid.at(0, 500), route: route, at: 5)
        view.update(isOnRoute: true, speedMPS: 3, car: TestGrid.at(0, 505), route: route, at: 6.9)
        #expect(view.target != nil)
        view.update(isOnRoute: true, speedMPS: 3, car: TestGrid.at(0, 510), route: route, at: 7)
        #expect(view.target == nil)
        view.update(isOnRoute: false, speedMPS: 3, car: TestGrid.at(80, 510), route: route, at: 9)
        #expect(view.target == nil)
    }

    @Test("The view opens for the route no more than 3.5 times")
    func approachIsBounded() {
        var rig = NavCameraRig()
        let state = rig.camera(
            for: frame(north: 0, speed: 2), showing: TestGrid.at(5_000, 0), aspect: 0.5,
            widest: NavApproachView.widest, at: 0
        )
        #expect(abs(state.distance / rig.standardDistance - 3.5) < 0.01)
    }

    @Test("From the first moment of the flight back, the line has the width it will land with")
    func lineWidthDuringGlide() {
        #expect(abs(NavCameraPolicy.metersPerPoint(distance: 1_000, pitch: 0, viewHeight: 800) - 0.67) < 0.01)
        var rig = NavCameraRig()
        let close = rig.camera(for: frame(north: 0, speed: 10), at: 0).distance
        rig.glide(from: NavCameraState(center: TestGrid.at(0, 9_000), distance: 20_000, pitch: 0, heading: 0))
        let first = rig.camera(for: frame(north: 0, speed: 10), at: 1)
        #expect(first.distance > 10_000)
        #expect(rig.isGliding && abs((rig.easedDistance ?? 0) - close) < 1)
        _ = rig.camera(for: frame(north: 0, speed: 10), at: 2)
        #expect(!rig.isGliding)
    }

    @Test("Small speed changes never make the zoom hunt")
    func noOscillation() {
        for speed in stride(from: 5.0, through: 90, by: 1) {
            let slow = distance(speed: speed * mph, toTurn: 180)
            let fast = distance(speed: (speed + 0.5) * mph, toTurn: 180)
            #expect(abs(fast - slow) < 15)
        }
    }

    @Test("The view closes in on an approaching turn")
    func tightensBeforeTurn() {
        let far = distance(speed: 25, toTurn: 500)
        let approaching = distance(speed: 25, toTurn: 300)
        let near = distance(speed: 25, toTurn: 80)
        #expect(far == NavCameraPolicy.cruising(speedMPS: 25))
        #expect(approaching < far)
        #expect(near < approaching)
        #expect(near >= NavCameraPolicy.closeDistance)
    }

    @Test("At 65 mph the view is close 8 seconds before the split, and stays close until past it")
    func freewaySplit() {
        #expect(NavCameraPolicy.nearness(speedMPS: 29, distanceToTurn: 29 * 18.1) == 0)
        #expect(NavCameraPolicy.nearness(speedMPS: 29, distanceToTurn: 29 * 7.9) == 1)
        #expect(NavCameraPolicy.nearness(speedMPS: 12, distanceToTurn: 251) == 0)

        var hold = NavTurnHold()
        _ = hold.nearness(NavTurnView(along: 990, turns: [1_000, 5_000]), speedMPS: 29, at: 0)
        let steering = hold.nearness(NavTurnView(along: 1_045, turns: [5_000]), speedMPS: 29, at: 2)
        let released = hold.nearness(NavTurnView(along: 1_062, turns: [5_000]), speedMPS: 29, at: 3)
        let opening = hold.nearness(NavTurnView(along: 1_105, turns: [5_000]), speedMPS: 29, at: 4.5)
        let open = hold.nearness(NavTurnView(along: 1_160, turns: [5_000]), speedMPS: 29, at: 6.1)
        #expect(steering == 1 && released == 1)
        #expect(opening > 0.4 && opening < 0.6)
        #expect(open == 0)
    }

    @Test("Two turns close together are one close look, and leaving the route opens the view at once")
    func turnPair() {
        var hold = NavTurnHold()
        _ = hold.nearness(NavTurnView(along: 990, turns: [1_000, 1_290]), speedMPS: 15, at: 0)
        _ = hold.nearness(NavTurnView(along: 1_005, turns: [1_000, 1_290]), speedMPS: 15, at: 1)
        let between = hold.nearness(NavTurnView(along: 1_080, turns: [1_290]), speedMPS: 15, at: 6)
        let offRoute = hold.nearness(NavTurnView(), speedMPS: 15, at: 7)
        #expect(between == 1)
        #expect(offRoute == 0)
    }

    @Test("The car's short screen closes in further")
    func carScreen() {
        let phone = NavCameraPolicy.distance(speedMPS: 29, cruiseMPS: 29, nearness: 1)
        let car = NavCameraPolicy.distance(
            speedMPS: 29, cruiseMPS: 29, nearness: 1, tightening: NavCameraPolicy.carTurnTightening
        )
        #expect(car < phone * 0.7 && car >= NavCameraPolicy.closeDistance)
    }

    @Test("A red light leaves the zoom alone; twenty slow seconds or a turn closes in")
    func redLight() {
        var cruise = NavCruiseSpeed()
        cruise.update(speedMPS: 20, at: 0)
        cruise.update(speedMPS: 0, at: 5)
        cruise.update(speedMPS: 0, at: 24)
        #expect(cruise.metersPerSecond == 20)
        cruise.update(speedMPS: 0, at: 26)
        #expect(cruise.metersPerSecond == 0)
        cruise.update(speedMPS: 20, at: 30)
        cruise.reset(to: 8)
        cruise.update(speedMPS: 8, at: 31)
        #expect(cruise.metersPerSecond == 8)
    }

    @Test("The car sits in the lower third, inside the view", arguments: [0.0, 45.0])
    func carInLowerThird(pitch: Double) {
        for distance in stride(from: 450.0, through: 2800, by: 50) {
            let lookAhead = NavCameraPolicy.lookAhead(distance: distance, pitch: pitch)
            let height = NavCameraPolicy.carHeightInView(distance: distance, pitch: pitch, lookAhead: lookAhead)
            #expect(height > 2.0 / 3)
            #expect(height < 0.85)
        }
    }

    @Test("MapKit draws the car below the middle and on screen", arguments: [
        (CGSize(width: 390, height: 844), true), (CGSize(width: 390, height: 844), false),
        (CGSize(width: 844, height: 390), true), (CGSize(width: 800, height: 480), true)
    ])
    @MainActor
    func framingInMapKit(size: CGSize, is3D: Bool) {
        let map = MKMapView(frame: CGRect(origin: .zero, size: size))
        var rig = NavCameraRig()
        rig.set3D(is3D)
        let state = rig.camera(for: frame(north: 0, speed: 20), at: 0)
        map.setCamera(MKMapCamera(
            lookingAtCenter: state.center, fromDistance: state.distance,
            pitch: CGFloat(state.pitch), heading: state.heading
        ), animated: false)
        let point = map.convert(TestGrid.at(0, 0), toPointTo: map)
        #expect(point.y / size.height > 0.55)
        #expect(point.y / size.height < 0.9)
        #expect(abs(point.x / size.width - 0.5) < 0.05)
    }

    @Test("Recentering at 70 mph lands on the moving car")
    func glideLandsOnCar() {
        var rig = NavCameraRig()
        rig.glide(from: NavCameraState(center: TestGrid.at(200, 0), distance: 900, pitch: 0, heading: 90))
        var previous: CLLocationCoordinate2D?
        for index in 0..<60 {
            let now = Double(index) / 30
            let state = rig.camera(for: frame(north: 31 * now, speed: 31), at: now)
            if index == 0 { #expect(TestGrid.meters(state.center, TestGrid.at(200, 0)) < 1) }
            if now > 0.75, let previous { #expect(TestGrid.meters(state.center, previous) < 3) }
            previous = state.center
        }
    }

    @Test("Zoom eases to a new speed instead of jumping")
    func zoomEases() {
        var rig = NavCameraRig()
        let start = rig.camera(for: frame(north: 0, speed: 10), at: 0).distance
        let next = rig.camera(for: frame(north: 0, speed: 31.3), at: 1.0 / 30).distance
        let later = rig.camera(for: frame(north: 0, speed: 31.3), at: 5).distance
        #expect(next / start < 1.1)
        #expect(abs(later - 1400) < 20)
    }

    @Test("A still camera is written once")
    func gateDropsRepeats() {
        var gate = NavCameraGate()
        let state = NavCameraState(center: TestGrid.at(0, 0), distance: 600, pitch: 45, heading: 10)
        let writesFirst = gate.shouldWrite(state)
        let writesRepeat = gate.shouldWrite(state)
        var moved = state
        moved.center = TestGrid.at(0, 1)
        let writesMoved = gate.shouldWrite(moved)
        #expect(writesFirst)
        #expect(!writesRepeat)
        #expect(writesMoved)
    }

    private let finger = NSObject()

    /// When the map comes back after a touch from 0 to `held`, asked ten times a second.
    private func wait(
        _ timer: inout FreeLookTimer, held: TimeInterval, speed: Double, isNearTurn: Bool = false, from start: TimeInterval = 0
    ) -> TimeInterval? {
        timer.touchBegan(ObjectIdentifier(finger), at: start)
        timer.touchEnded(ObjectIdentifier(finger), at: start + held)
        for tenth in 0...300 {
            let now = start + held + Double(tenth) / 10
            if timer.shouldResume(at: now, speedMPS: speed, isNearTurn: isNearTurn) { return now - start - held }
        }
        return nil
    }

    @Test("Free look waits for lifted fingers and ten quiet seconds, or three close to a turn or after a brush")
    func freeLookTimer() throws {
        var held = FreeLookTimer()
        held.touchBegan(ObjectIdentifier(finger), at: 0)
        let whileTouched = held.shouldResume(at: 60, speedMPS: 15)
        #expect(!whileTouched)

        var look = FreeLookTimer()
        let fullWait = wait(&look, held: 1, speed: 15)
        let full = try #require(fullWait)
        #expect(abs(full - 10) < 0.2)
        var turn = FreeLookTimer()
        let nearWait = wait(&turn, held: 1, speed: 15, isNearTurn: true)
        let near = try #require(nearWait)
        #expect(abs(near - 3) < 0.2)
        var brush = FreeLookTimer()
        let briefWait = wait(&brush, held: 0.3, speed: 15)
        let brief = try #require(briefWait)
        #expect(abs(brief - 3) < 0.2)
    }

    @Test("Touching again right after the map came back gives the full ten seconds")
    func secondLook() throws {
        var timer = FreeLookTimer()
        _ = wait(&timer, held: 1, speed: 15, isNearTurn: true)
        timer.end(returnedAt: 4)
        let againWait = wait(&timer, held: 1, speed: 15, isNearTurn: true, from: 7)
        let again = try #require(againWait)
        #expect(abs(again - 10) < 0.2)
    }

    @Test("One car length forward at a light is not driving, 100 feet is")
    func creeping() {
        var timer = FreeLookTimer()
        timer.touchBegan(ObjectIdentifier(finger), at: 0)
        timer.touchEnded(ObjectIdentifier(finger), at: 1)
        var resumed = false
        for tenth in 0..<300 { resumed = timer.shouldResume(at: 1 + Double(tenth) / 10, speedMPS: 0) || resumed }
        for tenth in 0..<15 { resumed = timer.shouldResume(at: 31 + Double(tenth) / 10, speedMPS: 3.5) || resumed }
        #expect(!resumed)
        for tenth in 0..<200 { resumed = timer.shouldResume(at: 32.5 + Double(tenth) / 10, speedMPS: 2) || resumed }
        #expect(resumed)
    }
}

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
        #expect(abs(NavCameraPolicy.distance(speedMPS: speed * mph, distanceToTurn: nil) - expected) < 5)
    }

    @Test("Small speed changes never make the zoom hunt")
    func noOscillation() {
        for speed in stride(from: 5.0, through: 90, by: 1) {
            let slow = NavCameraPolicy.distance(speedMPS: speed * mph, distanceToTurn: 180)
            let fast = NavCameraPolicy.distance(speedMPS: (speed + 0.5) * mph, distanceToTurn: 180)
            #expect(fast >= slow)
            #expect(fast - slow < 15)
        }
    }

    @Test("The view closes in on an approaching turn")
    func tightensBeforeTurn() {
        let far = NavCameraPolicy.distance(speedMPS: 25, distanceToTurn: 400)
        let approaching = NavCameraPolicy.distance(speedMPS: 25, distanceToTurn: 180)
        let near = NavCameraPolicy.distance(speedMPS: 25, distanceToTurn: 80)
        #expect(far == NavCameraPolicy.distance(speedMPS: 25, distanceToTurn: nil))
        #expect(approaching < far)
        #expect(near < approaching)
        #expect(near >= NavCameraPolicy.closeDistance)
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
        let state = rig.camera(for: frame(north: 0, speed: 20), distanceToTurn: nil, at: 0)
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
            let state = rig.camera(for: frame(north: 31 * now, speed: 31), distanceToTurn: nil, at: now)
            if index == 0 { #expect(TestGrid.meters(state.center, TestGrid.at(200, 0)) < 1) }
            if now > 0.75, let previous { #expect(TestGrid.meters(state.center, previous) < 3) }
            previous = state.center
        }
    }

    @Test("Zoom eases to a new speed instead of jumping")
    func zoomEases() {
        var rig = NavCameraRig()
        let start = rig.camera(for: frame(north: 0, speed: 10), distanceToTurn: nil, at: 0).distance
        let next = rig.camera(for: frame(north: 0, speed: 31.3), distanceToTurn: nil, at: 1.0 / 30).distance
        let later = rig.camera(for: frame(north: 0, speed: 31.3), distanceToTurn: nil, at: 5).distance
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

    @Test("Free look waits for lifted fingers, ten quiet seconds and a moving car")
    func freeLookTimer() {
        let finger = NSObject()
        let id = ObjectIdentifier(finger)
        var timer = FreeLookTimer()
        timer.touchBegan(id, at: 0)
        #expect(!timer.shouldResume(at: 60, speedMPS: 15))
        timer.touchEnded(id, at: 60)
        #expect(!timer.shouldResume(at: 69, speedMPS: 15))
        #expect(!timer.shouldResume(at: 80, speedMPS: 0))
        #expect(timer.shouldResume(at: 80, speedMPS: 15))
    }
}

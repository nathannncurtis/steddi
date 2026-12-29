import Foundation
import CoreLocation

struct NavCameraState {
    var center: CLLocationCoordinate2D
    var distance: Double
    var pitch: Double
    var heading: Double
}

/// Framing rules shared by the phone and CarPlay driving cameras.
enum NavCameraPolicy {

    static let closeDistance: Double = 450
    static let farDistance: Double = 1400
    private static let closeSpeedMPS: Double = 11.2
    private static let farSpeedMPS: Double = 31.3
    private static let turnApproachStart: Double = 250
    private static let turnApproachEnd: Double = 100
    private static let turnTightening: Double = 0.6

    static let tiltedPitch: Double = 45
    /// A flat view covers less road than a tilted one from the same distance.
    static let flatDistanceFactor: Double = 2
    /// How far below center the car sits, as a share of half the view height.
    static let carDrop: Double = 0.45
    /// MapKit does not publish its field of view; 30 degrees matches its camera altitudes.
    static let verticalFieldOfView: Double = 30

    /// Camera distance for the tilted view. Continuous in both inputs, so no speed makes it hunt.
    static func distance(speedMPS: Double, distanceToTurn: Double?) -> Double {
        let bySpeed = closeDistance + (farDistance - closeDistance)
            * unit((speedMPS - closeSpeedMPS) / (farSpeedMPS - closeSpeedMPS))
        guard let distanceToTurn, distanceToTurn > 0 else { return bySpeed }
        let nearness = unit((turnApproachStart - distanceToTurn) / (turnApproachStart - turnApproachEnd))
        let tight = max(closeDistance, bySpeed * turnTightening)
        return bySpeed + (tight - bySpeed) * nearness
    }

    /// Meters from the car to the camera's center that put the car `carDrop` below the middle.
    static func lookAhead(distance: Double, pitch: Double) -> Double {
        let tilt = radians(pitch)
        let drop = atan(carDrop * tan(radians(verticalFieldOfView / 2)))
        return distance * (sin(tilt) - cos(tilt) * tan(tilt - drop))
    }

    /// Where the car lands vertically, 0 at the top of the view and 1 at the bottom.
    static func carHeightInView(distance: Double, pitch: Double, lookAhead: Double) -> Double {
        let tilt = radians(pitch)
        let below = tilt - atan((distance * sin(tilt) - lookAhead) / (distance * cos(tilt)))
        return 0.5 + 0.5 * tan(below) / tan(radians(verticalFieldOfView / 2))
    }

    static func blend(from: NavCameraState, to: NavCameraState, progress: Double) -> NavCameraState {
        let t = unit(progress)
        let eased = t * t * t * (t * (t * 6 - 15) + 10)
        return NavCameraState(
            center: RouteGeometry.interpolate(from: from.center, to: to.center, t: eased),
            distance: exp(log(max(1, from.distance)) * (1 - eased) + log(max(1, to.distance)) * eased),
            pitch: from.pitch + (to.pitch - from.pitch) * eased,
            heading: RouteGeometry.smoothBearing(current: from.heading, target: to.heading, factor: eased)
        )
    }

    private static func unit(_ value: Double) -> Double { min(1, max(0, value)) }
    private static func radians(_ degrees: Double) -> Double { degrees * .pi / 180 }
}

/// Turns display frames into camera states: zoom easing, the driver's own zoom, and glides
/// back to the car that land on it while it is moving.
struct NavCameraRig {

    static let glideDuration: TimeInterval = 0.8
    private static let zoomTimeConstant: TimeInterval = 0.7

    private(set) var is3D = true
    /// Driver's zoom relative to the standard framing; 2 is twice as far out.
    private(set) var zoom: Double = 1
    /// Distance the policy asks for before the driver's zoom.
    private(set) var standardDistance: Double = NavCameraPolicy.closeDistance

    private var easedDistance: Double?
    private var lastTime: TimeInterval?
    private var glideFrom: NavCameraState?
    private var glideStart: TimeInterval?

    mutating func set3D(_ value: Bool) {
        guard value != is3D else { return }
        is3D = value
        let factor = value ? 1 / NavCameraPolicy.flatDistanceFactor : NavCameraPolicy.flatDistanceFactor
        easedDistance = easedDistance.map { $0 * factor }
    }

    mutating func setZoom(_ value: Double, in range: ClosedRange<Double>) {
        zoom = min(range.upperBound, max(range.lowerBound, value))
    }

    /// Glide from `state` to the live camera, starting at the next frame.
    mutating func glide(from state: NavCameraState) {
        glideFrom = state
        glideStart = nil
    }

    mutating func camera(
        for frame: NavDisplayFrame,
        distanceToTurn: Double?,
        at now: TimeInterval
    ) -> NavCameraState {
        standardDistance = NavCameraPolicy.distance(speedMPS: frame.speedMPS, distanceToTurn: distanceToTurn)
            * (is3D ? 1 : NavCameraPolicy.flatDistanceFactor)
        let target = standardDistance * zoom
        let distance: Double
        if let easedDistance, let lastTime {
            let alpha = 1 - exp(-max(0, now - lastTime) / Self.zoomTimeConstant)
            distance = easedDistance * pow(target / easedDistance, alpha)
        } else {
            distance = target
        }
        easedDistance = distance
        lastTime = now

        let pitch = is3D ? NavCameraPolicy.tiltedPitch : 0
        let live = NavCameraState(
            center: RouteGeometry.offsetCoordinate(
                frame.coordinate,
                distanceMeters: NavCameraPolicy.lookAhead(distance: distance, pitch: pitch),
                bearingDegrees: frame.headingDegrees
            ),
            distance: distance,
            pitch: pitch,
            heading: frame.headingDegrees
        )

        guard let glideFrom else { return live }
        let start = glideStart ?? now
        glideStart = start
        let progress = (now - start) / Self.glideDuration
        guard progress < 1 else {
            self.glideFrom = nil
            return live
        }
        return NavCameraPolicy.blend(from: glideFrom, to: live, progress: progress)
    }
}

/// Drops camera writes that would not change the picture.
struct NavCameraGate {
    private var last: NavCameraState?

    mutating func reset() { last = nil }

    mutating func shouldWrite(_ state: NavCameraState) -> Bool {
        if let last,
           RouteGeometry.haversineDistance(from: last.center, to: state.center) < 0.1,
           RouteGeometry.angleBetween(last.heading, state.heading) < 0.1,
           abs(last.pitch - state.pitch) < 0.1,
           abs(last.distance - state.distance) < last.distance * 0.0005 {
            return false
        }
        last = state
        return true
    }
}

/// Free look ends by itself once the map has been left alone and the car is moving, so a
/// driver can study the map at a light without it being taken away.
struct FreeLookTimer {
    static let idleSeconds: TimeInterval = 10
    static let movingSpeedMPS: Double = 1

    private(set) var isActive = false
    private var touches: Set<ObjectIdentifier> = []
    private var lastTouch: TimeInterval = 0

    mutating func touchBegan(_ id: ObjectIdentifier, at now: TimeInterval) {
        isActive = true
        touches.insert(id)
        lastTouch = now
    }

    mutating func touchEnded(_ id: ObjectIdentifier, at now: TimeInterval) {
        touches.remove(id)
        lastTouch = now
    }

    func shouldResume(at now: TimeInterval, speedMPS: Double) -> Bool {
        isActive && touches.isEmpty && speedMPS >= Self.movingSpeedMPS && now - lastTouch >= Self.idleSeconds
    }

    mutating func end() {
        self = FreeLookTimer()
    }
}

extension RouteGeometry {
    /// Smallest angle between two bearings, 0...180.
    static func angleBetween(_ a: Double, _ b: Double) -> Double {
        let difference = abs(normalizeBearing(a) - normalizeBearing(b))
        return min(difference, 360 - difference)
    }
}

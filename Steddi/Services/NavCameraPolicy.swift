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
    /// The view starts closing in this long before a turn and is done while there is still time to read it.
    static let turnApproachStartSeconds: Double = 18
    static let turnApproachEndSeconds: Double = 8
    private static let turnApproachStart: Double = 250
    private static let turnApproachEnd: Double = 100
    static let turnTightening: Double = 0.6
    /// The car's screen is short, so it needs a closer view to tell two branches apart.
    static let carTurnTightening: Double = 0.4

    static let tiltedPitch: Double = 45
    /// A flat view covers less road than a tilted one from the same distance.
    static let flatDistanceFactor: Double = 2
    /// How far below center the car sits, as a share of half the view height.
    static let carDrop: Double = 0.45
    /// MapKit does not publish its field of view; 30 degrees matches its camera altitudes.
    static let verticalFieldOfView: Double = 30

    /// Camera distance for the tilted view on an open road.
    static func cruising(speedMPS: Double) -> Double {
        closeDistance + (farDistance - closeDistance)
            * unit((speedMPS - closeSpeedMPS) / (farSpeedMPS - closeSpeedMPS))
    }

    /// 0 far from a turn, 1 at it.
    static func nearness(speedMPS: Double, distanceToTurn: Double) -> Double {
        let start = max(turnApproachStart, speedMPS * turnApproachStartSeconds)
        let end = max(turnApproachEnd, speedMPS * turnApproachEndSeconds)
        return unit((start - distanceToTurn) / (start - end))
    }

    /// - Parameter cruiseMPS: the speed the open view is sized for, which outlasts a stop.
    static func distance(
        speedMPS: Double, cruiseMPS: Double, nearness: Double, tightening: Double = turnTightening
    ) -> Double {
        let open = cruising(speedMPS: max(speedMPS, cruiseMPS))
        let tight = min(open, max(closeDistance, cruising(speedMPS: speedMPS) * tightening))
        return open + (tight - open) * unit(nearness)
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

    /// Ground meters under one point of the screen, across the road at the car.
    static func metersPerPoint(distance: Double, pitch: Double, viewHeight: Double) -> Double {
        let depth = distance - lookAhead(distance: distance, pitch: pitch) * sin(radians(pitch))
        return 2 * depth * tan(radians(verticalFieldOfView / 2)) / max(1, viewHeight)
    }

    /// Share of the view a point has to fall in to count as shown.
    private static let shownShare: Double = 0.85

    /// The closest view, no closer than `closest`, that shows a point this far ahead and to the side
    /// of the car.
    /// - Parameter aspect: the view's width over its height.
    static func distance(
        showing point: (ahead: Double, aside: Double), pitch: Double, aspect: Double, within range: ClosedRange<Double>
    ) -> Double {
        let tilt = radians(pitch), half = tan(radians(verticalFieldOfView / 2))
        func isShown(from distance: Double) -> Bool {
            let forward = distance * sin(tilt) - lookAhead(distance: distance, pitch: pitch) + point.ahead
            let height = distance * cos(tilt)
            let depth = forward * sin(tilt) + height * cos(tilt)
            guard depth > 0 else { return false }
            return abs(forward * cos(tilt) - height * sin(tilt)) <= depth * half * shownShare
                && abs(point.aside) <= depth * half * aspect * shownShare
        }
        var distance = range.lowerBound
        while distance < range.upperBound, !isShown(from: distance) { distance *= 1.05 }
        return min(distance, range.upperBound)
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

/// Where the coming turns are along the route, for the camera. Empty off the route.
struct NavTurnView: Equatable {
    var along: Double?
    var turns: [Double] = []

    init() {}

    init(along: Double?, turns: [Double]) {
        self.along = along
        self.turns = turns
    }
}

/// Holds the close view through a turn. Guidance moves on to the next turn a second after the last one,
/// while the driver is still steering.
struct NavTurnHold {
    static let heldPastTurnMeters: Double = 60
    /// Turns this close together are driven as one.
    static let pairMeters: Double = 300
    static let openSeconds: TimeInterval = 3

    private var ahead: Double?
    private var passed: Double?
    private var releasedAt: TimeInterval?

    /// True once, when a turn is done.
    private(set) var isReleased = false

    mutating func nearness(_ view: NavTurnView, speedMPS: Double, at now: TimeInterval) -> Double {
        isReleased = false
        guard let along = view.along else {
            self = NavTurnHold()
            return 0
        }
        if let ahead, along >= ahead, along < ahead + Self.heldPastTurnMeters {
            passed = ahead
            releasedAt = nil
        }
        ahead = view.turns.first { $0 > along }
        let approach = ahead.map { NavCameraPolicy.nearness(speedMPS: speedMPS, distanceToTurn: $0 - along) } ?? 0
        guard let passed else { return approach }
        guard along >= passed else {
            self.passed = nil
            return approach
        }
        let isPair = ahead.map { $0 - passed <= Self.pairMeters } ?? false
        if along < passed + Self.heldPastTurnMeters || isPair { return 1 }
        if releasedAt == nil {
            releasedAt = now
            isReleased = true
        }
        let left = 1 - (now - (releasedAt ?? now)) / Self.openSeconds
        if left <= 0 { self.passed = nil }
        return max(approach, left)
    }
}

/// A lost driver sees the car and the nearest part of the route together, until there is a way back.
struct NavLostView {
    static let waitSeconds: TimeInterval = 10
    static let farthestMeters: Double = 3_219
    private static let lookSeconds: TimeInterval = 1

    private var lostSince: TimeInterval?
    private var isDismissed = false
    private var lastLook: TimeInterval?
    private(set) var target: CLLocationCoordinate2D?

    /// The driver moved the map, so it is left alone until the car is off the route again.
    mutating func dismiss() {
        if target != nil { isDismissed = true }
        target = nil
    }

    mutating func update(
        isLost: Bool, car: CLLocationCoordinate2D, route: [CLLocationCoordinate2D], at now: TimeInterval
    ) {
        guard isLost else {
            self = NavLostView()
            return
        }
        let since = lostSince ?? now
        lostSince = since
        guard !isDismissed, now - since >= Self.waitSeconds,
              lastLook.map({ now - $0 >= Self.lookSeconds }) ?? true else { return }
        lastLook = now
        let cumulative = RouteGeometry.cumulativeDistances(route)
        guard let nearest = RouteGeometry.coordinate(
            atDistance: RouteGeometry.alongDistance(of: car, polyline: route, cumulative: cumulative),
            polyline: route, cumulative: cumulative
        ) else { return }
        let meters = RouteGeometry.haversineDistance(from: car, to: nearest)
        target = meters <= Self.farthestMeters ? nearest : RouteGeometry.offsetCoordinate(
            car, distanceMeters: Self.farthestMeters, bearingDegrees: RouteGeometry.bearing(from: car, to: nearest)
        )
    }
}

/// Until the car first reaches the route, from a parking lot or a driveway, the view is wide enough to show it.
struct NavApproachView {
    static let farthestMeters: Double = 131
    static let fastestMPS: Double = 11.176
    static let releaseSeconds: TimeInterval = 2
    /// Times the normal view.
    static let widest: Double = 3.5

    private static let lookSeconds: TimeInterval = 1

    private var reachedAt: TimeInterval?
    private var isOver = false
    private var lastLook: TimeInterval?
    private(set) var target: CLLocationCoordinate2D?

    mutating func dismiss() {
        target = nil
        isOver = true
    }

    mutating func update(
        isOnRoute: Bool, speedMPS: Double, car: CLLocationCoordinate2D, route: [CLLocationCoordinate2D],
        at now: TimeInterval
    ) {
        guard !isOver else { return }
        if speedMPS > Self.fastestMPS { return dismiss() }
        guard !isOnRoute else {
            let since = reachedAt ?? now
            reachedAt = since
            if target == nil || now - since >= Self.releaseSeconds { dismiss() }
            return
        }
        reachedAt = nil
        guard lastLook.map({ now - $0 >= Self.lookSeconds }) ?? true else { return }
        lastLook = now
        let cumulative = RouteGeometry.cumulativeDistances(route)
        target = RouteGeometry.coordinate(
            atDistance: RouteGeometry.alongDistance(of: car, polyline: route, cumulative: cumulative),
            polyline: route, cumulative: cumulative
        ).flatMap { RouteGeometry.haversineDistance(from: car, to: $0) <= Self.farthestMeters ? $0 : nil }
    }
}

/// The speed the open view is sized for. It opens at once, and closes only after a turn or a long slow
/// stretch, so the map does not close in at every light.
struct NavCruiseSpeed {
    static let slowMPS: Double = 6.7
    static let slowSeconds: TimeInterval = 20

    private(set) var metersPerSecond: Double = 0
    private var slowSince: TimeInterval?

    mutating func update(speedMPS: Double, at now: TimeInterval) {
        if speedMPS < Self.slowMPS {
            let since = slowSince ?? now
            slowSince = since
            if now - since >= Self.slowSeconds { metersPerSecond = speedMPS }
        } else {
            slowSince = nil
        }
        metersPerSecond = max(metersPerSecond, speedMPS)
    }

    mutating func reset(to speedMPS: Double) { metersPerSecond = speedMPS }
}

/// Turns display frames into camera states: zoom easing, the driver's own zoom, and glides
/// back to the car that land on it while it is moving.
struct NavCameraRig {

    static let glideDuration: TimeInterval = 0.8
    private static let zoomTimeConstant: TimeInterval = 0.7
    private static let farthestDistance: Double = 15_000

    var turnTightening = NavCameraPolicy.turnTightening
    private(set) var is3D = true
    /// Driver's zoom relative to the standard framing; 2 is twice as far out.
    private(set) var zoom: Double = 1
    /// Distance the policy asks for before the driver's zoom.
    private(set) var standardDistance: Double = NavCameraPolicy.closeDistance

    private var hold = NavTurnHold()
    private var cruise = NavCruiseSpeed()
    private(set) var easedDistance: Double?
    private var lastTime: TimeInterval?
    private var glideFrom: NavCameraState?
    /// Flying to the car. `easedDistance` is already the distance the camera will land at.
    var isGliding: Bool { glideFrom != nil }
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

    /// Distances along the route mean nothing on another one.
    mutating func routeChanged() { hold = NavTurnHold() }

    /// Glide from `state` to the live camera, starting at the next frame.
    mutating func glide(from state: NavCameraState) {
        glideFrom = state
        glideStart = nil
    }

    mutating func camera(
        for frame: NavDisplayFrame,
        turns: NavTurnView = NavTurnView(),
        showing point: CLLocationCoordinate2D? = nil,
        aspect: Double = 1,
        widest: Double? = nil,
        at now: TimeInterval
    ) -> NavCameraState {
        let nearness = hold.nearness(turns, speedMPS: frame.speedMPS, at: now)
        if hold.isReleased { cruise.reset(to: frame.speedMPS) }
        cruise.update(speedMPS: frame.speedMPS, at: now)
        standardDistance = NavCameraPolicy.distance(
            speedMPS: frame.speedMPS, cruiseMPS: cruise.metersPerSecond, nearness: nearness, tightening: turnTightening
        ) * (is3D ? 1 : NavCameraPolicy.flatDistanceFactor)
        let pitch = is3D ? NavCameraPolicy.tiltedPitch : 0
        var target = standardDistance * zoom
        if let point {
            let meters = RouteGeometry.haversineDistance(from: frame.coordinate, to: point)
            let angle = (RouteGeometry.bearing(from: frame.coordinate, to: point) - frame.headingDegrees) * .pi / 180
            target = NavCameraPolicy.distance(
                showing: (ahead: meters * cos(angle), aside: meters * sin(angle)),
                pitch: pitch, aspect: aspect,
                within: target...max(target, widest.map { $0 * standardDistance } ?? Self.farthestDistance)
            )
        }
        let distance: Double
        if let easedDistance, let lastTime {
            let alpha = 1 - exp(-max(0, now - lastTime) / Self.zoomTimeConstant)
            distance = easedDistance * pow(target / easedDistance, alpha)
        } else {
            distance = target
        }
        easedDistance = distance
        lastTime = now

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
    /// Close to a turn, or after a mere brush of the screen.
    static let shortIdleSeconds: TimeInterval = 3
    static let brushSeconds: TimeInterval = 0.5
    /// Looking again this soon after the map came back means the driver was not done.
    static let lookAgainSeconds: TimeInterval = 5
    static let movingSpeedMPS: Double = 2.235
    static let movingSeconds: TimeInterval = 2
    static let movedMeters: Double = 30

    private(set) var isActive = false
    private var touches: Set<ObjectIdentifier> = []
    private var touchStart: TimeInterval = 0
    private var lastTouch: TimeInterval = 0
    private var isBrush = true
    private var isSecondLook = false
    private var returnedAt: TimeInterval?

    private var movingSince: TimeInterval?
    private var movedSinceTouch: Double = 0
    private var lastUpdate: TimeInterval?

    var isTouched: Bool { !touches.isEmpty }

    mutating func touchBegan(_ id: ObjectIdentifier, zooms: Bool = false, at now: TimeInterval) {
        look(at: now)
        if touches.isEmpty { touchStart = now }
        if zooms { isBrush = false }
        touches.insert(id)
    }

    mutating func touchEnded(_ id: ObjectIdentifier, at now: TimeInterval) {
        touches.remove(id)
        if now - touchStart >= Self.brushSeconds { isBrush = false }
        lastTouch = now
        movedSinceTouch = 0
    }

    /// A button press that moves the map counts as a full look.
    mutating func pressed(at now: TimeInterval) {
        look(at: now)
        isBrush = false
    }

    private mutating func look(at now: TimeInterval) {
        if !isActive { isSecondLook = returnedAt.map { now - $0 <= Self.lookAgainSeconds } ?? false }
        isActive = true
        lastTouch = now
        movedSinceTouch = 0
    }

    /// Asked on every frame.
    mutating func shouldResume(at now: TimeInterval, speedMPS: Double, isNearTurn: Bool = false) -> Bool {
        movedSinceTouch += speedMPS * min(1, max(0, now - (lastUpdate ?? now)))
        lastUpdate = now
        movingSince = speedMPS >= Self.movingSpeedMPS ? movingSince ?? now : nil
        guard isActive, touches.isEmpty else { return false }
        let isMoving = movingSince.map { now - $0 >= Self.movingSeconds } ?? false
            || movedSinceTouch >= Self.movedMeters
        let idle = (isNearTurn || isBrush) && !isSecondLook ? Self.shortIdleSeconds : Self.idleSeconds
        return isMoving && now - lastTouch >= idle
    }

    /// - Parameter now: when the map came back by itself, nil when the driver asked for it.
    mutating func end(returnedAt now: TimeInterval? = nil) {
        let (since, update) = (movingSince, lastUpdate)
        self = FreeLookTimer()
        movingSince = since
        lastUpdate = update
        returnedAt = now
    }
}

extension RouteGeometry {
    /// Smallest angle between two bearings, 0...180.
    static func angleBetween(_ a: Double, _ b: Double) -> Double {
        let difference = abs(normalizeBearing(a) - normalizeBearing(b))
        return min(difference, 360 - difference)
    }
}

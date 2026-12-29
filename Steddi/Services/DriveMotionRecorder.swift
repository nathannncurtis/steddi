import Foundation
import CoreMotion

@MainActor
protocol DriveMotionSource: AnyObject {
    func start(_ onSample: @escaping @MainActor (RoadMotion) -> Void)
    func stop()
}

/// Turns the phone's motion readings into one sample a second.
struct MotionTally: Sendable {
    static let stillAcceleration = 0.012
    static let stillRotation = 0.03
    static let handledRotation = 1.5
    static let handledTiltDegrees = 15.0

    private var yaw = 0.0
    private var lastTime: TimeInterval?
    private var secondStart: TimeInterval?
    private var fastestRotation = 0.0
    private var shakes: [Double] = []
    private var gravityAtStart: (x: Double, y: Double, z: Double)?
    private var stillSeconds = 0

    /// Rotation is in radians a second and acceleration in g, both about the phone's own axes.
    mutating func add(
        rotation: (x: Double, y: Double, z: Double),
        gravity: (x: Double, y: Double, z: Double),
        acceleration: (x: Double, y: Double, z: Double),
        at time: TimeInterval,
        date: Date
    ) -> RoadMotion? {
        let pull = (gravity.x * gravity.x + gravity.y * gravity.y + gravity.z * gravity.z).squareRoot()
        guard pull > 0 else { return nil }
        if let lastTime, time > lastTime, time - lastTime < 1 {
            // Turning about the line straight down is the car's turning; clockwise seen from above counts up.
            let rate = (rotation.x * gravity.x + rotation.y * gravity.y + rotation.z * gravity.z) / pull
            yaw += rate * (time - lastTime) * 180 / .pi
        }
        lastTime = time
        if secondStart == nil {
            secondStart = time
            gravityAtStart = gravity
        }
        fastestRotation = max(
            fastestRotation, (rotation.x * rotation.x + rotation.y * rotation.y + rotation.z * rotation.z).squareRoot()
        )
        shakes.append((acceleration.x * acceleration.x + acceleration.y * acceleration.y + acceleration.z * acceleration.z).squareRoot())
        guard let start = secondStart, time - start >= 1 else { return nil }

        let mean = shakes.reduce(0, +) / Double(shakes.count)
        let spread = (shakes.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(shakes.count)).squareRoot()
        let isStill = spread < Self.stillAcceleration && mean < Self.stillAcceleration * 2 && fastestRotation < Self.stillRotation
        stillSeconds = isStill ? stillSeconds + 1 : 0

        var tilt = 0.0
        if let before = gravityAtStart {
            let was = (before.x * before.x + before.y * before.y + before.z * before.z).squareRoot()
            let dot = (before.x * gravity.x + before.y * gravity.y + before.z * gravity.z) / max(was * pull, 1e-9)
            tilt = acos(max(-1, min(1, dot))) * 180 / .pi
        }
        let sample = RoadMotion(
            timestamp: date,
            yawDegrees: yaw,
            isStopped: stillSeconds >= 2,
            isSteady: fastestRotation < Self.handledRotation && tilt < Self.handledTiltDegrees
        )
        secondStart = time
        gravityAtStart = gravity
        fastestRotation = 0
        shakes.removeAll(keepingCapacity: true)
        return sample
    }
}

/// Reads the phone's motion while a drive is recorded. It needs no permission and keeps running with no GPS.
@MainActor
final class DriveMotionRecorder: DriveMotionSource {
    private final class Box: @unchecked Sendable {
        var tally = MotionTally()
    }

    private let manager = CMMotionManager()
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    func start(_ onSample: @escaping @MainActor (RoadMotion) -> Void) {
        guard manager.isDeviceMotionAvailable else { return }
        manager.stopDeviceMotionUpdates()
        manager.deviceMotionUpdateInterval = 0.1
        let box = Box()
        manager.startDeviceMotionUpdates(to: queue) { motion, _ in
            guard let motion else { return }
            let sample = box.tally.add(
                rotation: (motion.rotationRate.x, motion.rotationRate.y, motion.rotationRate.z),
                gravity: (motion.gravity.x, motion.gravity.y, motion.gravity.z),
                acceleration: (motion.userAcceleration.x, motion.userAcceleration.y, motion.userAcceleration.z),
                at: motion.timestamp,
                date: Date()
            )
            guard let sample else { return }
            Task { @MainActor in onSample(sample) }
        }
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
    }
}

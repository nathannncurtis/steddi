import Foundation
import CoreLocation

/// Predicts where along the route the car is now, from fixes that are already old when they arrive.
struct NavPoseInterpolator {

    static let predictionHorizon: TimeInterval = 3
    static let correctionTimeConstant: TimeInterval = 0.4
    static let maximumCorrectionSpeed: Double = 25
    /// Corrections smaller than this never move the puck backward.
    static let backwardHoldMeters: Double = 15
    /// Corrections larger than this are a gap or a new match, not drift, and are shown at once.
    static let snapMeters: Double = 80
    static let stationarySpeedMPS: Double = 0.5
    /// A guess was this much off at most for the arrow to slide to the real spot; farther away it jumps.
    static let longestSlideMeters: Double = 150
    static let slideSeconds: TimeInterval = 0.8

    private(set) var currentPose: NavPose?
    /// Last distance handed to the display.
    private(set) var displayedDistance: Double?

    private var fixTime: TimeInterval = 0
    private var pushTime: TimeInterval = 0
    private var correction: Double = 0
    private var easesBackward = false
    private var slides = false
    private var heldDistance: Double?
    private var limit = Double.infinity

    mutating func reset() {
        self = NavPoseInterpolator()
    }

    /// `now` is the display clock; `fixAge` is how old the fix already was at `now`.
    /// `maxDistance` caps the prediction but never pulls it behind the fix.
    mutating func push(
        _ pose: NavPose,
        at now: TimeInterval,
        fixAge: TimeInterval = 0,
        maxDistance: Double = .infinity,
        endsGuess: Bool = false
    ) {
        let shown = displayedDistance == nil ? nil : distanceAlongRoute(at: now)

        limit = maxDistance
        currentPose = pose
        fixTime = now - max(0, fixAge)
        pushTime = now
        correction = 0
        easesBackward = false
        slides = false
        heldDistance = nil

        guard let shown else { return }
        let error = shown - predictedDistance(for: pose, at: now)

        if pose.speedMPS < Self.stationarySpeedMPS, abs(error) < Self.backwardHoldMeters {
            heldDistance = shown
        } else if endsGuess, abs(error) >= Self.backwardHoldMeters, abs(error) <= Self.longestSlideMeters {
            correction = error
            easesBackward = error > 0
            slides = true
        } else if abs(error) > Self.snapMeters {
            displayedDistance = nil
        } else {
            correction = error
            easesBackward = error >= Self.backwardHoldMeters
        }
    }

    /// Distance to draw at `now`, or nil until a pose has been pushed.
    mutating func distanceAlongRoute(at now: TimeInterval) -> Double? {
        guard let pose = currentPose else { return nil }
        if let heldDistance {
            displayedDistance = heldDistance
            return heldDistance
        }

        var distance = predictedDistance(for: pose, at: now) + remainingCorrection(after: now - pushTime)
        if !easesBackward, let displayedDistance {
            distance = max(distance, displayedDistance)
        }
        displayedDistance = distance
        return distance
    }

    private func predictedDistance(for pose: NavPose, at now: TimeInterval) -> Double {
        guard pose.speedMPS >= Self.stationarySpeedMPS else { return pose.distanceAlongRoute }
        let elapsed = min(max(0, now - fixTime), Self.predictionHorizon)
        return min(pose.distanceAlongRoute + pose.speedMPS * elapsed, max(limit, pose.distanceAlongRoute))
    }

    /// Exponential decay, but a large correction is first worked off at a fixed speed.
    private func remainingCorrection(after elapsed: TimeInterval) -> Double {
        let elapsed = max(0, elapsed)
        if slides {
            let left = 1 - min(1, elapsed / Self.slideSeconds)
            return correction * left * left
        }
        let size = abs(correction)
        let decaying = min(size, Self.maximumCorrectionSpeed * Self.correctionTimeConstant)
        let steadyTime = (size - decaying) / Self.maximumCorrectionSpeed
        let remaining = elapsed < steadyTime
            ? size - Self.maximumCorrectionSpeed * elapsed
            : decaying * exp(-(elapsed - steadyTime) / Self.correctionTimeConstant)
        return correction < 0 ? -remaining : remaining
    }
}

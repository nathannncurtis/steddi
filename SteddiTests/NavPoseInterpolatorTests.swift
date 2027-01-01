import Testing
import Foundation
import CoreLocation
@testable import Steddi

// MARK: - NavPoseInterpolator Tests

@Suite("NavPoseInterpolator")
struct NavPoseInterpolatorTests {

    private func pose(distance: Double, speed: Double = 10, t: TimeInterval = 0) -> NavPose {
        NavPose(
            snappedCoordinate: CLLocationCoordinate2D(latitude: 40, longitude: -100),
            segmentIndex: 0,
            t: 0,
            distanceAlongRoute: distance,
            segmentBearingDegrees: 0,
            speedMPS: speed,
            fixTimestamp: Date(timeIntervalSince1970: 1_750_000_000 + t)
        )
    }

    @Test("Distance is nil before any pose is pushed")
    func nilBeforeFirstPush() {
        var interpolator = NavPoseInterpolator()
        let distance = interpolator.distanceAlongRoute(at: 100)
        #expect(distance == nil)
    }

    @Test("The first pose shows where the car is now, not where the fix was taken")
    func firstPoseAccountsForAge() throws {
        var interpolator = NavPoseInterpolator()
        interpolator.push(pose(distance: 100), at: 50, fixAge: 0.5)
        let predicted = interpolator.distanceAlongRoute(at: 50)
        let d = try #require(predicted)
        #expect(abs(d - 105) < 1e-9)
    }

    @Test("After a guess the arrow slides to the real spot in 0.8 seconds, either way", arguments: [-120.0, 120])
    func slidesAfterGuess(error: Double) throws {
        var interpolator = NavPoseInterpolator()
        interpolator.push(pose(distance: 1_000 + error, speed: 20), at: 0)
        _ = interpolator.distanceAlongRoute(at: 0)
        interpolator.push(pose(distance: 1_000, speed: 20), at: 0, endsGuess: true)
        let firstDistance = interpolator.distanceAlongRoute(at: 0.01)
        let first = try #require(firstDistance)
        #expect(abs(first - (1_000 + error)) < 5)
        let halfDistance = interpolator.distanceAlongRoute(at: 0.4)
        let half = try #require(halfDistance)
        #expect(abs(half - 1_008) < abs(error) / 2)
        let doneDistance = interpolator.distanceAlongRoute(at: 0.8)
        let done = try #require(doneDistance)
        #expect(abs(done - 1_016) < 0.5)
    }

    @Test("A guess that was far off is corrected at once")
    func jumpsAfterBadGuess() throws {
        var interpolator = NavPoseInterpolator()
        interpolator.push(pose(distance: 1_400, speed: 20), at: 0)
        _ = interpolator.distanceAlongRoute(at: 0)
        interpolator.push(pose(distance: 1_000, speed: 20), at: 0, endsGuess: true)
        let shownDistance = interpolator.distanceAlongRoute(at: 0.01)
        let shown = try #require(shownDistance)
        #expect(abs(shown - 1_000) < 1)
    }

    @Test("Uneven fixes at 70 mph: no backward frame, no lurch, no lag")
    func unevenFixesStaySmooth() throws {
        var interpolator = NavPoseInterpolator()
        let speed = 31.0
        let intervals = [1.0, 1.5, 0.5, 1.0, 1.0, 1.5, 0.5, 1.0]
        let delays = [0.1, 0.5, 0.0, 0.4, 0.2, 0.5, 0.1, 0.3]
        var taken = 0.0
        var arrivals: [(time: TimeInterval, delay: TimeInterval, distance: Double)] = []
        for (interval, delay) in zip(intervals, delays) {
            arrivals.append((taken + delay, delay, speed * taken))
            taken += interval
        }

        var previous: Double?
        for frame in 0..<Int(taken * 30) {
            let now = Double(frame) / 30
            while let next = arrivals.first, next.time <= now {
                interpolator.push(
                    pose(distance: next.distance, speed: speed),
                    at: now,
                    fixAge: next.delay + (now - next.time)
                )
                arrivals.removeFirst()
            }
            guard let shown = interpolator.distanceAlongRoute(at: now) else { continue }
            if let previous {
                #expect(shown >= previous)
                #expect(shown - previous < 2)
            }
            #expect(abs(shown - speed * now) < 10)
            previous = shown
        }
        #expect(previous != nil)
    }

    @Test("A late fix is predicted at speed, then stops at the horizon")
    func predictionHorizon() throws {
        var interpolator = NavPoseInterpolator()
        interpolator.push(pose(distance: 0), at: 100)
        let shownDistance = interpolator.distanceAlongRoute(at: 102)
        let shown = try #require(shownDistance)
        #expect(abs(shown - 20) < 1e-9)
        let laterDistance = interpolator.distanceAlongRoute(at: 110)
        let later = try #require(laterDistance)
        #expect(abs(later - 30) < 1e-9)
    }

    @Test("A small backward correction never moves the puck backward")
    func smallBackwardCorrectionHolds() throws {
        var interpolator = NavPoseInterpolator()
        interpolator.push(pose(distance: 0), at: 100)
        let opening = interpolator.distanceAlongRoute(at: 101)
        var previous = try #require(opening)
        interpolator.push(pose(distance: 0, speed: 5, t: 1), at: 101)
        for frame in 1...60 {
            let predicted = interpolator.distanceAlongRoute(at: 101 + Double(frame) / 30)
            let shown = try #require(predicted)
            #expect(shown >= previous)
            previous = shown
        }
    }

    @Test("A real step back along the route is eased, not refused")
    func largeBackwardCorrectionEases() throws {
        var interpolator = NavPoseInterpolator()
        interpolator.push(pose(distance: 100, speed: 0), at: 100)
        _ = interpolator.distanceAlongRoute(at: 100)
        interpolator.push(pose(distance: 80, speed: 0, t: 1), at: 101)
        let shownDistance = interpolator.distanceAlongRoute(at: 101)
        let shown = try #require(shownDistance)
        #expect(abs(shown - 100) < 0.01)
        let laterDistance = interpolator.distanceAlongRoute(at: 104)
        let later = try #require(laterDistance)
        #expect(abs(later - 80) < 0.1)
    }

    @Test("Unlocking after two minutes shows the car at once")
    func longGapSnaps() throws {
        var interpolator = NavPoseInterpolator()
        interpolator.push(pose(distance: 0, speed: 30, t: 0), at: 0)
        interpolator.push(pose(distance: 30, speed: 30, t: 1), at: 1)
        _ = interpolator.distanceAlongRoute(at: 1.5)
        interpolator.push(pose(distance: 3630, speed: 30, t: 121), at: 121)
        let shownDistance = interpolator.distanceAlongRoute(at: 121)
        let shown = try #require(shownDistance)
        #expect(abs(shown - 3630) < 1e-9)
    }

    @Test("A nine second gap leaves nothing behind in the fixes after it")
    func shortGapRecovers() throws {
        var interpolator = NavPoseInterpolator()
        let speed = 30.0
        var fixes = [0.0, 1, 2, 11, 12, 13, 14, 15]
        var previous: Double?
        for frame in 0..<480 {
            let now = Double(frame) / 30
            if let next = fixes.first, next <= now {
                interpolator.push(pose(distance: speed * next, speed: speed, t: next), at: now, fixAge: now - next)
                fixes.removeFirst()
            }
            let predicted = interpolator.distanceAlongRoute(at: now)
            let shown = try #require(predicted)
            if now > 11.1, let previous { #expect(abs(shown - previous) < 2) }
            previous = shown
        }
    }

    @Test("Prediction never passes the limit")
    func maxDistanceClamp() throws {
        var interpolator = NavPoseInterpolator()
        interpolator.push(pose(distance: 20, speed: 20), at: 101, maxDistance: 22)
        let shownDistance = interpolator.distanceAlongRoute(at: 102.4)
        let shown = try #require(shownDistance)
        #expect(shown == 22)
    }

    @Test("The limit never pulls the puck behind the fix")
    func maxDistanceClampNeverGoesBackward() throws {
        var interpolator = NavPoseInterpolator()
        interpolator.push(pose(distance: 20, speed: 20), at: 101, maxDistance: 5)
        let shownDistance = interpolator.distanceAlongRoute(at: 102.4)
        let shown = try #require(shownDistance)
        #expect(shown == 20)
    }

    @Test("Released from a corner, the puck catches up without a jump", arguments: [15.0, 29, 45, 70])
    func releaseFromLimit(distancePastLimit: Double) throws {
        var interpolator = NavPoseInterpolator()
        interpolator.push(pose(distance: 90, speed: 10), at: 100, maxDistance: 100)
        let opening = interpolator.distanceAlongRoute(at: 102)
        var previous = try #require(opening)
        #expect(previous == 100)
        interpolator.push(pose(distance: 100 + distancePastLimit, speed: 10, t: 2), at: 102)
        for frame in 1...180 {
            let predicted = interpolator.distanceAlongRoute(at: 102 + Double(frame) / 30)
            let shown = try #require(predicted)
            #expect(shown >= previous)
            #expect(shown - previous < 1.5)
            previous = shown
        }
        #expect(abs(previous - (130 + distancePastLimit)) < 0.1)
    }

    @Test("A limit that appears behind the puck eases it back instead of pulling it")
    func limitBehindPuck() throws {
        var interpolator = NavPoseInterpolator()
        interpolator.push(pose(distance: 100, speed: 10), at: 100)
        let opening = interpolator.distanceAlongRoute(at: 102)
        var previous = try #require(opening)
        interpolator.push(pose(distance: 95, speed: 10, t: 2), at: 102, maxDistance: 100)
        for frame in 0...90 {
            let predicted = interpolator.distanceAlongRoute(at: 102 + Double(frame) / 30)
            let shown = try #require(predicted)
            #expect(abs(shown - previous) < 1.5)
            previous = shown
        }
        #expect(abs(previous - 100) < 0.1)
    }

    @Test("Stopped at a light, GPS jitter does not move the puck")
    func stoppedIgnoresJitter() throws {
        var interpolator = NavPoseInterpolator()
        for (second, jitter) in [0.0, 4, -5, 3, -2, 6].enumerated() {
            interpolator.push(pose(distance: 100 + jitter, speed: 0, t: Double(second)), at: 100 + Double(second))
            let shownDistance = interpolator.distanceAlongRoute(at: 100.5 + Double(second))
            let shown = try #require(shownDistance)
            #expect(shown == 100)
        }
    }

    @Test("Reset clears all pose state")
    func resetClearsState() {
        var interpolator = NavPoseInterpolator()
        interpolator.push(pose(distance: 10), at: 100)
        interpolator.reset()
        #expect(interpolator.currentPose == nil)
        let distance = interpolator.distanceAlongRoute(at: 101)
        #expect(distance == nil)
    }
}

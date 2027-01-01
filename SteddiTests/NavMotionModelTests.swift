import Testing
import Foundation
import CoreLocation
@testable import Steddi

@Suite("NavMotionModel replays")
struct NavMotionModelTests {

    private struct Truth {
        let coordinate: CLLocationCoordinate2D
        let course: Double
        let speed: Double
    }

    private struct Sample {
        let time: TimeInterval
        let frame: NavDisplayFrame
        let truth: Truth
        let step: Double
        let turn: Double
    }

    private let epoch = Date(timeIntervalSince1970: 1_750_000_000)

    private func pose(_ point: CLLocationCoordinate2D, speed: Double, time: TimeInterval, projector: inout RouteProjector) -> NavPose? {
        projector.project(point).map {
            NavPose(
                snappedCoordinate: $0.snappedCoordinate,
                segmentIndex: $0.segmentIndex,
                t: $0.t,
                distanceAlongRoute: $0.distanceAlongRoute,
                segmentBearingDegrees: nil,
                speedMPS: speed,
                fixTimestamp: epoch.addingTimeInterval(time)
            )
        }
    }

    /// One fix a second, drawn at 30 frames a second.
    private func replay(
        route: [CLLocationCoordinate2D],
        seconds: Double,
        delay: TimeInterval = 0.3,
        noise: (Int) -> (east: Double, north: Double) = { _ in (0, 0) },
        truth: (TimeInterval) -> Truth
    ) -> [Sample] {
        var model = NavMotionModel()
        model.setRoute(route, at: 0)
        var projector = RouteProjector(polyline: route)
        var samples: [Sample] = []
        var nextFix = 0
        for index in 0..<Int(seconds * 30) {
            let now = Double(index) / 30
            if Double(nextFix) + delay <= now {
                let time = Double(nextFix)
                let actual = truth(time)
                let shift = noise(nextFix)
                let point = CLLocationCoordinate2D(
                    latitude: actual.coordinate.latitude + shift.north / 111_195,
                    longitude: actual.coordinate.longitude + shift.east / (111_195 * cos(actual.coordinate.latitude * .pi / 180))
                )
                model.push(
                    NavFix(
                        coordinate: point,
                        courseDegrees: actual.course,
                        speedMPS: actual.speed,
                        horizontalAccuracy: 5,
                        timestamp: epoch.addingTimeInterval(time),
                        pose: pose(point, speed: actual.speed, time: time, projector: &projector)
                    ),
                    at: now,
                    wallClock: epoch.addingTimeInterval(now)
                )
                nextFix += 1
            }
            guard let frame = model.frame(at: now) else { continue }
            samples.append(Sample(
                time: now,
                frame: frame,
                truth: truth(now),
                step: samples.last.map { TestGrid.meters($0.frame.coordinate, frame.coordinate) } ?? 0,
                turn: samples.last.map { RouteGeometry.angleBetween($0.frame.headingDegrees, frame.headingDegrees) } ?? 0
            ))
        }
        return samples
    }

    private let corner = [TestGrid.at(0, 0), TestGrid.at(0, 300), TestGrid.at(300, 300)]

    @Test("Driving straight past a turn shows the real road and heading within a fix", arguments: [0.0, 0.2, 0.5, 0.8])
    func missedTurn(offset: Double) throws {
        let samples = replay(route: corner, seconds: 32) {
            Truth(coordinate: TestGrid.at(0, 15 * ($0 + offset)), course: 0, speed: 15)
        }
        let worstStep = samples.map(\.step).max() ?? .infinity
        let worstHeading = samples.map { RouteGeometry.angleBetween($0.frame.headingDegrees, 0) }.max() ?? .infinity
        let worstError = samples.map { TestGrid.meters($0.frame.coordinate, $0.truth.coordinate) }.max() ?? .infinity
        #expect(worstStep < 2)
        #expect(worstHeading < 20)
        #expect(worstError < 30)
        let last = try #require(samples.last)
        #expect(last.frame.distanceAlongRoute == nil)
        #expect(TestGrid.meters(last.frame.coordinate, last.truth.coordinate) < 3)
    }

    @Test("Taking the wrong ramp at 70 mph leaves the highway line smoothly")
    func divergingRamp() throws {
        let route = [TestGrid.at(0, 0), TestGrid.at(0, 4000)]
        let angle = 4.0 * .pi / 180
        let samples = replay(route: route, seconds: 60) {
            let driven = 31 * $0
            guard driven > 900 else { return Truth(coordinate: TestGrid.at(0, driven), course: 0, speed: 31) }
            return Truth(
                coordinate: TestGrid.at((driven - 900) * sin(angle), 900 + (driven - 900) * cos(angle)),
                course: 4, speed: 31
            )
        }
        #expect((samples.map(\.step).max() ?? .infinity) < 2)
        #expect(samples.allSatisfy { TestGrid.meters($0.frame.coordinate, $0.truth.coordinate) < 35 })
        let last = try #require(samples.last)
        #expect(last.frame.distanceAlongRoute == nil)
    }

    @Test("Driving the route backward shows the car going that way")
    func wrongWay() throws {
        let samples = replay(route: [TestGrid.at(0, 0), TestGrid.at(0, 4000)], seconds: 15) {
            Truth(coordinate: TestGrid.at(0, 2000 - 10 * $0), course: 180, speed: 10)
        }
        for sample in samples where sample.time > 4 {
            #expect(RouteGeometry.angleBetween(sample.frame.headingDegrees, 180) < 20)
            #expect(TestGrid.meters(sample.frame.coordinate, sample.truth.coordinate) < 5)
        }
    }

    @Test("Taking the turn rotates the map without jerks and stays on the route")
    func turnTaken() throws {
        let samples = replay(route: corner, seconds: 80) {
            let driven = 6 * $0
            return driven < 300
                ? Truth(coordinate: TestGrid.at(0, driven), course: 0, speed: 6)
                : Truth(coordinate: TestGrid.at(min(290, driven - 300), 300), course: 90, speed: driven < 590 ? 6 : 0)
        }
        #expect((samples.map(\.turn).max() ?? .infinity) < 4)
        #expect((samples.map(\.step).max() ?? .infinity) < 2)
        let last = try #require(samples.last)
        #expect(last.frame.distanceAlongRoute != nil)
        #expect(RouteGeometry.angleBetween(last.frame.headingDegrees, 90) < 2)
    }

    /// Cruises to the corner 300 m in, slows for it, and speeds up again.
    private func drive(_ route: [CLLocationCoordinate2D], cruise: Double, corner: Double) -> (TimeInterval) -> Truth {
        let cumulative = RouteGeometry.cumulativeDistances(route)
        let end = (cumulative.last ?? 0) - 1
        var log = [(distance: 0.0, speed: cruise)]
        for _ in 0..<4500 {
            let distance = log[log.count - 1].distance
            let speed = min(cruise, (corner * corner + 5 * abs(300 - distance)).squareRoot())
            let next = min(distance + speed / 100, end)
            log.append((next, next < end ? speed : 0))
        }
        func point(_ distance: Double) -> CLLocationCoordinate2D {
            RouteGeometry.coordinate(atDistance: distance, polyline: route, cumulative: cumulative) ?? route[0]
        }
        return { time in
            let now = log[min(log.count - 1, Int((time * 100).rounded()))]
            return Truth(
                coordinate: point(now.distance),
                course: RouteGeometry.bearing(from: point(now.distance - 3), to: point(now.distance + 3)),
                speed: now.speed
            )
        }
    }

    @Test("Noisy fixes around a corner never make the puck jump", arguments: [0.1, 0.3, 0.8], [0.0, 3, 6, 9])
    func noisyCorner(delay: Double, noise: Double) throws {
        let rounded = [TestGrid.at(0, 0), TestGrid.at(0, 300)] + (1...6).map { step -> CLLocationCoordinate2D in
            let angle = Double(step) * .pi / 12
            return TestGrid.at(12 - 12 * cos(angle), 300 + 12 * sin(angle))
        } + [TestGrid.at(300, 312)]
        for route in [corner, rounded] {
            for (slow, cruise) in [(3.0, 10.0), (5, 13), (9, 20), (12, 15)] {
                let truth = drive(route, cruise: cruise, corner: slow)
                for seed in 0..<6 {
                    let samples = replay(route: route, seconds: 36, delay: delay, noise: { fix in
                        let phase = Double(fix) + 37 * Double(seed)
                        return (east: noise * sin(phase * 1.7), north: noise * cos(phase * 2.3))
                    }, truth: truth)
                    let worst = try #require(samples.max(by: { $0.step < $1.step }))
                    #expect(worst.step < 2, "seed \(seed), \(slow) m/s at the corner, \(worst.time) s")
                }
            }
        }
    }

    @Test("Waiting at the line before a turn, the map still faces down this road")
    func stoppedBeforeTurn() throws {
        let samples = replay(route: corner, seconds: 60) {
            let driven = min(290, 10 * $0)
            return Truth(coordinate: TestGrid.at(0, driven), course: 0, speed: driven < 290 ? 10 : 0)
        }
        for sample in samples where sample.time > 5 {
            #expect(RouteGeometry.angleBetween(sample.frame.headingDegrees, 0) < 5)
        }
    }

    @Test("GPS noise on a straight road moves neither lane nor heading")
    func noiseOnStraight() {
        let samples = replay(
            route: [TestGrid.at(0, 0), TestGrid.at(0, 4000)],
            seconds: 60,
            noise: { (east: 6 * sin(Double($0) * 1.7), north: 4 * cos(Double($0) * 2.3)) }
        ) {
            Truth(coordinate: TestGrid.at(0, 31 * $0), course: 0, speed: 31)
        }
        for sample in samples where sample.time > 1 {
            #expect(sample.frame.distanceAlongRoute != nil)
            #expect(sample.step < 2)
            #expect(RouteGeometry.angleBetween(sample.frame.headingDegrees, 0) < 1)
        }
    }

    @Test("A parked car opens facing along the route, not north")
    func openingHeading() throws {
        var model = NavMotionModel()
        model.setRoute([TestGrid.at(0, 1000), TestGrid.at(0, 0)], at: 0)
        model.open(at: TestGrid.at(5, 900), courseDegrees: -1, speedMPS: 0, now: 0)
        let drawn = model.frame(at: 0)
        let frame = try #require(drawn)
        #expect(RouteGeometry.angleBetween(frame.headingDegrees, 180) < 1)
        #expect(TestGrid.meters(frame.coordinate, TestGrid.at(5, 900)) < 0.1)
    }

    @Test("A parked car that was driven a moment ago faces the way it stopped until it drives another")
    func openingKeepsLastCourse() throws {
        var model = NavMotionModel()
        let route = [TestGrid.at(0, 0), TestGrid.at(0, 1000)]
        model.setRoute(route, at: 0)
        model.open(at: TestGrid.at(0, 500), courseDegrees: -1, speedMPS: 0, lastCourse: 180, now: 0)
        var projector = RouteProjector(polyline: route)
        func push(_ second: Int, north: Double, course: Double?, speed: Double) {
            let point = TestGrid.at(0, north)
            let time = Double(second)
            let fix = NavFix(
                coordinate: point, courseDegrees: course, speedMPS: speed, horizontalAccuracy: 5,
                timestamp: epoch.addingTimeInterval(time), pose: pose(point, speed: speed, time: time, projector: &projector)
            )
            model.push(fix, at: time, wallClock: epoch.addingTimeInterval(time))
        }
        push(1, north: 500, course: nil, speed: 1.5)
        let creeping = model.frame(at: 2)
        #expect(RouteGeometry.angleBetween(creeping?.headingDegrees ?? 0, 180) < 1)
        for second in 2..<8 { push(second, north: 500 + 10 * Double(second), course: 0, speed: 10) }
        for frame in 0..<90 { _ = model.frame(at: 7 + Double(frame) / 30) }
        let driving = model.frame(at: 10)
        #expect(RouteGeometry.angleBetween(driving?.headingDegrees ?? 180, 0) < 5)
    }

    @Test("At walking pace the arrow turns with the car when the phone is sure of the course", arguments: [true, false])
    func creepingCourse(isSure: Bool) {
        var model = NavMotionModel()
        model.setRoute([TestGrid.at(0, 0), TestGrid.at(0, 1000)], at: 0)
        model.open(at: TestGrid.at(200, 500), courseDegrees: -1, speedMPS: 0, now: 0)
        for second in 1..<6 {
            let time = Double(second)
            model.push(
                NavFix(
                    coordinate: TestGrid.at(200 + 1.5 * time, 500), courseDegrees: 90, speedMPS: 1.5,
                    horizontalAccuracy: 5, timestamp: epoch.addingTimeInterval(time), pose: nil, isCourseSure: isSure
                ),
                at: time, wallClock: epoch.addingTimeInterval(time)
            )
            for frame in 0..<30 { _ = model.frame(at: time + Double(frame) / 30) }
        }
        let shown = model.frame(at: 6)
        #expect(RouteGeometry.angleBetween(shown?.headingDegrees ?? 0, isSure ? 90 : 0) < 5)
    }

    @Test("A real position counts even when it is a little older than the guess before it")
    func realPositionEndsGuess() {
        var model = NavMotionModel()
        let route = [TestGrid.at(0, 0), TestGrid.at(0, 2_000)]
        model.setRoute(route, at: 0)
        var projector = RouteProjector(polyline: route)
        func push(_ north: Double, time: Double, isEstimated: Bool) -> Bool {
            let point = TestGrid.at(0, north)
            return model.push(
                NavFix(
                    coordinate: point, courseDegrees: isEstimated ? nil : 0, speedMPS: 20, horizontalAccuracy: 5,
                    timestamp: epoch.addingTimeInterval(time),
                    pose: pose(point, speed: 20, time: time, projector: &projector), isEstimated: isEstimated
                ),
                at: 10, wallClock: epoch.addingTimeInterval(10)
            )
        }
        let wasSeen = push(500, time: 1, isEstimated: false)
        let wasGuessed = push(680, time: 10, isEstimated: true)
        let isReal = push(600, time: 9.7, isEstimated: false)
        #expect(wasSeen && wasGuessed && isReal)
        let shown = model.frame(at: 11)
        #expect(abs((shown?.distanceAlongRoute ?? 0) - (600 + 1.3 * 20)) < 1)
    }

    @Test("Placed on the road beside the route, the arrow leaves the line at once")
    func leavesLineWhenPlacedElsewhere() throws {
        var model = NavMotionModel()
        let route = [TestGrid.at(0, 0), TestGrid.at(0, 1000)]
        model.setRoute(route, at: 0)
        var projector = RouteProjector(polyline: route)
        for second in 0..<4 {
            let time = Double(second), point = TestGrid.at(second == 3 ? 12 : 0, 100 + 20 * time)
            let fix = NavFix(
                coordinate: point, courseDegrees: 0, speedMPS: 20, horizontalAccuracy: 10,
                timestamp: epoch.addingTimeInterval(time),
                pose: pose(point, speed: 20, time: time, projector: &projector), isPlacedElsewhere: second == 3
            )
            model.push(fix, at: time, wallClock: epoch.addingTimeInterval(time))
            let shown = model.frame(at: time + 0.01)
            #expect((shown?.distanceAlongRoute == nil) == (second == 3))
        }
    }

    @Test("A pose measured on the old route never places the car on the new one")
    func stalePoseAfterRouteSwap() throws {
        let car = TestGrid.at(0, 2000)
        let old = NavPose(
            snappedCoordinate: car, segmentIndex: 0, t: 0.5, distanceAlongRoute: 2000,
            segmentBearingDegrees: 0, speedMPS: 0, fixTimestamp: epoch
        )
        var model = NavMotionModel()
        model.setRoute([car, TestGrid.at(5000, 2000)], at: 0)
        model.push(
            NavFix(coordinate: car, courseDegrees: nil, speedMPS: 0, horizontalAccuracy: 5, timestamp: epoch, pose: old),
            at: 0, wallClock: epoch
        )
        let drawn = model.frame(at: 0)
        let frame = try #require(drawn)
        #expect(TestGrid.meters(frame.coordinate, car) < 1)
        #expect(frame.distanceAlongRoute == nil)
    }
}

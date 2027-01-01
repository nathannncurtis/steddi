import Foundation
import CoreLocation
@testable import Steddi

/// Shared drive-replay helper: a route, a speed profile and GPS noise in, 1 Hz fixes out,
/// plus a speech sink that records what guidance would have said.
///
///     let line = TestGeometry.path(legs: [(0, 500), (90, 300)])
///     let (engine, speech, clock) = DriveReplay.makeEngine()
///     engine.startNavigation(polyline: line, steps: CustomRouteBuilder.buildSteps(from: line))
///     DriveReplay(polyline: line).drive(engine, clock: clock, speed: 13)
///     #expect(speech.texts.contains { $0.contains("Turn right") })
struct DriveReplay {

    struct Stop {
        let along: Double
        let seconds: Double
    }

    let polyline: [CLLocationCoordinate2D]
    let cumulative: [Double]
    var hz: Double = 1
    var accuracy: Double = 5
    /// Meters right (+) or left (-) of the route, applied to every fix.
    var lateralOffset: Double = 0
    /// Standard deviation of correlated GPS scatter, meters.
    var noiseMeters: Double = 0
    var seed: UInt64 = 42
    var startTime = Date(timeIntervalSince1970: 1_800_000_000)

    init(polyline: [CLLocationCoordinate2D]) {
        self.polyline = polyline
        self.cumulative = RouteGeometry.cumulativeDistances(polyline)
    }

    var totalDistance: Double { cumulative.last ?? 0 }

    func coordinate(at along: Double) -> CLLocationCoordinate2D {
        RouteGeometry.coordinate(atDistance: along, polyline: polyline, cumulative: cumulative) ?? polyline[0]
    }

    func bearing(at along: Double) -> Double {
        RouteGeometry.bearing(atDistance: along, polyline: polyline, cumulative: cumulative, lookAheadMeters: 5) ?? 0
    }

    /// One fix at a route position.
    func fix(
        at along: Double,
        speed: Double,
        time: Date,
        offset: Double? = nil,
        accuracy: Double? = nil,
        jitter: (east: Double, north: Double) = (0, 0)
    ) -> CLLocation {
        let heading = bearing(at: along)
        var point = coordinate(at: along)
        let lateral = offset ?? lateralOffset
        if lateral != 0 {
            point = RouteGeometry.offsetCoordinate(point, distanceMeters: lateral, bearingDegrees: heading + 90)
        }
        if jitter.east != 0 { point = RouteGeometry.offsetCoordinate(point, distanceMeters: jitter.east, bearingDegrees: 90) }
        if jitter.north != 0 { point = RouteGeometry.offsetCoordinate(point, distanceMeters: jitter.north, bearingDegrees: 0) }
        return Self.fix(point, speed: speed, course: speed > 0.5 ? heading : -1, time: time, accuracy: accuracy ?? self.accuracy)
    }

    /// One fix at any coordinate.
    static func fix(
        _ coordinate: CLLocationCoordinate2D,
        speed: Double,
        course: Double,
        time: Date,
        accuracy: Double = 5
    ) -> CLLocation {
        CLLocation(
            coordinate: coordinate, altitude: 0,
            horizontalAccuracy: accuracy, verticalAccuracy: 5,
            course: course, courseAccuracy: course >= 0 ? 5 : -1,
            speed: speed, speedAccuracy: 1,
            timestamp: time
        )
    }

    /// Fixes for driving the route from `from` to `to` at a constant speed.
    func fixes(speed: Double, from: Double = 0, to: Double? = nil, stops: [Stop] = [], startingAt: Date? = nil) -> [CLLocation] {
        fixes(speedAt: { _ in speed }, from: from, to: to, stops: stops, startingAt: startingAt)
    }

    /// Fixes for driving the route with a speed that depends on the position along it.
    /// The car halts at each stop for its duration, then carries on.
    func fixes(
        speedAt: (Double) -> Double,
        from: Double = 0,
        to: Double? = nil,
        stops: [Stop] = [],
        startingAt: Date? = nil
    ) -> [CLLocation] {
        samples(speedAt: speedAt, from: from, to: to, stops: stops, startingAt: startingAt).map(\.fix)
    }

    /// The same drive with the true route position of each fix, for checking what the engine matched.
    func samples(
        speedAt: (Double) -> Double,
        from: Double = 0,
        to: Double? = nil,
        stops: [Stop] = [],
        startingAt: Date? = nil
    ) -> [(fix: CLLocation, along: Double)] {
        let end = min(to ?? totalDistance, totalDistance)
        let dt = 1 / hz
        var generator = SeededGenerator(seed: seed)
        var east = 0.0
        var north = 0.0
        var time = startingAt ?? startTime
        var along = from
        var pending = stops.sorted { $0.along < $1.along }.filter { $0.along >= from }
        var result: [(fix: CLLocation, along: Double)] = []

        func emit(_ position: Double, _ speed: Double) {
            if noiseMeters > 0 {
                east = 0.8 * east + 0.6 * noiseMeters * generator.gaussian()
                north = 0.8 * north + 0.6 * noiseMeters * generator.gaussian()
            }
            result.append((fix(at: position, speed: speed, time: time, jitter: (east, north)), position))
            time = time.addingTimeInterval(dt)
        }

        while true {
            if let stop = pending.first, along >= stop.along {
                pending.removeFirst()
                for _ in 0..<Int((stop.seconds * hz).rounded()) { emit(stop.along, 0) }
            }
            let speed = max(0.1, speedAt(along))
            emit(along, speed)
            if along >= end { break }
            var next = min(end, along + speed * dt)
            if let stop = pending.first, next > stop.along { next = stop.along }
            along = next
        }
        return result
    }

    /// Feed fixes to an engine, moving the clock to each fix's time first.
    @MainActor
    static func feed(_ fixes: [CLLocation], to engine: NavigationEngine, clock: ReplayClock, each: ((CLLocation) -> Void)? = nil) {
        for fix in fixes {
            clock.now = fix.timestamp
            engine.updateLocation(fix)
            each?(fix)
        }
    }

    /// Drive the whole route at a constant speed.
    @MainActor
    @discardableResult
    func drive(
        _ engine: NavigationEngine,
        clock: ReplayClock,
        speed: Double,
        from: Double = 0,
        to: Double? = nil,
        stops: [Stop] = [],
        each: ((CLLocation) -> Void)? = nil
    ) -> [CLLocation] {
        let all = fixes(speed: speed, from: from, to: to, stops: stops)
        Self.feed(all, to: engine, clock: clock, each: each)
        return all
    }

    /// An engine wired to a recording speech sink and a clock the replay controls.
    @MainActor
    static func makeEngine() -> (engine: NavigationEngine, speech: RecordingSpeech, clock: ReplayClock) {
        let speech = RecordingSpeech()
        let clock = ReplayClock()
        let engine = NavigationEngine(speech: speech, clock: { clock.now })
        return (engine, speech, clock)
    }
}

final class ReplayClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
}

/// Records every prompt guidance asks for, with the route position it was asked at.
@MainActor
final class RecordingSpeech: GuidanceSpeaking {

    struct Prompt {
        let along: Double?
        let priority: SpeechPriority
        let text: String
        let key: String?
    }

    var onPromptLost: ((String) -> Void)?
    var onSpeechResumed: (() -> Void)?
    var onPromptFinished: ((String) -> Void)?
    var onNextTurnWanted: ((TimeInterval) -> Void)?
    var nextPromptDue: (() -> TimeInterval?)?
    private(set) var prompts: [Prompt] = []
    private(set) var along: Double?
    private(set) var speed = 0.0
    private(set) var stopCount = 0
    private(set) var beginCount = 0
    /// One entry per ended drive: whether the sentence in progress was left to finish.
    private(set) var endings: [Bool] = []

    var texts: [String] { prompts.map(\.text) }

    func announce(_ request: SpeechRequest) {
        prompts.append(Prompt(along: along, priority: request.priority, text: request.text(at: along, speed: speed, leadIn: 0.2), key: request.key))
    }

    func noteProgress(along: Double, speed: Double) {
        self.along = along
        self.speed = speed
    }

    func guidanceBegan() {
        beginCount += 1
    }

    func guidanceEnded(finishingSentence: Bool) {
        endings.append(finishingSentence)
    }

    func stop() {
        stopCount += 1
    }

    func clear() {
        prompts.removeAll()
    }
}

extension SeededGenerator {
    mutating func gaussian() -> Double {
        let u1 = Double.random(in: Double.leastNonzeroMagnitude..<1, using: &self)
        let u2 = Double.random(in: 0..<1, using: &self)
        return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
    }
}

/// Invented geometry for tests: straight legs and arcs laid out from a start point in open desert.
enum TestGeometry {
    static let origin = CLLocationCoordinate2D(latitude: 35.0, longitude: -116.0)

    /// A path of straight legs, each `(bearing, meters)`, with a vertex every `spacing` meters.
    static func path(
        from start: CLLocationCoordinate2D = origin,
        legs: [(bearing: Double, meters: Double)],
        spacing: Double = 20
    ) -> [CLLocationCoordinate2D] {
        var points = [start]
        var cursor = start
        for leg in legs {
            let count = max(1, Int((leg.meters / spacing).rounded()))
            let step = leg.meters / Double(count)
            for _ in 0..<count {
                cursor = RouteGeometry.offsetCoordinate(cursor, distanceMeters: step, bearingDegrees: leg.bearing)
                points.append(cursor)
            }
        }
        return points
    }

    /// Points along a circular arc that starts at `start` heading `bearing` and turns through
    /// `degrees` (positive = right). The start point itself is not included.
    static func arc(
        from start: CLLocationCoordinate2D,
        bearing: Double,
        radius: Double,
        degrees: Double,
        points: Int
    ) -> [CLLocationCoordinate2D] {
        let side: Double = degrees >= 0 ? 90 : -90
        let center = RouteGeometry.offsetCoordinate(start, distanceMeters: radius, bearingDegrees: bearing + side)
        return (1...points).map { index in
            let swept = degrees * Double(index) / Double(points)
            return RouteGeometry.offsetCoordinate(center, distanceMeters: radius, bearingDegrees: bearing - side + swept)
        }
    }

    static func length(_ polyline: [CLLocationCoordinate2D]) -> Double {
        RouteGeometry.cumulativeDistances(polyline).last ?? 0
    }
}

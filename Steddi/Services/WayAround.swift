import CoreLocation
import Foundation

/// A stretch of a saved route the driver goes around, as at a closed corner, and the days they did.
struct WayAround: Codable, Equatable {
    static let askAfterDays = 3
    static let countedDays = 30
    static let samePlaceMeters: Double = 100
    /// A redraw starts only with the car this close to the way it went last time.
    static let onWayMeters: Double = 60

    var id = UUID()
    /// On the saved line, where the driver left it and came back.
    var leaveAlong: Double
    var rejoinAlong: Double
    var days: [Date]
    /// The way last driven, from the saved line back to it.
    var encodedLine: String
    var seconds: Double
    var wasAsked = false

    var line: [CLLocationCoordinate2D] { PolylineEncoder.decode(encodedLine, precision: 6) }

    func isSame(as other: WayAround) -> Bool {
        let mine = line, others = other.line
        guard let a = mine.first, let b = others.first, let c = mine.last, let d = others.last else { return false }
        return DriveGeometry.meters(a, b) <= Self.samePlaceMeters && DriveGeometry.meters(c, d) <= Self.samePlaceMeters
    }

    /// Whether the car, having just left the route, is on this way and going along it.
    func isBeingDriven(_ event: OffRouteEvent) -> Bool {
        let way = line
        guard way.count >= 2, RouteGeometry.distance(from: event.coordinate, toPolyline: way) <= Self.onWayMeters,
              let course = event.courseDegrees else { return false }
        let cumulative = RouteGeometry.cumulativeDistances(way)
        let along = RouteGeometry.alongDistance(of: event.coordinate, polyline: way, cumulative: cumulative)
        return RouteGeometry.bearing(
            atDistance: along, polyline: way, cumulative: cumulative, lookAheadMeters: 30
        ).map { RouteGeometry.angularDifference($0, course) <= 60 } ?? false
    }

    // MARK: - Counting

    /// What is known after one more finished drive.
    static func updated(
        _ known: [WayAround], with trace: WayAroundTrace, on date: Date, calendar: Calendar = .current
    ) -> [WayAround] {
        let today = calendar.startOfDay(for: date)
        let oldest = calendar.date(byAdding: .day, value: -countedDays, to: today) ?? .distantPast
        var new = trace.ways
        var result: [WayAround] = []
        for var way in known {
            if let index = new.firstIndex(where: way.isSame) {
                let latest = new.remove(at: index)
                way.leaveAlong = latest.leaveAlong
                way.rejoinAlong = latest.rejoinAlong
                way.encodedLine = latest.encodedLine
                way.seconds = latest.seconds
                if !way.days.contains(today) { way.days.append(today) }
            } else if trace.droveOldStretch(of: way) {
                continue
            }
            way.days.removeAll { $0 < oldest }
            if !way.days.isEmpty { result.append(way) }
        }
        return result + new.map {
            var way = $0
            way.days = [today]
            return way
        }
    }

    // MARK: - Putting it in the route

    struct Spliced {
        let polyline: [CLLocationCoordinate2D]
        let steps: [NavStep]
        let seconds: TimeInterval?
    }

    /// The saved route with this way in place of the stretch it goes around; from `car` on when given.
    func splice(
        into saved: [CLLocationCoordinate2D], steps: [NavStep], seconds total: TimeInterval?,
        from car: CLLocationCoordinate2D? = nil
    ) -> Spliced? {
        let margin = 30.0
        let cumulative = RouteGeometry.cumulativeDistances(saved)
        var way = line
        guard saved.count >= 2, way.count >= 2, let length = cumulative.last, rejoinAlong <= length else { return nil }
        var head = zip(saved, cumulative).filter { $0.1 < leaveAlong }.map { $0.0 }
        let tail = zip(saved, cumulative).filter { $0.1 > rejoinAlong }.map { $0.0 }
        var wayShare = 1.0
        if let car {
            let along = RouteGeometry.cumulativeDistances(way)
            let here = RouteGeometry.alongDistance(of: car, polyline: way, cumulative: along)
            wayShare = along.last.map { $0 > 0 ? 1 - here / $0 : 1 } ?? 1
            way = [car] + zip(way, along).filter { $0.1 > here + 5 }.map { $0.0 }
            head = []
        }
        let joined = head + way + tail
        let whole = RouteGeometry.cumulativeDistances(joined)
        guard joined.count >= 2, way.count >= 2 else { return nil }
        let wayStart = head.isEmpty ? 0 : whole[head.count]
        let wayEnd = whole[head.count + way.count - 1]

        let alongs = Self.alongs(of: steps, on: saved, cumulative)
        let before = zip(steps, alongs).enumerated().filter { item in
            car == nil && (item.offset == 0 || item.element.1 < leaveAlong - margin)
        }.map { $0.element.0 }
        let after = zip(steps, alongs).filter { $0.1 > rejoinAlong + margin || $0.1 >= length - margin }.map { $0.0 }
        // Built with a little of the route on both sides, so that the corners onto and off the way are in it.
        let first = max(0, wayStart - 60), last = min(whole[whole.count - 1], wayEnd + 60)
        var near = zip(joined, whole).filter { $0.1 > first && $0.1 < last }.map { $0.0 }
        if let point = RouteGeometry.coordinate(atDistance: first, polyline: joined, cumulative: whole) {
            near.insert(point, at: 0)
        }
        if let point = RouteGeometry.coordinate(atDistance: last, polyline: joined, cumulative: whole) {
            near.append(point)
        }
        let turns = CustomRouteBuilder.buildSteps(from: near).dropFirst().dropLast().filter {
            let along = RouteGeometry.alongDistance(of: $0.coordinate, polyline: joined, cumulative: whole)
            return along >= wayStart - margin && along <= wayEnd + margin
        }
        let kept = length > 0 ? ((head.isEmpty ? 0 : leaveAlong) + length - rejoinAlong) / length : 0
        return Spliced(
            polyline: joined, steps: Self.measured(before + turns + after, on: joined, whole),
            seconds: total.map { $0 * kept + seconds * wayShare }
        )
    }

    private static func alongs(
        of steps: [NavStep], on line: [CLLocationCoordinate2D], _ cumulative: [Double]
    ) -> [Double] {
        var reached = 0.0
        return steps.map { step in
            reached = RouteGeometry.alongDistance(
                of: step.coordinate, polyline: line, cumulative: cumulative,
                notBefore: reached, expected: reached + step.distance
            )?.along ?? reached
            return reached
        }
    }

    private static func measured(
        _ steps: [NavStep], on line: [CLLocationCoordinate2D], _ cumulative: [Double]
    ) -> [NavStep] {
        var last = 0.0
        return zip(steps, alongs(of: steps, on: line, cumulative)).map { step, along in
            let distance = along - last
            last = along
            return NavStep(
                instruction: step.instruction, distance: distance, coordinate: step.coordinate,
                maneuverSymbol: step.maneuverSymbol,
                duration: abs(distance - step.distance) < 5 ? step.duration : nil,
                kind: step.kind, side: step.side, roadAfter: step.roadAfter
            )
        }
    }
}

/// One finished drive held against the saved route it began on.
struct WayAroundTrace {
    /// Farther from the line than this is another street.
    static let offLineMeters: Double = 40
    /// A way around gets at least this far from the line; GPS scatter does not.
    static let clearlyOffMeters: Double = 60
    static let spacingMeters: Double = 20
    static let longestGapSeconds: TimeInterval = 60
    static let longestGapMeters: Double = 100

    private(set) var ways: [WayAround] = []
    /// How far along the route the car was seen on it.
    private var seen: [Double] = []

    /// - Parameter counts: false for a stretch, by its distances along the line, that Steddi itself went around.
    init(
        points: [GPSPoint], line: [CLLocationCoordinate2D],
        counts: (_ from: Double, _ to: Double) -> Bool = { _, _ in true }
    ) {
        guard line.count >= 2 else { return }
        let cumulative = RouteGeometry.cumulativeDistances(line)
        var sample: [GPSPoint] = []
        for point in points where point.horizontalAccuracy >= 0 && point.horizontalAccuracy <= 50 {
            if let last = sample.last,
               DriveGeometry.meters(last.coordinate, point.coordinate) < Self.spacingMeters { continue }
            sample.append(point)
        }

        var lastOn: (index: Int, along: Double)?
        var farthest = 0.0
        for (index, point) in sample.enumerated() {
            let along = lastOn?.along ?? 0
            guard let found = RouteGeometry.alongDistance(
                of: point.coordinate, polyline: line, cumulative: cumulative,
                notBefore: max(0, along - Self.offLineMeters), expected: along
            ) else { continue }
            guard found.perpendicular <= Self.offLineMeters else {
                farthest = max(farthest, found.perpendicular)
                continue
            }
            if let lastOn, farthest >= Self.clearlyOffMeters, found.along - lastOn.along >= Self.offLineMeters,
               let way = Self.way(
                   sample[lastOn.index...index], all: points, from: lastOn.along, to: found.along,
                   line: line, cumulative: cumulative
               ), counts(lastOn.along, found.along) {
                ways.append(way)
            }
            farthest = 0
            lastOn = (index, found.along)
            seen.append(found.along)
        }
    }

    func droveOldStretch(of way: WayAround) -> Bool {
        let near = seen.filter { $0 > way.leaveAlong - 30 && $0 < way.rejoinAlong + 30 }.sorted()
        // Steps longer than this were not driven on the line.
        let covered = zip(near, near.dropFirst()).map { $1 - $0 }.filter { $0 <= 60 }.reduce(0, +)
        return covered >= (way.rejoinAlong - way.leaveAlong) * 0.7
    }

    /// Nil with an errand or a hole in the recording on the way.
    private static func way(
        _ part: ArraySlice<GPSPoint>, all points: [GPSPoint], from leave: Double, to rejoin: Double,
        line: [CLLocationCoordinate2D], cumulative: [Double]
    ) -> WayAround? {
        guard part.count >= 3, let first = part.first, let last = part.last,
              let start = RouteGeometry.coordinate(atDistance: leave, polyline: line, cumulative: cumulative),
              let end = RouteGeometry.coordinate(atDistance: rejoin, polyline: line, cumulative: cumulative)
        else { return nil }
        let driven = points.filter { $0.timestamp >= first.timestamp && $0.timestamp <= last.timestamp }
        let seconds = last.timestamp.timeIntervalSince(first.timestamp)
        let hasGap = zip(driven, driven.dropFirst()).contains {
            $1.timestamp.timeIntervalSince($0.timestamp) > longestGapSeconds
                && DriveGeometry.meters($0.coordinate, $1.coordinate) > longestGapMeters
        }
        guard !hasGap, DriveRecord.movingDuration(of: driven) >= seconds - 1 else { return nil }
        let way = [start] + part.dropFirst().dropLast().map(\.coordinate) + [end]
        return WayAround(
            leaveAlong: leave, rejoinAlong: rejoin, days: [],
            encodedLine: PolylineEncoder.encode(way, precision: 6), seconds: seconds
        )
    }
}

/// The question after arriving: make the way around part of the route?
struct WayAroundOffer: Equatable {
    let routeID: UUID
    let wayID: UUID
    let destinationName: String
}

extension Route {
    var waysAround: [WayAround] {
        get { waysAroundData.flatMap { try? JSONDecoder().decode([WayAround].self, from: $0) } ?? [] }
        set { waysAroundData = newValue.isEmpty ? nil : try? JSONEncoder().encode(newValue) }
    }

    /// Swaps in only the stretch gone around. Its turns count as old, so the next look at the roads redoes them.
    func take(_ way: WayAround) -> Bool {
        let line = PolylineEncoder.decode(encodedPolyline, precision: 6)
        let steps = savedNavSteps ?? CustomRouteBuilder.buildSteps(from: line)
        guard let new = way.splice(into: line, steps: steps, seconds: typicalDurationSeconds) else { return false }
        let cumulative = RouteGeometry.cumulativeDistances(new.polyline)
        waysAround = waysAround.filter { $0.id != way.id }.map { other in
            var moved = other
            if let first = other.line.first, let last = other.line.last {
                moved.leaveAlong = RouteGeometry.alongDistance(of: first, polyline: new.polyline, cumulative: cumulative)
                moved.rejoinAlong = RouteGeometry.alongDistance(of: last, polyline: new.polyline, cumulative: cumulative)
            }
            return moved
        }
        encodedPolyline = PolylineEncoder.encode(new.polyline, precision: 6)
        encodedSteps = Self.encodeNavSteps(new.steps)
        distanceMeters = cumulative.last
        typicalDurationSeconds = new.seconds
        return true
    }
}

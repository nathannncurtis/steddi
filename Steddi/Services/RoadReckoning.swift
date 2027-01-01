import Foundation

/// Rebuilds where the car went between two fixes from how it turned and when it stood still.
enum RoadReckoning {
    typealias Tuning = RoadMatcher.Tuning

    struct Turn: Sendable {
        let time: Double
        let yaw: Double
        let isStopped: Bool
        let isSteady: Bool

        init(_ motion: RoadMotion) {
            time = motion.timestamp.timeIntervalSinceReferenceDate
            yaw = motion.yawDegrees
            isStopped = motion.isStopped
            isSteady = motion.isSteady
        }
    }

    static func wrap(_ degrees: Double) -> Double {
        let turned = (degrees + 180).truncatingRemainder(dividingBy: 360)
        return (turned < 0 ? turned + 360 : turned) - 180
    }

    /// What to add to the gyro's count of turning to get a compass heading, from the fixes on one
    /// side of a gap. Nil with fewer than two usable pairs of fixes.
    static func headingOffset(
        _ fixes: [RoadMatcher.Sample],
        pairs: Range<Int>,
        _ turns: [Turn],
        from start: Double,
        to end: Double,
        isBefore: Bool
    ) -> Double? {
        var start = start, end = end
        let handled = turns.filter { !$0.isSteady && $0.time >= start && $0.time <= end }.map(\.time)
        if isBefore, let last = handled.max() { start = last + 1 }
        if !isBefore, let first = handled.min() { end = first - 1 }

        var east = 0.0, north = 0.0
        var count = 0
        var j = 0
        for i in pairs where i >= 0 && i + 1 < fixes.count {
            let a = fixes[i], b = fixes[i + 1]
            guard let from = a.time, let to = b.time, from >= start, to <= end, a.quiet <= Tuning.gapSeconds,
                  a.point.distance(to: b.point) >= Tuning.minSpacing else { continue }
            let middle = (from + to) / 2
            while j + 1 < turns.count, turns[j + 1].time <= middle { j += 1 }
            guard j < turns.count, abs(turns[j].time - middle) <= 2 else { continue }
            let offset = (RoadNet.bearing(from: a.point, to: b.point) - turns[j].yaw) * .pi / 180
            east += sin(offset)
            north += cos(offset)
            count += 1
        }
        return count >= 2 ? atan2(east, north) * 180 / .pi : nil
    }

    /// Made-up fixes across a gap, each with a course and with its own doubt along and across that
    /// course. Nil when the motion does not cover the gap or the phone was moved more than once.
    static func fixes(
        from a: RoadMatcher.Sample,
        to b: RoadMatcher.Sample,
        before: Double?,
        after: Double?,
        _ turns: [Turn]
    ) -> [RoadMatcher.Sample]? {
        guard let begin = a.time, let finish = b.time else { return nil }
        let steps = turns.filter { $0.time >= begin && $0.time <= finish }
        guard steps.count >= 3, let first = steps.first, let last = steps.last,
              first.time <= begin + Tuning.reckonEdgeSeconds, last.time >= finish - Tuning.reckonEdgeSeconds,
              zip(steps, steps.dropFirst()).allSatisfy({ $1.time - $0.time <= Tuning.reckonEdgeSeconds }) else { return nil }

        var handled = 0
        var wasSteady = true
        for step in steps {
            if !step.isSteady, wasSteady { handled += 1 }
            wasSteady = step.isSteady
        }
        guard handled <= 1 else { return nil }

        var yaw = steps.map { $0.yaw - first.yaw }
        let span = last.time - first.time
        var isPoor = false
        if let before, let after {
            let drift = wrap(after - before)
            if handled == 1 {
                var isAfter = false
                for k in steps.indices {
                    if !steps[k].isSteady { isAfter = true }
                    if isAfter { yaw[k] += drift }
                }
            } else if abs(drift) <= Tuning.reckonDriftDegrees, span > 0 {
                for k in steps.indices { yaw[k] += drift * (steps[k].time - first.time) / span }
            } else {
                isPoor = true
            }
        } else if handled == 1 {
            return nil
        }
        let heading = before.map { $0 + first.yaw } ?? 0

        // Legs are stretches driven on one heading; each may have its own speed.
        var legs: [[Int]] = []
        var legStart: Double?
        for k in 1..<steps.count where !steps[k].isStopped {
            if legStart.map({ abs(wrap(yaw[k] - $0)) > Tuning.reckonLegDegrees }) ?? true {
                legs.append([])
                legStart = yaw[k]
            }
            legs[legs.count - 1].append(k)
        }
        func seconds(_ k: Int) -> Double { steps[k].time - steps[k - 1].time }
        func unit(_ k: Int) -> (x: Double, y: Double) {
            let radians = (heading + yaw[k]) * .pi / 180
            return (sin(radians) * seconds(k), cos(radians) * seconds(k))
        }
        let weights = legs.map { $0.reduce(0.0) { $0 + seconds($1) } }
        let moving = weights.reduce(0, +)
        guard moving >= 2 else { return nil }
        var spans = legs.map { leg -> (x: Double, y: Double) in
            leg.reduce(into: (x: 0.0, y: 0.0)) { sum, k in
                let step = unit(k)
                sum.x += step.x
                sum.y += step.y
            }
        }
        let whole = spans.reduce(into: (x: 0.0, y: 0.0)) { $0.x += $1.x; $0.y += $1.y }
        let chord = (x: b.point.x - a.point.x, y: b.point.y - a.point.y)
        let chordLength = (chord.x * chord.x + chord.y * chord.y).squareRoot()
        let wholeLength = (whole.x * whole.x + whole.y * whole.y).squareRoot()

        var turn = 0.0
        let seen = [a.speed, b.speed].compactMap { $0 }.filter { $0 > 0 }
        var speed = seen.isEmpty ? 10 : seen.reduce(0, +) / Double(seen.count)
        if wholeLength > Tuning.reckonLoopShare * moving, chordLength > 30 {
            speed = chordLength / wholeLength
            if before == nil { turn = wrap((atan2(chord.x, chord.y) - atan2(whole.x, whole.y)) * 180 / .pi) }
        } else if before == nil {
            // The chord is too short to show which way the car set off.
            guard let after else { return nil }
            turn = wrap(after + first.yaw)
        }
        guard speed >= Tuning.reckonMinSpeed, speed <= Tuning.maxSpeed else { return nil }
        let cosine = cos(turn * .pi / 180), sine = sin(turn * .pi / 180)
        func turned(_ v: (x: Double, y: Double)) -> (x: Double, y: Double) {
            (v.x * cosine + v.y * sine, -v.x * sine + v.y * cosine)
        }
        spans = spans.map(turned)

        // Speeds per leg that close the gap exactly while staying as near one speed as they can.
        var speeds = [Double](repeating: speed, count: legs.count)
        let restX = chord.x - speed * spans.reduce(0) { $0 + $1.x }
        let restY = chord.y - speed * spans.reduce(0) { $0 + $1.y }
        var m11 = 0.0, m12 = 0.0, m22 = 0.0
        for (leg, weight) in zip(spans, weights) where weight > 0 {
            m11 += leg.x * leg.x / weight
            m12 += leg.x * leg.y / weight
            m22 += leg.y * leg.y / weight
        }
        let determinant = m11 * m22 - m12 * m12
        if legs.count >= 2, determinant > Tuning.reckonSolveFloor * (m11 + m22) * (m11 + m22) {
            let mx = (m22 * restX - m12 * restY) / determinant, my = (m11 * restY - m12 * restX) / determinant
            for index in legs.indices where weights[index] > 0 {
                let solved = speed + (spans[index].x * mx + spans[index].y * my) / weights[index]
                speeds[index] = max(speed * Tuning.reckonSpeedLow, min(speed * Tuning.reckonSpeedHigh, solved))
            }
        }
        var speedAt = [Double?](repeating: nil, count: steps.count)
        for (leg, legSpeed) in zip(legs, speeds) {
            for k in leg { speedAt[k] = legSpeed }
        }

        var points = [a.point]
        var driven = [0.0]
        var moved = [0.0]
        for k in 1..<steps.count {
            guard let legSpeed = speedAt[k] else {
                points.append(points[k - 1])
                driven.append(driven[k - 1])
                moved.append(moved[k - 1])
                continue
            }
            let step = turned(unit(k))
            points.append(RoadNet.Point(x: points[k - 1].x + legSpeed * step.x, y: points[k - 1].y + legSpeed * step.y))
            driven.append(driven[k - 1] + legSpeed * seconds(k))
            moved.append(moved[k - 1] + seconds(k))
        }
        let total = driven[driven.count - 1], movedTotal = moved[moved.count - 1]
        guard total > 0, movedTotal > 0 else { return nil }
        let missX = b.point.x - points[points.count - 1].x, missY = b.point.y - points[points.count - 1].y
        if (missX * missX + missY * missY).squareRoot() > Tuning.reckonMissShare * max(total, 1) { isPoor = true }

        var out: [RoadMatcher.Sample] = []
        var lastPlaced = 0.0
        let doubt = isPoor ? 1.5 : 1.0
        let ends = max(a.accuracy, b.accuracy)
        for k in 1..<(steps.count - 1) {
            guard let legSpeed = speedAt[k], driven[k] - lastPlaced >= Tuning.reckonSpacing,
                  total - driven[k] >= Tuning.reckonSpacing / 2 else { continue }
            lastPlaced = driven[k]
            let near = min(driven[k], total - driven[k])
            let share = moved[k] / movedTotal
            var sample = RoadMatcher.Sample(
                index: -1,
                point: RoadNet.Point(x: points[k].x + missX * share, y: points[k].y + missY * share),
                accuracy: min(Tuning.reckonAlongMax, max(ends, Tuning.reckonAlongBase) + Tuning.reckonAlongShare * near) * doubt,
                time: steps[k].time,
                speed: legSpeed,
                course: RouteGeometry.normalizeBearing(heading + yaw[k] + turn)
            )
            sample.isReckoned = true
            sample.cross = min(Tuning.reckonCrossMax, max(ends, Tuning.reckonCrossBase) + Tuning.reckonCrossShare * near) * doubt
            out.append(sample)
        }
        return out
    }

    /// How far a place lies from a reckoned fix, along its course and across it.
    static func offsets(of sample: RoadMatcher.Sample, to point: RoadNet.Point) -> (along: Double, across: Double) {
        let radians = (sample.course ?? 0) * .pi / 180
        let dx = point.x - sample.point.x, dy = point.y - sample.point.y
        return (dx * sin(radians) + dy * cos(radians), dx * cos(radians) - dy * sin(radians))
    }
}

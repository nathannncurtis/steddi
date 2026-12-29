import Foundation
import CoreLocation

/// One continuous stretch of a route inside a zone, in meters along the route.
struct ZoneVisit: Sendable, Equatable {
    let start: Double
    let end: Double
    let metersInside: Double
    let nearestMeters: Double
}

/// A zone's geometry projected onto a local plane, ready to measure routes against.
struct ZoneShape: Sendable {
    /// A route follows a corridor once it runs along it for this far.
    static let minimumRunMeters = 75.0
    private static let maximumRunAngle = 35.0 * Double.pi / 180
    private static let corridorSampleMeters = 10.0

    private enum Outline: Sendable {
        case circle(center: PlanePoint, radius: Double)
        case polygon([PlanePoint])
        case corridor([PlanePoint], buffer: Double)
    }

    private struct Piece {
        let from: Double
        let to: Double
        let aligned: Bool
        let nearest: Double
    }

    private let outline: Outline
    private let plane: LocalPlane
    private let low: PlanePoint
    private let high: PlanePoint

    init?(_ geometry: ZoneGeometry) {
        let margin: Double
        let points: [PlanePoint]
        switch geometry {
        case .circle(let center, let radiusMeters):
            guard CLLocationCoordinate2DIsValid(center), radiusMeters > 0 else { return nil }
            plane = LocalPlane(origin: center)
            points = [plane.point(center)]
            outline = .circle(center: points[0], radius: radiusMeters)
            margin = radiusMeters
        case .corridor(let encodedPolyline, let bufferMeters):
            guard let line = PolylineEncoder.decodeValidated(encodedPolyline, precision: 6),
                  line.count >= 2 else { return nil }
            let local = LocalPlane(origin: line[0])
            plane = local
            points = line.map { local.point($0) }
            outline = .corridor(points, buffer: bufferMeters)
            margin = bufferMeters
        case .polygon(let encodedPolyline):
            guard let ring = PolylineEncoder.decodeValidated(encodedPolyline, precision: 6),
                  ring.count >= 3 else { return nil }
            let local = LocalPlane(origin: ring[0])
            plane = local
            points = ring.map { local.point($0) }
            outline = .polygon(points)
            margin = 0
        }
        let xs = points.map(\.x)
        let ys = points.map(\.y)
        low = PlanePoint(x: (xs.min() ?? 0) - margin, y: (ys.min() ?? 0) - margin)
        high = PlanePoint(x: (xs.max() ?? 0) + margin, y: (ys.max() ?? 0) + margin)
    }

    func contains(_ coordinate: CLLocationCoordinate2D) -> Bool {
        let p = plane.point(coordinate)
        switch outline {
        case .circle(let center, let radius):
            return (p - center).length <= radius
        case .polygon(let ring):
            return Self.contains(p, ring: ring)
        case .corridor(let line, let buffer):
            return zip(line, line.dropFirst()).contains { Self.distance(p, $0, $1) <= buffer }
        }
    }

    /// Stretches of `route` that count as driving through the zone. A corridor counts
    /// only where the route runs along it, so a road that crosses it is allowed.
    func visits(
        by route: [CLLocationCoordinate2D],
        minimumRunMeters: Double = Self.minimumRunMeters
    ) -> [ZoneVisit] {
        guard route.count >= 2 else {
            guard let only = route.first, contains(only) else { return [] }
            if case .corridor = outline { return [] }
            return [ZoneVisit(start: 0, end: 0, metersInside: 0, nearestMeters: 0)]
        }

        var mergeGap = 1.0
        var requiredRun: Double?
        if case .corridor(let line, let buffer) = outline {
            let length = zip(line, line.dropFirst()).reduce(0.0) { $0 + ($1.1 - $1.0).length }
            mergeGap = max(buffer, 1)
            requiredRun = min(minimumRunMeters, length / 2)
        }

        let cumulative = RouteGeometry.cumulativeDistances(route)
        let points = route.map { plane.point($0) }
        var visits: [ZoneVisit] = []
        var open: (start: Double, end: Double, inside: Double, run: Double, nearest: Double)?

        func close() {
            guard let visit = open else { return }
            open = nil
            if let requiredRun, visit.run <= 0 || visit.run < requiredRun { return }
            visits.append(ZoneVisit(
                start: visit.start,
                end: visit.end,
                metersInside: requiredRun == nil ? visit.inside : visit.run,
                nearestMeters: visit.nearest
            ))
        }

        for i in 0..<(points.count - 1) {
            let length = cumulative[i + 1] - cumulative[i]
            guard length > 0, reaches(points[i], points[i + 1]) else { continue }
            for piece in pieces(from: points[i], to: points[i + 1]) {
                let start = cumulative[i] + piece.from * length
                let end = cumulative[i] + piece.to * length
                if let current = open, start - current.end > mergeGap { close() }
                var visit = open ?? (start: start, end: end, inside: 0, run: 0, nearest: piece.nearest)
                visit.end = end
                visit.inside += end - start
                if piece.aligned { visit.run += end - start }
                visit.nearest = min(visit.nearest, piece.nearest)
                open = visit
            }
        }
        close()
        return visits
    }

    /// Points that pass the zone on the left and right of a visit, `margin` meters clear of it.
    func passingPoints(
        around visit: ZoneVisit,
        on route: [CLLocationCoordinate2D],
        margin: Double
    ) -> [CLLocationCoordinate2D] {
        let cumulative = RouteGeometry.cumulativeDistances(route)
        guard let middle = RouteGeometry.coordinate(
                  atDistance: (visit.start + visit.end) / 2, polyline: route, cumulative: cumulative),
              let entry = RouteGeometry.coordinate(
                  atDistance: visit.start, polyline: route, cumulative: cumulative),
              let exit = RouteGeometry.coordinate(
                  atDistance: visit.end, polyline: route, cumulative: cumulative) else { return [] }

        let center = plane.point(middle)
        var along = plane.point(exit) - plane.point(entry)
        if along.length < 1 {
            guard let bearing = RouteGeometry.bearing(
                atDistance: visit.start, polyline: route, cumulative: cumulative) else { return [] }
            let radians = bearing * .pi / 180
            along = PlanePoint(x: sin(radians), y: cos(radians))
        }
        let axis = PlanePoint(x: along.x / along.length, y: along.y / along.length)
        let left = PlanePoint(x: -axis.y, y: axis.x)

        var reachLeft = 0.0
        var reachRight = 0.0
        func extend(_ lateral: Double, _ radius: Double) {
            reachLeft = max(reachLeft, lateral + radius)
            reachRight = max(reachRight, radius - lateral)
        }
        switch outline {
        case .circle(let circleCenter, let radius):
            extend((circleCenter - center).dot(left), radius)
        case .polygon(let ring):
            for vertex in ring { extend((vertex - center).dot(left), 0) }
        case .corridor(let line, let buffer):
            extend(0, buffer)
            let halfVisit = (visit.end - visit.start) / 2
            for vertex in line where abs((vertex - center).dot(axis)) <= halfVisit {
                extend((vertex - center).dot(left), buffer)
            }
        }
        return [
            plane.coordinate(center + left * (reachLeft + margin)),
            plane.coordinate(center - left * (reachRight + margin)),
        ]
    }

    // MARK: - Segment tests

    private func reaches(_ a: PlanePoint, _ b: PlanePoint) -> Bool {
        max(a.x, b.x) >= low.x && min(a.x, b.x) <= high.x
            && max(a.y, b.y) >= low.y && min(a.y, b.y) <= high.y
    }

    private func pieces(from a: PlanePoint, to b: PlanePoint) -> [Piece] {
        switch outline {
        case .circle(let center, let radius):
            return Self.circlePieces(a, b, center: center, radius: radius)
        case .polygon(let ring):
            return Self.polygonPieces(a, b, ring: ring)
        case .corridor(let line, let buffer):
            return corridorPieces(a, b, line: line, buffer: buffer)
        }
    }

    private static func circlePieces(
        _ a: PlanePoint, _ b: PlanePoint, center: PlanePoint, radius: Double
    ) -> [Piece] {
        let d = b - a
        let f = a - center
        let squared = d.dot(d)
        guard squared > 0 else { return [] }
        let half = f.dot(d)
        let discriminant = half * half - squared * (f.dot(f) - radius * radius)
        guard discriminant >= 0 else { return [] }
        let root = discriminant.squareRoot()
        let from = max(0, (-half - root) / squared)
        let to = min(1, (-half + root) / squared)
        guard from <= to else { return [] }
        return [Piece(from: from, to: to, aligned: true, nearest: 0)]
    }

    private static func polygonPieces(_ a: PlanePoint, _ b: PlanePoint, ring: [PlanePoint]) -> [Piece] {
        let d = b - a
        var cuts = [0.0, 1.0]
        var previous = ring[ring.count - 1]
        for vertex in ring {
            let edge = vertex - previous
            let denominator = d.cross(edge)
            if denominator != 0 {
                let offset = previous - a
                let t = offset.cross(edge) / denominator
                let u = offset.cross(d) / denominator
                if t > 0, t < 1, u >= 0, u <= 1 { cuts.append(t) }
            }
            previous = vertex
        }
        cuts.sort()
        return zip(cuts, cuts.dropFirst()).compactMap { from, to in
            guard to > from, contains(a + d * ((from + to) / 2), ring: ring) else { return nil }
            return Piece(from: from, to: to, aligned: true, nearest: 0)
        }
    }

    private func corridorPieces(
        _ a: PlanePoint, _ b: PlanePoint, line: [PlanePoint], buffer: Double
    ) -> [Piece] {
        let d = b - a
        let length = d.length
        guard length > 0 else { return [] }
        let count = max(1, Int((length / Self.corridorSampleMeters).rounded(.up)))
        let limit = sin(Self.maximumRunAngle)
        var result: [Piece] = []
        for k in 0..<count {
            let p = a + d * ((Double(k) + 0.5) / Double(count))
            guard reaches(p, p) else { continue }
            var nearest = Double.greatestFiniteMagnitude
            var aligned = false
            for (start, end) in zip(line, line.dropFirst()) {
                let distance = Self.distance(p, start, end)
                guard distance <= buffer else { continue }
                nearest = min(nearest, distance)
                let edge = end - start
                if edge.length > 0, abs(d.cross(edge)) <= limit * length * edge.length { aligned = true }
            }
            guard nearest <= buffer else { continue }
            result.append(Piece(
                from: Double(k) / Double(count),
                to: Double(k + 1) / Double(count),
                aligned: aligned,
                nearest: nearest
            ))
        }
        return result
    }

    private static func contains(_ p: PlanePoint, ring: [PlanePoint]) -> Bool {
        var inside = false
        var previous = ring[ring.count - 1]
        for vertex in ring {
            if (vertex.y > p.y) != (previous.y > p.y),
               p.x < (previous.x - vertex.x) * (p.y - vertex.y) / (previous.y - vertex.y) + vertex.x {
                inside.toggle()
            }
            previous = vertex
        }
        return inside
    }

    private static func distance(_ p: PlanePoint, _ a: PlanePoint, _ b: PlanePoint) -> Double {
        let d = b - a
        let squared = d.dot(d)
        guard squared > 0 else { return (p - a).length }
        let t = max(0, min(1, (p - a).dot(d) / squared))
        return (p - (a + d * t)).length
    }
}

/// Meters east and north of a local origin.
private struct PlanePoint: Sendable {
    let x: Double
    let y: Double

    var length: Double { (x * x + y * y).squareRoot() }
    func dot(_ other: PlanePoint) -> Double { x * other.x + y * other.y }
    func cross(_ other: PlanePoint) -> Double { x * other.y - y * other.x }

    static func + (a: PlanePoint, b: PlanePoint) -> PlanePoint { PlanePoint(x: a.x + b.x, y: a.y + b.y) }
    static func - (a: PlanePoint, b: PlanePoint) -> PlanePoint { PlanePoint(x: a.x - b.x, y: a.y - b.y) }
    static func * (a: PlanePoint, k: Double) -> PlanePoint { PlanePoint(x: a.x * k, y: a.y * k) }
}

private struct LocalPlane: Sendable {
    private static let metersPerDegree = 6_371_000.0 * Double.pi / 180

    let origin: CLLocationCoordinate2D
    private let metersPerLongitude: Double

    init(origin: CLLocationCoordinate2D) {
        self.origin = origin
        metersPerLongitude = Self.metersPerDegree * max(cos(origin.latitude * .pi / 180), 0.01)
    }

    func point(_ c: CLLocationCoordinate2D) -> PlanePoint {
        PlanePoint(
            x: (c.longitude - origin.longitude).remainder(dividingBy: 360) * metersPerLongitude,
            y: (c.latitude - origin.latitude) * Self.metersPerDegree
        )
    }

    func coordinate(_ p: PlanePoint) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(
            latitude: origin.latitude + p.y / Self.metersPerDegree,
            longitude: origin.longitude + p.x / metersPerLongitude
        )
    }
}

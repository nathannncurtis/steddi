import Foundation
import CoreLocation

/// Decides whether a line or a recorded drive really runs between a commute's two places.
enum CommuteRouteCheck {
    /// Wider than `endRadius`: the first good GPS fix often comes well after leaving a garage.
    static let startRadius: CLLocationDistance = 1500
    static let endRadius: CLLocationDistance = 500
    static let minimumPoints = 20

    enum Verdict: Equatable {
        case complete
        case tooShort
        case startsElsewhere(place: String)
        case endsShort(place: String, meters: Double)
    }

    static func direction(
        from first: CLLocationCoordinate2D,
        to last: CLLocationCoordinate2D,
        commute: Commute
    ) -> CommuteDirection? {
        guard let origin = commute.origin?.coordinate, let destination = commute.destination?.coordinate else { return nil }
        let outbound = gap(first, origin, last, destination)
        let inbound = gap(first, destination, last, origin)
        switch (outbound, inbound) {
        case let (out?, back?): return out <= back ? .originToDestination : .destinationToOrigin
        case (_?, nil): return .originToDestination
        case (nil, _?): return .destinationToOrigin
        case (nil, nil): return nil
        }
    }

    /// Which way a stored drive went. Tries each target, since recording may have run on after arrival.
    static func direction(of points: [GPSPoint], commute: Commute) -> CommuteDirection? {
        [CommuteDirection.originToDestination, .destinationToOrigin].first { way in
            let drive = trimmed(points, target: commute.targetPlace(for: way)?.coordinate)
            guard let first = drive.first, let last = drive.last else { return false }
            return direction(from: first.coordinate, to: last.coordinate, commute: commute) == way
        }
    }

    /// Falls back to the end the drive left from, so an unfinished drive is still explained in the right direction.
    static func likelyDirection(of points: [GPSPoint], commute: Commute) -> CommuteDirection? {
        if let driven = direction(of: points, commute: commute) { return driven }
        guard let first = points.first?.coordinate,
              let origin = commute.origin?.coordinate, let destination = commute.destination?.coordinate else { return nil }
        let nearOrigin = RouteGeometry.haversineDistance(from: first, to: origin)
            <= RouteGeometry.haversineDistance(from: first, to: destination)
        return nearOrigin ? .originToDestination : .destinationToOrigin
    }

    static func verdict(points: [GPSPoint], commute: Commute, direction: CommuteDirection) -> Verdict {
        guard points.count >= minimumPoints, let first = points.first, let last = points.last else { return .tooShort }
        return verdict(from: first.coordinate, to: last.coordinate, commute: commute, direction: direction)
    }

    /// A line whose places are missing cannot be judged, so it passes.
    static func verdict(
        from first: CLLocationCoordinate2D,
        to last: CLLocationCoordinate2D,
        commute: Commute,
        direction: CommuteDirection
    ) -> Verdict {
        guard let start = commute.startPlace(for: direction), let target = commute.targetPlace(for: direction) else { return .complete }
        let short = RouteGeometry.haversineDistance(from: last, to: target.coordinate)
        if short > endRadius { return .endsShort(place: target.name, meters: short) }
        if RouteGeometry.haversineDistance(from: first, to: start.coordinate) > startRadius {
            return .startsElsewhere(place: start.name)
        }
        return .complete
    }

    static func fits(_ route: Route, commute: Commute) -> Bool {
        guard let ends = lineEnds(route.encodedPolyline) else { return true }
        return verdict(from: ends.first, to: ends.last, commute: commute, direction: route.direction) == .complete
    }

    /// Cuts the wait before pulling away and whatever was recorded after reaching the target.
    static func trimmed(_ points: [GPSPoint], target: CLLocationCoordinate2D?) -> [GPSPoint] {
        guard let first = points.first else { return points }
        let departure = points.firstIndex {
            RouteGeometry.haversineDistance(from: first.coordinate, to: $0.coordinate) > 25
        } ?? 0
        var kept = Array(points[max(0, departure - 1)...])

        guard let target else { return kept }
        let distances = kept.map { RouteGeometry.haversineDistance(from: $0.coordinate, to: target) }
        guard let lastNear = distances.lastIndex(where: { $0 <= endRadius }) else { return kept }
        var visitStart = lastNear
        while visitStart > 0, distances[visitStart - 1] <= endRadius { visitStart -= 1 }
        let closest = (visitStart...lastNear).min { distances[$0] < distances[$1] } ?? lastNear
        kept.removeSubrange((closest + 1)...)
        return kept
    }

    /// True when at least a tenth of the drive ran more than 75 m from every one of the lines.
    static func differs(_ points: [GPSPoint], from lines: [[CLLocationCoordinate2D]]) -> Bool {
        differs(points.map(\.coordinate), from: lines)
    }

    static func differs(_ drive: [CLLocationCoordinate2D], from lines: [[CLLocationCoordinate2D]]) -> Bool {
        let lines = lines.filter { $0.count >= 2 }
        guard !lines.isEmpty, !drive.isEmpty else { return true }
        let step = max(1, drive.count / 100)
        let sample = stride(from: 0, to: drive.count, by: step).map { drive[$0] }
        let away = sample.filter { point in lines.allSatisfy { distance(from: point, to: $0) > 75 } }.count
        return Double(away) >= Double(sample.count) * 0.1
    }

    /// Whether a finished drive is worth offering as the commute's route.
    static func shouldOfferSave(points: [GPSPoint], commute: Commute, direction: CommuteDirection) -> Bool {
        let drive = trimmed(points, target: commute.targetPlace(for: direction)?.coordinate)
        guard verdict(points: drive, commute: commute, direction: direction) == .complete else { return false }
        return differs(
            drive, from: commute.drivableRoutes(for: direction).map { PolylineEncoder.decode($0.encodedPolyline, precision: 6) }
        )
    }

    static func canBecomeRoute(_ drive: DriveRecord) -> Bool {
        guard drive.completed == true, let commute = drive.associatedCommute, !commute.needsPlace,
              let direction = drive.direction else { return false }
        return shouldOfferSave(points: drive.rawGPSPoints, commute: commute, direction: direction)
    }

    static func distance(from point: CLLocationCoordinate2D, to line: [CLLocationCoordinate2D]) -> Double {
        var best = Double.greatestFiniteMagnitude
        for i in 0..<max(0, line.count - 1) {
            best = min(best, RouteGeometry.projectOntoSegment(point: point, segStart: line[i], segEnd: line[i + 1]).distance)
        }
        return best
    }

    // MARK: - Private

    private static func gap(
        _ first: CLLocationCoordinate2D, _ start: CLLocationCoordinate2D,
        _ last: CLLocationCoordinate2D, _ end: CLLocationCoordinate2D
    ) -> Double? {
        let atStart = RouteGeometry.haversineDistance(from: first, to: start)
        let atEnd = RouteGeometry.haversineDistance(from: last, to: end)
        return atStart <= startRadius && atEnd <= endRadius ? atStart + atEnd : nil
    }

    private final class LineEnds {
        let first: CLLocationCoordinate2D
        let last: CLLocationCoordinate2D
        init(first: CLLocationCoordinate2D, last: CLLocationCoordinate2D) {
            self.first = first
            self.last = last
        }
    }

    /// View bodies ask for the preferred route on every render, so decoded ends are kept.
    private static let endsCache = NSCache<NSString, LineEnds>()

    private static func lineEnds(_ encoded: String) -> LineEnds? {
        let key = encoded as NSString
        if let cached = endsCache.object(forKey: key) { return cached }
        let line = PolylineEncoder.decode(encoded, precision: 6)
        guard line.count >= 2, let first = line.first, let last = line.last else { return nil }
        let ends = LineEnds(first: first, last: last)
        endsCache.setObject(ends, forKey: key)
        return ends
    }
}

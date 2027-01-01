import Foundation
import CoreLocation
import SwiftData

enum RecordedRouteSaver {
    struct Refused: Error, Equatable {
        let verdict: CommuteRouteCheck.Verdict
    }

    /// Part of the line is a guess and the driver has not said it is right.
    struct Unconfirmed: Error {}

    /// Saves a drive as the commute's preferred route and marks the stored drive as used.
    @discardableResult
    static func save(
        _ matched: MatchedRoute,
        points: [GPSPoint],
        commute: Commute?,
        direction: CommuteDirection?,
        name: String?,
        drive: DriveRecord? = nil,
        lineConfirmed: Bool = false,
        in context: ModelContext
    ) throws -> Route {
        guard lineConfirmed || !matched.needsConfirmation else { throw Unconfirmed() }
        let direction = direction ?? .originToDestination
        let trimmed = CommuteRouteCheck.trimmed(points, target: commute?.targetPlace(for: direction)?.coordinate)
        if let commute {
            var verdict = CommuteRouteCheck.verdict(points: trimmed, commute: commute, direction: direction)
            if verdict == .complete, let first = matched.coordinates.first, let last = matched.coordinates.last {
                verdict = CommuteRouteCheck.verdict(from: first, to: last, commute: commute, direction: direction)
            }
            guard verdict == .complete else { throw Refused(verdict: verdict) }
        }

        let record = try drive ?? storedDrive(startingWith: points, in: context) ?? newRecord(points, in: context)
        let seconds = DriveRecord.movingDuration(of: trimmed)
        let route = Route(
            rank: 0,
            encodedPolyline: matched.encodedPolyline,
            name: name,
            distanceMeters: matched.distanceMeters,
            typicalDurationSeconds: seconds > 0 ? seconds : nil,
            source: .recorded,
            direction: direction
        )
        if matched.steps.count >= 2 { route.encodedSteps = Route.encodeSteps(matched.steps) }
        context.insert(route)

        let others = commute?.orderedRoutes(for: direction) ?? []
        if let commute {
            for existing in others { existing.rank += 1 }
            route.commute = commute
            if commute.routes == nil { commute.routes = [] }
            commute.routes?.append(route)
            RouteNames.refresh(commute, direction)
        }

        record.matchedPolyline = matched.encodedPolyline
        record.wasConverted = true
        if record.associatedCommute == nil { record.associatedCommute = commute }
        let previousRouteID = record.routeID
        record.recordOutcome(
            commute: commute, direction: commute == nil ? nil : direction, routeID: route.id, arrived: true,
            place: record.placeName.map { DrivePlace(name: $0) }
        )

        do {
            try context.save()
        } catch {
            for existing in others { existing.rank -= 1 }
            commute?.routes?.removeAll { $0.id == route.id }
            context.delete(route)
            record.routeID = previousRouteID
            record.matchedPolyline = nil
            record.wasConverted = false
            throw error
        }
        return route
    }

    private static func storedDrive(startingWith points: [GPSPoint], in context: ModelContext) throws -> DriveRecord? {
        guard let start = points.first?.timestamp else { return nil }
        return try context.fetch(FetchDescriptor<DriveRecord>(predicate: #Predicate { $0.startedAt == start })).first
    }

    private static func newRecord(_ points: [GPSPoint], in context: ModelContext) -> DriveRecord {
        let record = DriveRecord(startedAt: points.first?.timestamp ?? Date())
        record.rawGPSPoints = points
        record.endedAt = points.last?.timestamp ?? Date()
        record.finalizeSummary()
        context.insert(record)
        return record
    }
}

/// Why a drive cannot become a saved route, in words for the driver.
enum RecordedRouteProblem: Equatable {
    case incomplete(CommuteRouteCheck.Verdict)
    case serverUnavailable
    case unmatched

    init?(points: [GPSPoint], commute: Commute?, direction: CommuteDirection?) {
        let verdict: CommuteRouteCheck.Verdict
        if let commute, let direction {
            verdict = CommuteRouteCheck.verdict(points: points, commute: commute, direction: direction)
        } else {
            verdict = points.count < CommuteRouteCheck.minimumPoints ? .tooShort : .complete
        }
        guard verdict != .complete else { return nil }
        self = .incomplete(verdict)
    }

    init(_ error: Error) {
        switch error as? MapMatchingError {
        case .insufficientPoints: self = .incomplete(.tooShort)
        case .serverUnavailable: self = .serverUnavailable
        default: self = .unmatched
        }
    }

    var canRetry: Bool { self == .serverUnavailable }

    var title: String {
        switch self {
        case .incomplete(.endsShort(let place, _)): return "This drive ended before \(place)"
        case .incomplete(.startsElsewhere(let place)): return "This drive didn't start near \(place)"
        case .incomplete: return "Not enough GPS to save this drive"
        case .serverUnavailable: return "Couldn't reach the route service"
        case .unmatched: return "Couldn't match this drive to roads"
        }
    }

    var detail: String {
        switch self {
        case .incomplete(.endsShort(_, let meters)):
            return "It stopped \(MeasurementUnit.current.formatNavDistance(meters: meters)) short. A saved route has to go all the way."
        case .incomplete(.startsElsewhere):
            return "A saved route has to run between the commute's two places."
        case .incomplete:
            return "Drive the whole commute once with navigation running, or plan it on the map."
        case .serverUnavailable:
            return "Your drive is safe. Check your connection and try again."
        case .unmatched:
            return "Some of it ran on roads the map doesn't have. You can plan the route on the map instead."
        }
    }
}

extension MatchedRoute {
    /// A line with an uncertain part becomes the driver's route only after they confirm it.
    var needsConfirmation: Bool { coverageNote != nil }

    /// Tells the driver which part of the line is an estimate, or nil when GPS covers all of it.
    var coverageNote: String? {
        let units = MeasurementUnit.current
        if gapMeters > 0 {
            return "GPS dropped out for \(units.formatNavDistance(meters: gapMeters)). Check that part of the line."
        }
        if unmatchedMeters > 100 {
            return "\(units.formatNavDistance(meters: unmatchedMeters)) didn't line up with mapped roads. Check the line before saving."
        }
        return nil
    }
}

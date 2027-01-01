import Foundation
import SwiftData
import CoreLocation

/// Works out the numbers of drives stored under older rules again, from their recordings. Off the main
/// thread: each recording is read whole.
enum DriveRecount {
    static let batchSize = 50
    /// Trips were logged when a drive began, and older drives were stamped when they were saved.
    static let tripLookback: TimeInterval = 5 * 3600

    @discardableResult
    static func run(_ container: ModelContainer) -> Int {
        var total = 0
        while true {
            // A context of its own for each batch, so the recordings already read can go.
            let done = batch(ModelContext(container))
            total += done
            if done < batchSize { return total }
        }
    }

    private static func batch(_ context: ModelContext) -> Int {
        let version = DriveRecord.currentSummaryVersion
        var descriptor = FetchDescriptor<DriveRecord>(
            predicate: #Predicate { $0.endedAt != nil && ($0.summaryVersion ?? 0) < version },
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        descriptor.fetchLimit = batchSize
        guard let old = try? context.fetch(descriptor), !old.isEmpty else { return 0 }
        let places = (try? context.fetch(FetchDescriptor<PinnedLocation>())) ?? []
        for record in old { recount(record, places: places, context: context) }
        do {
            try context.save()
        } catch {
            return 0
        }
        return old.count
    }

    private static func recount(_ record: DriveRecord, places: [PinnedLocation], context: ModelContext) {
        if record.totalDurationSeconds == nil { record.finalizeSummary() }
        let commute = record.associatedCommute
        if record.directionRaw == nil, let commute {
            record.directionRaw = loggedDirection(of: record, commute: commute, context: context)?.rawValue
                ?? CommuteRouteCheck.likelyDirection(of: record.rawGPSPoints, commute: commute)?.rawValue
        }
        let points = record.rawGPSPoints
        guard points.count >= 2, let first = points.first, let last = points.last else {
            record.placeName = record.placeName
                ?? record.direction.flatMap { commute?.targetPlace(for: $0)?.name }
            record.summaryVersion = DriveRecord.currentSummaryVersion
            return
        }
        if record.startedAt.timeIntervalSince(first.timestamp) > 60 { record.startedAt = first.timestamp }

        var place = record.placeName.map { DrivePlace(name: $0) }
        if place == nil, commute == nil {
            let near = places
                .map { (place: $0, meters: RouteGeometry.haversineDistance(from: $0.coordinate, to: last.coordinate)) }
                .filter { $0.meters <= CommuteEditing.samePlaceMeters }
                .min { $0.meters < $1.meters }
            place = near.map { DrivePlace(name: $0.place.name) }
        }
        record.recordOutcome(
            commute: commute, direction: record.direction, routeID: record.routeID,
            arrived: record.completed == true, place: place
        )
    }

    private static func loggedDirection(
        of record: DriveRecord, commute: Commute, context: ModelContext
    ) -> CommuteDirection? {
        let from = record.startedAt.addingTimeInterval(-tripLookback)
        let to = record.startedAt.addingTimeInterval(60)
        let trips = (try? context.fetch(FetchDescriptor<CommuteTrip>(
            predicate: #Predicate { $0.timestamp >= from && $0.timestamp <= to },
            sortBy: [SortDescriptor(\.timestamp)]
        ))) ?? []
        return trips.last { $0.commute?.id == commute.id }?.direction
    }
}

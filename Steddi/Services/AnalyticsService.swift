import Foundation
import SwiftData
import CoreLocation
import os

private let analyticsLog = Logger(subsystem: "to.nathancurtis.steddi", category: "Analytics")

// MARK: - Time Window

/// Analytics time range. Picker order matches `allCases`.
enum AnalyticsTimeWindow: String, CaseIterable, Identifiable {
    case fourWeeks
    case threeMonths
    case oneYear
    case all

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fourWeeks: return "4W"
        case .threeMonths: return "3M"
        case .oneYear: return "1Y"
        case .all: return "All"
        }
    }

    /// "the last 4 weeks"; nil for everything.
    var spokenName: String? {
        switch self {
        case .fourWeeks: return "the last 4 weeks"
        case .threeMonths: return "the last 3 months"
        case .oneYear: return "the last year"
        case .all: return nil
        }
    }

    /// The traffic chart's bars: a year of days would be too thin to read.
    var chartUnit: Calendar.Component {
        switch self {
        case .fourWeeks, .threeMonths: return .day
        case .oneYear, .all: return .weekOfYear
        }
    }

    /// Inclusive lower bound for the window, or nil for `.all`.
    func startDate(now: Date = Date(), calendar: Calendar = .current) -> Date? {
        switch self {
        case .fourWeeks: return calendar.date(byAdding: .day, value: -28, to: now)
        case .threeMonths: return calendar.date(byAdding: .month, value: -3, to: now)
        case .oneYear: return calendar.date(byAdding: .year, value: -1, to: now)
        case .all: return nil
        }
    }
}

// MARK: - Value Types

/// One direction of one commute.
struct DriveWay: Hashable, Sendable {
    let commuteID: UUID
    let direction: CommuteDirection

    var key: String { "\(commuteID.uuidString)-\(direction.rawValue)" }
}

/// The numbers of one stored drive, without its recording.
struct DriveSample: Sendable, Equatable {
    var id = UUID()
    let startedAt: Date
    let durationSeconds: Double
    let trafficSeconds: Double
    /// Nil for an errand.
    var way: DriveWay?
    var place: String?
    /// A commute that ended early says nothing about how long the commute takes.
    var isFinished = true

    var durationMinutes: Double { durationSeconds / 60 }
    var trafficMinutes: Double { trafficSeconds / 60 }
}

/// A human-readable trend with sentiment and supporting sparkline data.
struct TrendInsight: Identifiable, Equatable {
    enum Sentiment: Equatable {
        case better   // sage — things improved
        case worse    // warm red — things got slower
        case steady   // neutral — no significant change
    }

    let id: String
    let message: String
    let detail: String?
    let sentiment: Sentiment
    /// Magnitude in minutes for the badge (0 for steady insights).
    let magnitudeMinutes: Double
    /// Recent values (minutes) for the sparkline, oldest first.
    let sparkline: [Double]
}

/// One point of a per-drive speed-vs-time chart.
struct SpeedTrendPoint: Identifiable, Equatable, Sendable {
    let offsetSeconds: Double
    let speedMps: Double

    var id: Double { offsetSeconds }
}

/// Slow or stopped time in one day or week.
struct TrafficTimePoint: Identifiable, Equatable {
    let date: Date
    let trafficMinutes: Double

    var id: Date { date }
}

struct AggregateStats: Equatable {
    var driveCount = 0
    var totalDrivingSeconds = 0.0
    var totalTrafficSeconds = 0.0
    var ways: [WayStats] = []
    var weekdayBars: [WeekdayBar] = []
}

/// What one direction of a commute usually takes, and what a slow day takes.
struct WayStats: Identifiable, Equatable {
    let id: String
    let label: String
    let typicalSeconds: Double
    let slowSeconds: Double
    let driveCount: Int
}

/// The average of one direction on one day of the week.
struct WeekdayBar: Identifiable, Equatable {
    /// Counts from Sunday = 1, as `Calendar` does.
    let weekday: Int
    /// 0 or 1: the most-driven direction, and the second.
    let wayIndex: Int
    let wayLabel: String
    let averageMinutes: Double
    let driveCount: Int

    var id: String { "\(weekday)-\(wayIndex)" }
}

/// What a drive's own page draws from its recording.
struct DriveDetail: Sendable {
    struct RouteSample: Sendable {
        let coordinate: CLLocationCoordinate2D
        let speedMps: Double
    }

    let speedPoints: [SpeedTrendPoint]
    /// Slow or stopped, in seconds from the start of the chart.
    let slowRanges: [ClosedRange<Double>]
    let routeSamples: [RouteSample]
    let stoppedSeconds: Double
    /// A finished commute drive on roads none of its saved routes cover.
    var canBecomeRoute = false
}

// MARK: - Analytics Service

/// Drives the history page. Every number comes from the stored fields of the drives, read once off the main
/// thread; a recording is read only for a drive's own page.
@Observable
@MainActor
final class AnalyticsService {

    /// Nil until the drives have been counted once.
    private(set) var aggregateStats: AggregateStats?
    private(set) var trendInsights: [TrendInsight] = []
    private(set) var trafficTimeData: [TrafficTimePoint] = []
    private(set) var recentDrives: [DriveRecord] = []
    private(set) var hasMoreDrives = false
    /// Shown in place of trends when the window has too little data.
    private(set) var trendGateMessage: String?
    /// The newest drive in any window.
    private(set) var lastDriveAt: Date?

    private var samples: [DriveSample]?
    private var shownDrives = AnalyticsService.drivePage
    /// A count that started before a drive was deleted still has it.
    private var deletedIDs: Set<UUID> = []
    private var lastLoad: (window: AnalyticsTimeWindow, context: ModelContext, now: Date)?
    @ObservationIgnored private(set) var countTask: Task<Void, Never>?

    nonisolated static let drivePage = 50
    /// The next page is read while this many rows are still below the finger.
    nonisolated static let pageAhead = 10
    /// Both directions of the main commute.
    nonisolated static let maxWays = 2
    nonisolated static let minDrivesForWay = 5
    /// Bars for one lucky Tuesday would say nothing about Tuesdays.
    nonisolated static let minDaysForWeekdayChart = 3
    nonisolated static let minDrivesPerDay = 2

    // MARK: Loading

    /// Counts the drives and shows a window. What was counted before stays up until the new count is done.
    func loadAnalytics(window: AnalyticsTimeWindow, context: ModelContext, now: Date = Date()) {
        show(window, context: context, now: now)
        guard countTask == nil else { return }
        let container = context.container
        countTask = Task { [weak self] in
            let counted = await Task.detached(priority: .userInitiated) {
                let recounted = DriveRecount.run(container)
                return (recounted: recounted, samples: Self.fetchSamples(context: ModelContext(container)))
            }.value
            guard let self else { return }
            self.countTask = nil
            self.samples = counted.samples.filter { !self.deletedIDs.contains($0.id) }
            guard let last = self.lastLoad else { return }
            if counted.recounted > 0 { Self.refreshFromStore(last.context) }
            self.show(last.window, context: last.context, now: last.now)
        }
    }

    func show(_ window: AnalyticsTimeWindow, context: ModelContext, now: Date = Date()) {
        if lastLoad?.window != window { shownDrives = Self.drivePage }
        lastLoad = (window, context, now)
        fetchDrives()
        publish()
    }

    /// Called as rows come on screen.
    func loadMore(after drive: DriveRecord) {
        guard hasMoreDrives, recentDrives.suffix(Self.pageAhead).contains(where: { $0.id == drive.id }) else { return }
        shownDrives += Self.drivePage
        fetchDrives()
    }

    /// Deletes one drive and takes it out of every number that included it.
    func delete(_ drive: DriveRecord, context: ModelContext) throws {
        let id = drive.id
        context.delete(drive)
        do {
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
        DriveTraceStore.shared.forgetEvidence(of: id)
        deletedIDs.insert(id)
        samples?.removeAll { $0.id == id }
        fetchDrives()
        publish()
    }

    private func publish() {
        guard let samples, let last = lastLoad else { return }
        let calendar = Calendar.current
        let start = last.window.startDate(now: last.now, calendar: calendar) ?? .distantPast
        let shown = samples.filter { $0.startedAt >= start }
        aggregateStats = Self.computeAggregateStats(samples: shown, calendar: calendar)
        trafficTimeData = Self.buildTrafficChart(samples: shown, unit: last.window.chartUnit, calendar: calendar)
        let trends = Self.commuteTrends(shown, calendar: calendar)
        trendInsights = trends.insights
        trendGateMessage = trends.gateMessage
        lastDriveAt = samples.last?.startedAt
    }

    /// Only the stored fields the rows show are read; a start that went nowhere has no driving time.
    private func fetchDrives() {
        guard let last = lastLoad else { return }
        let start = last.window.startDate(now: last.now) ?? .distantPast
        var descriptor = FetchDescriptor<DriveRecord>(
            predicate: #Predicate { $0.startedAt >= start && ($0.movingDurationSeconds ?? 1) > 0 },
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        descriptor.fetchLimit = shownDrives + 1
        descriptor.propertiesToFetch = [
            \.id, \.startedAt, \.endedAt, \.totalDurationSeconds, \.movingDurationSeconds,
            \.trafficDurationSeconds, \.placeName, \.endedEarly, \.wasConverted,
        ]
        let found = (try? last.context.fetch(descriptor)) ?? []
        hasMoreDrives = found.count > shownDrives
        recentDrives = Array(found.prefix(shownDrives))
    }

    /// Drops the view context's in-memory registered/cached object state so the
    /// next fetch reloads fresh rows from the store. Needed because a background
    /// context's writes (backfill / aggregate rebuild) are persisted to the
    /// store but NOT merged into the long-lived main context, which would
    /// otherwise keep handing back already-materialized objects with their
    /// stale pre-write property values until the app relaunches.
    ///
    /// `rollback()` is the only public primitive that faults registered objects
    /// (SwiftData on this SDK exposes no `refresh(_:)`/`refreshAllObjects()`).
    /// It also discards any UNSAVED changes, so before faulting we must first
    /// flush any legitimate pending user edits the shared main context holds
    /// (a rename, a toggled setting). A SUCCESSFUL save persists those edits and
    /// leaves only clean registered objects, which rollback then safely faults.
    ///
    /// But if the save THROWS (store I/O, a constraint, corruption), an
    /// unconditional rollback would discard the user's unsaved edits — silent
    /// data loss. So on save failure we log and SKIP both the rollback and the
    /// reload this cycle, leaving the edits intact for a later save to flush.
    /// A subsequent refresh (the backfill/rebuild re-queues across cycles) will
    /// retry once the underlying save problem clears. When there are no pending
    /// edits at all, the save is skipped and we rollback directly — the normal
    /// path that makes background-backfilled drives visible without relaunch.
    ///
    /// `save` is injected (defaults to the context's own save) so a save failure
    /// can be exercised deterministically in tests. MainActor-isolated: only ever
    /// called on the actor that owns the view context.
    @MainActor
    static func refreshFromStore(
        _ context: ModelContext,
        save: (ModelContext) throws -> Void = { try $0.save() }
    ) {
        if context.hasChanges {
            do {
                try save(context)
            } catch {
                // Saving the pending user edits failed. Rolling back now would
                // throw those edits away — leave them intact and skip this
                // refresh cycle; a later save/refresh will flush them.
                analyticsLog.error(
                    "refreshFromStore: save of pending edits failed, skipping rollback to avoid discarding them: \(error.localizedDescription, privacy: .public)"
                )
                return
            }
        }
        // Either there were no pending edits, or the save just persisted them —
        // the only registered state left is clean, so faulting it loses nothing.
        context.rollback()
    }

    /// Reads one drive's recording and draws it up, off the main thread.
    nonisolated static func driveDetail(id: UUID, container: ModelContainer) async -> DriveDetail {
        await Task.detached(priority: .userInitiated) {
            let context = ModelContext(container)
            let record = try? context.fetch(FetchDescriptor<DriveRecord>(predicate: #Predicate { $0.id == id })).first
            var detail = buildDriveDetail(points: record?.rawGPSPoints ?? [])
            detail.canBecomeRoute = record.map(CommuteRouteCheck.canBecomeRoute) ?? false
            return detail
        }.value
    }

    nonisolated static func buildDriveDetail(points: [GPSPoint]) -> DriveDetail {
        DriveDetail(
            speedPoints: buildSpeedChart(points: points),
            slowRanges: slowRanges(in: points),
            routeSamples: buildRouteSamples(points: points),
            stoppedSeconds: DriveMeasure(points: DriveMeasure.upToLastMove(points), arrived: true).stoppedSeconds
        )
    }

    // MARK: - Pure Math (nonisolated, testable)

    nonisolated static func computeAggregateStats(
        samples: [DriveSample], calendar: Calendar = .current
    ) -> AggregateStats {
        let ways = mainWays(samples)
        return AggregateStats(
            driveCount: samples.count,
            totalDrivingSeconds: samples.reduce(0) { $0 + $1.durationSeconds },
            totalTrafficSeconds: samples.reduce(0) { $0 + $1.trafficSeconds },
            ways: ways.compactMap(wayStats),
            weekdayBars: weekdayBars(ways, calendar: calendar)
        )
    }

    /// The finished drives of the two most-driven directions, each oldest first. Mixed together, the longer
    /// way home would read as a slow day.
    nonisolated static func mainWays(_ samples: [DriveSample]) -> [[DriveSample]] {
        let finished = samples.filter { $0.isFinished && $0.way != nil }
        return Dictionary(grouping: finished) { $0.way?.key ?? "" }
            .sorted { ($0.value.count, $1.key) > ($1.value.count, $0.key) }
            .prefix(maxWays)
            .map { $0.value.sorted { $0.startedAt < $1.startedAt } }
    }

    private nonisolated static func wayStats(_ drives: [DriveSample]) -> WayStats? {
        guard drives.count >= minDrivesForWay, let way = drives.last?.way else { return nil }
        let durations = drives.map(\.durationSeconds).sorted()
        return WayStats(
            id: way.key,
            label: wayLabel(drives),
            typicalSeconds: percentile(sorted: durations, 0.5),
            slowSeconds: percentile(sorted: durations, 0.9),
            driveCount: drives.count
        )
    }

    private nonisolated static func wayLabel(_ drives: [DriveSample]) -> String {
        drives.last?.place.map { "To \($0)" } ?? "Commute"
    }

    private nonisolated static func weekdayBars(_ ways: [[DriveSample]], calendar: Calendar) -> [WeekdayBar] {
        let bars = ways.enumerated().flatMap { index, drives -> [WeekdayBar] in
            Dictionary(grouping: drives) { calendar.component(.weekday, from: $0.startedAt) }
                .map { weekday, drives in
                    WeekdayBar(
                        weekday: weekday,
                        wayIndex: index,
                        wayLabel: wayLabel(drives),
                        averageMinutes: drives.reduce(0) { $0 + $1.durationMinutes } / Double(drives.count),
                        driveCount: drives.count
                    )
                }
        }
        let days = Dictionary(grouping: bars, by: \.weekday).values.filter { day in
            day.reduce(0) { $0 + $1.driveCount } >= minDrivesPerDay
        }
        guard days.count >= minDaysForWeekdayChart else { return [] }
        return bars.sorted { ($0.weekday, $0.wayIndex) < ($1.weekday, $1.wayIndex) }
    }

    /// The days of the week as the region starts them.
    nonisolated static func weekdayOrder(_ calendar: Calendar) -> [Int] {
        (0..<7).map { (calendar.firstWeekday - 1 + $0) % 7 + 1 }
    }

    /// Minimum drives in the window before any trend is computed.
    nonisolated static let minDrivesForTrends = 6
    /// Minimum span between first and last drive before trends mean anything.
    nonisolated static let minSpanDaysForTrends = 14.0
    /// Per-weekday comparison needs this many drives in each half.
    nonisolated static let minDrivesPerWeekdayHalf = 3
    /// Halves closer together than this are the same.
    nonisolated static let shiftMinutes = 3.0
    /// So many of the newer drives have to agree, or one bad day would read as a trend.
    nonisolated static let shiftAgreement = 0.8

    /// The middle of the older half and of the newer half, when they are really apart.
    nonisolated static func shift(in values: [Double]) -> (older: Double, newer: Double)? {
        let half = values.count / 2
        guard half > 0 else { return nil }
        let newest = values.suffix(values.count - half)
        let older = percentile(sorted: values.prefix(half).sorted(), 0.5)
        let newer = percentile(sorted: newest.sorted(), 0.5)
        guard abs(newer - older) >= shiftMinutes else { return nil }
        let midway = (older + newer) / 2
        let agreeing = newest.filter { newer > older ? $0 > midway : $0 < midway }.count
        guard Double(agreeing) >= shiftAgreement * Double(newest.count) else { return nil }
        return (older, newer)
    }

    /// Trends of one set of comparable drives, or what is missing for them.
    nonisolated static func computeTrends(
        samples: [DriveSample],
        subject: String = "Your commute",
        calendar: Calendar = .current
    ) -> (insights: [TrendInsight], gateMessage: String?) {
        let valid = samples.filter { $0.durationSeconds > 0 }.sorted { $0.startedAt < $1.startedAt }
        guard valid.count >= minDrivesForTrends,
              let first = valid.first, let last = valid.last,
              last.startedAt.timeIntervalSince(first.startedAt) >= minSpanDaysForTrends * 86400
        else {
            return ([], "Trends need \(minDrivesForTrends) finished drives of a commute over two weeks or more.")
        }

        let minutes = valid.map(\.durationMinutes)
        var insights: [TrendInsight] = []
        if let change = shift(in: minutes) {
            insights.append(insight(
                id: "overall-change", message: "\(subject) is", change: change, sparkline: minutes.suffix(12)
            ))
        } else {
            let typical = percentile(sorted: minutes.sorted(), 0.5)
            insights.append(TrendInsight(
                id: "overall-steady",
                message: "\(subject) is steady",
                detail: "About \(whole(typical)) min across \(valid.count) drives",
                sentiment: .steady,
                magnitudeMinutes: 0,
                sparkline: Array(minutes.suffix(12))
            ))
        }

        let dayNames = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
        let weekdays = Dictionary(grouping: valid) { calendar.component(.weekday, from: $0.startedAt) }
            .compactMap { weekday, drives -> TrendInsight? in
                guard drives.count / 2 >= minDrivesPerWeekdayHalf else { return nil }
                let minutes = drives.map(\.durationMinutes)
                guard let change = shift(in: minutes) else { return nil }
                return insight(
                    id: "weekday-\(weekday - 1)", message: "\(dayNames[weekday - 1]) drives are",
                    change: change, sparkline: minutes.suffix(10)
                )
            }
        insights += weekdays.sorted { ($0.magnitudeMinutes, $1.id) > ($1.magnitudeMinutes, $0.id) }.prefix(3)

        let slow = valid.map(\.trafficMinutes)
        if let change = shift(in: slow) {
            let worse = change.newer > change.older
            insights.append(TrendInsight(
                id: "slow-time",
                message: worse ? "More slow or stopped time" : "Less slow or stopped time",
                detail: "\(whole(change.newer)) min lately, was \(whole(change.older)).",
                sentiment: worse ? .worse : .better,
                magnitudeMinutes: abs(change.newer - change.older),
                sparkline: Array(slow.suffix(12))
            ))
        }
        return (insights, nil)
    }

    private nonisolated static func insight(
        id: String, message: String, change: (older: Double, newer: Double), sparkline: ArraySlice<Double>
    ) -> TrendInsight {
        let worse = change.newer > change.older
        let apart = abs(change.newer - change.older)
        return TrendInsight(
            id: id,
            message: "\(message) \(worse ? "slower" : "faster")",
            detail: "About \(whole(apart)) min \(worse ? "longer" : "shorter") lately. "
                + "\(whole(change.newer)) min, was \(whole(change.older)).",
            sentiment: worse ? .worse : .better,
            magnitudeMinutes: apart,
            sparkline: Array(sparkline)
        )
    }

    private nonisolated static func whole(_ minutes: Double) -> Int { Int(minutes.rounded()) }

    /// Trends for the most-driven commutes, each direction on its own.
    nonisolated static func commuteTrends(
        _ samples: [DriveSample], calendar: Calendar = .current
    ) -> (insights: [TrendInsight], gateMessage: String?) {
        var insights: [TrendInsight] = []
        var gateMessage: String?
        for drives in mainWays(samples) {
            guard let way = drives.last?.way else { continue }
            let label = drives.last?.place.map { "Drive to \($0)" } ?? "Your commute"
            let result = computeTrends(samples: drives, subject: label, calendar: calendar)
            gateMessage = gateMessage ?? result.gateMessage
            insights += result.insights.map { insight in
                TrendInsight(
                    id: "\(way.key)-\(insight.id)",
                    message: insight.id.hasPrefix("overall") ? insight.message : "\(label): \(insight.message)",
                    detail: insight.detail,
                    sentiment: insight.sentiment,
                    magnitudeMinutes: insight.magnitudeMinutes,
                    sparkline: insight.sparkline
                )
            }
        }
        if !insights.isEmpty { return (insights, nil) }
        return ([], gateMessage ?? "Trends follow your saved commutes. Start one from the home screen and they build up here.")
    }

    /// Linear-interpolated percentile of a pre-sorted array.
    nonisolated static func percentile(sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        guard sorted.count > 1 else { return sorted[0] }
        let position = p * Double(sorted.count - 1)
        let lower = Int(position)
        let upper = min(lower + 1, sorted.count - 1)
        let fraction = position - Double(lower)
        return sorted[lower] * (1 - fraction) + sorted[upper] * fraction
    }

    /// Converts a raw GPS trace into a bounded speed-vs-time series by
    /// averaging into uniform time buckets. Keeps charts smooth and cheap
    /// regardless of trace length.
    nonisolated static func buildSpeedChart(points: [GPSPoint], maxPoints: Int = 160) -> [SpeedTrendPoint] {
        let valid = points.filter { $0.speed >= 0 && $0.speed <= DriveRecord.maxPlausibleSpeedMps }
        guard let firstTime = valid.first?.timestamp, let lastTime = valid.last?.timestamp, valid.count >= 2 else {
            return []
        }
        let span = lastTime.timeIntervalSince(firstTime)
        guard span > 0 else { return [] }

        if valid.count <= maxPoints {
            return valid.map {
                SpeedTrendPoint(offsetSeconds: $0.timestamp.timeIntervalSince(firstTime), speedMps: $0.speed)
            }
        }

        let bucketDuration = span / Double(maxPoints)
        var sums = Array(repeating: 0.0, count: maxPoints)
        var counts = Array(repeating: 0, count: maxPoints)
        for point in valid {
            let offset = point.timestamp.timeIntervalSince(firstTime)
            // firstTime/lastTime come from valid.first/.last, which are NOT
            // guaranteed to be the chronological extremes: out-of-order or
            // clock-adjusted GPS can yield a timestamp earlier than firstTime
            // (negative offset → negative index) or later than lastTime (index
            // past the end). An unclamped Int(offset / bucketDuration) would
            // then crash on subscript. Clamp into [0, maxPoints - 1] so a
            // stray sample lands in the nearest edge bucket instead of crashing.
            let rawBucket = Int((offset / bucketDuration).rounded(.down))
            let bucket = min(maxPoints - 1, max(0, rawBucket))
            sums[bucket] += point.speed
            counts[bucket] += 1
        }
        return (0..<maxPoints).compactMap { idx in
            guard counts[idx] > 0 else { return nil }
            return SpeedTrendPoint(
                offsetSeconds: (Double(idx) + 0.5) * bucketDuration,
                speedMps: sums[idx] / Double(counts[idx])
            )
        }
    }

    /// Slow or stopped minutes by day or by week, oldest first.
    nonisolated static func buildTrafficChart(
        samples: [DriveSample], unit: Calendar.Component = .day, calendar: Calendar = .current
    ) -> [TrafficTimePoint] {
        Dictionary(grouping: samples) { calendar.dateInterval(of: unit, for: $0.startedAt)?.start ?? $0.startedAt }
            .map { TrafficTimePoint(date: $0.key, trafficMinutes: $0.value.reduce(0) { $0 + $1.trafficMinutes }) }
            .sorted { $0.date < $1.date }
    }

    /// Slow or stopped stretches in seconds from the chart's first point.
    nonisolated static func slowRanges(in points: [GPSPoint]) -> [ClosedRange<Double>] {
        guard let first = points.first(where: { DriveMeasure.isPlausible($0.speed) })?.timestamp else { return [] }
        return DriveMeasure.slowStretches(in: points).map {
            $0.lowerBound.timeIntervalSince(first)...$0.upperBound.timeIntervalSince(first)
        }
    }

    /// Simplified route trace (bounded count) with per-point speed for the
    /// speed-colored map polyline.
    nonisolated static func buildRouteSamples(points: [GPSPoint], maxPoints: Int = 300) -> [DriveDetail.RouteSample] {
        let valid = points.filter { $0.horizontalAccuracy >= 0 && $0.horizontalAccuracy < 50 }
        guard valid.count > 1 else { return [] }
        if valid.count <= maxPoints {
            return valid.map { DriveDetail.RouteSample(coordinate: $0.coordinate, speedMps: max(0, $0.speed)) }
        }
        // `maxPoints < 2` would make the stride below divide by zero. Clamp to a
        // single endpoint sample rather than crash on a degenerate cap.
        guard maxPoints >= 2 else {
            return valid.prefix(1).map { DriveDetail.RouteSample(coordinate: $0.coordinate, speedMps: max(0, $0.speed)) }
        }
        let step = Double(valid.count - 1) / Double(maxPoints - 1)
        return (0..<maxPoints).map { i in
            let point = valid[min(valid.count - 1, Int((Double(i) * step).rounded()))]
            return DriveDetail.RouteSample(coordinate: point.coordinate, speedMps: max(0, point.speed))
        }
    }

    // MARK: - Fetching

    /// Every stored drive's numbers, oldest first, without reading a recording.
    nonisolated static func fetchSamples(context: ModelContext) -> [DriveSample] {
        var descriptor = FetchDescriptor<DriveRecord>(sortBy: [SortDescriptor(\.startedAt)])
        descriptor.propertiesToFetch = [
            \.id, \.startedAt, \.totalDurationSeconds, \.movingDurationSeconds, \.trafficDurationSeconds,
            \.directionRaw, \.completed, \.placeName,
        ]
        descriptor.relationshipKeyPathsForPrefetching = [\.associatedCommute]
        return ((try? context.fetch(descriptor)) ?? []).compactMap { record in
            guard record.drivingSeconds > 0 else { return nil }
            let commute = record.associatedCommute
            let way = record.direction.flatMap { direction in
                commute.map { DriveWay(commuteID: $0.id, direction: direction) }
            }
            return DriveSample(
                id: record.id,
                startedAt: record.startedAt,
                durationSeconds: record.drivingSeconds,
                trafficSeconds: record.trafficDurationSeconds ?? 0,
                way: way,
                place: record.direction.flatMap { commute?.targetPlace(for: $0)?.name } ?? record.placeName,
                isFinished: way == nil || record.completed != false
            )
        }
    }
}

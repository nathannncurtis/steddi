import Testing
import Foundation
import SwiftData
@testable import Steddi

// MARK: - AnalyticsService Tests

@Suite("AnalyticsService trends math")
struct AnalyticsServiceTrendsTests {

    /// Fixed gregorian/UTC calendar so weekday math is deterministic.
    static var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// Monday 2026-01-05 08:00 UTC.
    static let base: Date = {
        var components = DateComponents()
        components.year = 2026; components.month = 1; components.day = 5; components.hour = 8
        return utcCalendar.date(from: components)!
    }()

    static func sample(daysAfterBase: Int, minutes: Double, trafficMinutes: Double = 0) -> DriveSample {
        DriveSample(
            startedAt: base.addingTimeInterval(Double(daysAfterBase) * 86400),
            durationSeconds: minutes * 60,
            trafficSeconds: trafficMinutes * 60
        )
    }

    // MARK: Min-data guards

    @Test("No trends from zero drives")
    func gateEmpty() {
        let result = AnalyticsService.computeTrends(samples: [], calendar: Self.utcCalendar)
        #expect(result.insights.isEmpty)
        #expect(result.gateMessage != nil)
    }

    @Test("No trend from 2 drives, even weeks apart")
    func gateTwoDrives() {
        let samples = [Self.sample(daysAfterBase: 0, minutes: 30), Self.sample(daysAfterBase: 21, minutes: 50)]
        let result = AnalyticsService.computeTrends(samples: samples, calendar: Self.utcCalendar)
        #expect(result.insights.isEmpty)
        #expect(result.gateMessage != nil)
    }

    @Test("No trends when span is under two weeks")
    func gateShortSpan() {
        let samples = (0..<8).map { Self.sample(daysAfterBase: $0, minutes: 30 + Double($0)) }
        let result = AnalyticsService.computeTrends(samples: samples, calendar: Self.utcCalendar)
        #expect(result.insights.isEmpty)
        #expect(result.gateMessage != nil)
    }

    // MARK: Overall trend

    @Test("Stable durations produce a steady insight, not a fake trend")
    func steadyInsight() {
        let samples = (0..<10).map { Self.sample(daysAfterBase: $0 * 3, minutes: 30) }
        let result = AnalyticsService.computeTrends(samples: samples, calendar: Self.utcCalendar)
        #expect(result.gateMessage == nil)
        #expect(result.insights.contains { $0.id == "overall-steady" && $0.sentiment == .steady })
    }

    @Test("A commute that really takes longer says by how much", arguments: [(35.0, 41.0), (41.0, 35.0)])
    func realChange(before: Double, after: Double) throws {
        let samples = (0..<20).map { Self.sample(daysAfterBase: $0, minutes: $0 < 10 ? before : after) }
        let result = AnalyticsService.computeTrends(
            samples: samples, subject: "Drive to Work", calendar: Self.utcCalendar
        )
        let change = try #require(result.insights.first { $0.id == "overall-change" })
        #expect(change.sentiment == (after > before ? .worse : .better))
        #expect(change.message == "Drive to Work is \(after > before ? "slower" : "faster")")
        #expect(change.detail == (after > before
            ? "About 6 min longer lately. 41 min, was 35."
            : "About 6 min shorter lately. 35 min, was 41."))
    }

    @Test("One crash, or three normal days among the newest ten, is not a change", arguments: [1, 7])
    func fewBadDays(slowDays: Int) {
        let samples = (0..<20).map {
            Self.sample(daysAfterBase: $0, minutes: $0 >= 20 - slowDays ? 75 : 35)
        }
        let result = AnalyticsService.computeTrends(samples: samples, calendar: Self.utcCalendar)
        #expect(result.insights.first?.id == "overall-steady")
        #expect(!result.insights.contains { $0.sentiment == .worse })
    }

    // MARK: Weekday-over-weekday

    @Test("Tuesday getting 8 minutes worse is reported as a Tuesday insight")
    func tuesdayWorse() {
        // Base is a Monday, so day offset 1 is Tuesday. Six Tuesdays across
        // six weeks: first half 30 min, second half 38 min.
        var samples: [DriveSample] = []
        for week in 0..<6 {
            let minutes: Double = week < 3 ? 30 : 38
            samples.append(Self.sample(daysAfterBase: 1 + week * 7, minutes: minutes))
        }
        let result = AnalyticsService.computeTrends(samples: samples, calendar: Self.utcCalendar)
        let tuesday = result.insights.first { $0.id == "weekday-2" }
        #expect(tuesday != nil)
        #expect(tuesday?.sentiment == .worse)
        #expect(abs((tuesday?.magnitudeMinutes ?? 0) - 8) < 0.5)
        #expect(tuesday?.message.contains("Tuesday") == true)
        #expect(tuesday?.message.contains("slower") == true)
    }

    @Test("Weekday insight requires at least 3 drives in each half")
    func weekdayMinSamples() {
        // Only 4 Tuesdays (halves of 2): not enough for a weekday insight,
        // pad with steady Wednesday drives to pass the overall gate.
        var samples: [DriveSample] = []
        for week in 0..<4 {
            samples.append(Self.sample(daysAfterBase: 1 + week * 7, minutes: week < 2 ? 30 : 50))
        }
        for week in 0..<4 {
            samples.append(Self.sample(daysAfterBase: 2 + week * 7, minutes: 30))
        }
        let result = AnalyticsService.computeTrends(samples: samples, calendar: Self.utcCalendar)
        #expect(!result.insights.contains { $0.id.hasPrefix("weekday-") })
    }

    @Test("Sub-threshold weekday deltas are treated as noise")
    func weekdayNoiseFiltered() {
        var samples: [DriveSample] = []
        for week in 0..<6 {
            let minutes: Double = week < 3 ? 30 : 31 // 1 min delta < 3 min threshold
            samples.append(Self.sample(daysAfterBase: 1 + week * 7, minutes: minutes))
        }
        let result = AnalyticsService.computeTrends(samples: samples, calendar: Self.utcCalendar)
        #expect(!result.insights.contains { $0.id.hasPrefix("weekday-") })
    }

    @Test("Percentile interpolates between sorted values")
    func percentileMath() {
        let sorted: [Double] = [10, 20, 30, 40]
        #expect(AnalyticsService.percentile(sorted: sorted, 0.5) == 25)
        #expect(AnalyticsService.percentile(sorted: sorted, 0.0) == 10)
        #expect(AnalyticsService.percentile(sorted: sorted, 1.0) == 40)
        #expect(AnalyticsService.percentile(sorted: [], 0.5) == 0)
        #expect(AnalyticsService.percentile(sorted: [7], 0.9) == 7)
    }

    // MARK: Aggregate stats

    private static let commute = UUID()

    private static func drive(
        _ direction: CommuteDirection, day: Int, minutes: Double, isFinished: Bool = true
    ) -> DriveSample {
        var drive = sample(daysAfterBase: day, minutes: minutes)
        drive.way = DriveWay(commuteID: commute, direction: direction)
        drive.place = direction == .originToDestination ? "Work" : "Home"
        drive.isFinished = isFinished
        return drive
    }

    @Test("Each way has its own typical and slow time; errands and drives cut short only add up")
    func waysApart() {
        let there = (0..<12).map { Self.drive(.originToDestination, day: $0, minutes: $0 >= 9 ? 48 : 35) }
        let back = (0..<10).map { Self.drive(.destinationToOrigin, day: $0, minutes: 45) }
        let others = [
            Self.drive(.originToDestination, day: 1, minutes: 5, isFinished: false),
            Self.sample(daysAfterBase: 1, minutes: 10, trafficMinutes: 5),
        ]
        let stats = AnalyticsService.computeAggregateStats(samples: there + back + others, calendar: Self.utcCalendar)
        #expect(stats.driveCount == 24)
        #expect(stats.totalDrivingSeconds == (315 + 144 + 450 + 15) * 60)
        #expect(stats.totalTrafficSeconds == 300)
        #expect(stats.ways.map(\.label) == ["To Work", "To Home"])
        #expect(stats.ways.map { $0.typicalSeconds.rounded() } == [35 * 60, 45 * 60])
        #expect(stats.ways.map { $0.slowSeconds.rounded() } == [48 * 60, 45 * 60])
        let tuesday = stats.weekdayBars.filter { $0.weekday == 3 }
        #expect(tuesday.map(\.wayLabel) == ["To Work", "To Home"])
        #expect(tuesday.map(\.averageMinutes) == [35, 45])
    }

    @Test("Under five drives a way has no row, and two days make no chart of the week")
    func tooFewForAWay() {
        let samples = [0, 7, 1, 8].map { Self.drive(.originToDestination, day: $0, minutes: 30) }
        let stats = AnalyticsService.computeAggregateStats(samples: samples, calendar: Self.utcCalendar)
        #expect(stats.driveCount == 4)
        #expect(stats.ways.isEmpty)
        #expect(stats.weekdayBars.isEmpty)
    }

    @Test("The week starts on the region's first day")
    func weekStart() {
        var calendar = Self.utcCalendar
        calendar.firstWeekday = 2
        #expect(AnalyticsService.weekdayOrder(calendar) == [2, 3, 4, 5, 6, 7, 1])
    }
}

// MARK: - Chart Builder Tests

@Suite("AnalyticsService chart builders")
struct AnalyticsChartBuilderTests {

    static func point(offset: TimeInterval, speed: Double) -> GPSPoint {
        GPSPoint(
            latitude: 33.0 + offset * 1e-6,
            longitude: -117.0,
            altitude: 0,
            horizontalAccuracy: 5,
            timestamp: Date(timeIntervalSinceReferenceDate: 700_000_000 + offset),
            speed: speed
        )
    }

    @Test("Speed chart caps point count at maxPoints")
    func speedChartResamples() {
        let points = (0..<1000).map { Self.point(offset: Double($0), speed: 10) }
        let chart = AnalyticsService.buildSpeedChart(points: points, maxPoints: 160)
        #expect(chart.count <= 160)
        #expect(chart.count > 100)
        #expect(chart.allSatisfy { abs($0.speedMps - 10) < 0.001 })
    }

    @Test("Speed chart passes small traces through untouched")
    func speedChartSmallTrace() {
        let points = (0..<50).map { Self.point(offset: Double($0 * 3), speed: Double($0)) }
        let chart = AnalyticsService.buildSpeedChart(points: points, maxPoints: 160)
        #expect(chart.count == 50)
        #expect(chart.first?.offsetSeconds == 0)
        #expect(chart.last?.speedMps == 49)
    }

    @Test("Speed chart drops invalid and implausible speeds")
    func speedChartFilters() {
        var points = [Self.point(offset: 0, speed: -1), Self.point(offset: 1, speed: 100)]
        points.append(contentsOf: (2..<10).map { Self.point(offset: Double($0), speed: 5) })
        let chart = AnalyticsService.buildSpeedChart(points: points)
        #expect(chart.allSatisfy { $0.speedMps == 5 })
    }

    @Test("Speed chart is empty for traces with fewer than 2 valid points")
    func speedChartEmpty() {
        #expect(AnalyticsService.buildSpeedChart(points: []).isEmpty)
        #expect(AnalyticsService.buildSpeedChart(points: [Self.point(offset: 0, speed: 5)]).isEmpty)
    }

    @Test("A slow stretch starts after ten seconds and ends after fifteen faster ones")
    func slowStretches() {
        // 8 mph for 20 s, 10 s faster, slow again, then away; later one 5-second dip.
        let speeds = Array(repeating: 20.0, count: 10) + Array(repeating: 3.6, count: 20)
            + Array(repeating: 8.0, count: 10) + Array(repeating: 0.5, count: 10)
            + Array(repeating: 20.0, count: 30) + Array(repeating: 2.0, count: 5)
            + Array(repeating: 20.0, count: 20)
        let points = speeds.enumerated().map { Self.point(offset: Double($0.offset), speed: $0.element) }
        #expect(AnalyticsService.slowRanges(in: points) == [10.0...50.0])
    }

    @Test("Slow time adds up by day or by week, oldest first")
    func trafficChartUnits() throws {
        let calendar = AnalyticsServiceTrendsTests.utcCalendar
        let samples = [8, 1, 1, 0].map {
            AnalyticsServiceTrendsTests.sample(daysAfterBase: $0, minutes: 30, trafficMinutes: 5)
        }
        let days = AnalyticsService.buildTrafficChart(samples: samples, unit: .day, calendar: calendar)
        #expect(days.map(\.trafficMinutes) == [5, 10, 5])
        let weeks = AnalyticsService.buildTrafficChart(samples: samples, unit: .weekOfYear, calendar: calendar)
        #expect(weeks.map(\.trafficMinutes) == [15, 5])
        #expect(weeks.map(\.date) == weeks.map(\.date).sorted())
    }

    @Test("Out-of-order timestamp before chart start does not crash and buckets sanely")
    func speedChartHandlesOutOfOrderTimestamps() {
        // Enough samples to force the bucketing branch (count > maxPoints).
        var points = (0..<400).map { Self.point(offset: Double($0), speed: 10) }
        // Inject a sample whose timestamp is earlier than valid.first's (clock
        // adjustment / out-of-order GPS) — its offset is negative, which without
        // a lower clamp computes a negative bucket index and crashes on subscript.
        points.append(Self.point(offset: -50, speed: 3))
        // And one past the chronological end for the upper bound too.
        points.append(Self.point(offset: 100_000, speed: 7))

        let chart = AnalyticsService.buildSpeedChart(points: points, maxPoints: 160)

        // No crash; produces a bounded, sane chart with every value plausible.
        #expect(!chart.isEmpty)
        #expect(chart.count <= 160)
        #expect(chart.allSatisfy { $0.offsetSeconds >= 0 })
        #expect(chart.allSatisfy { $0.speedMps >= 0 && $0.speedMps <= DriveRecord.maxPlausibleSpeedMps })
    }

    @Test("Route samples cap count and drop low-accuracy fixes")
    func routeSampleResampling() {
        var points = (0..<900).map { Self.point(offset: Double($0), speed: 8) }
        points.append(GPSPoint(
            latitude: 34, longitude: -118, altitude: 0,
            horizontalAccuracy: 200,
            timestamp: Date(timeIntervalSinceReferenceDate: 700_001_000), speed: 8
        ))
        let samples = AnalyticsService.buildRouteSamples(points: points, maxPoints: 300)
        #expect(samples.count == 300)
        #expect(samples.allSatisfy { $0.coordinate.latitude < 33.1 })
    }
}

// MARK: - DriveRecord Summary Tests

@Suite("DriveRecord computed-on-write summary")
struct DriveRecordSummaryTests {

    static func point(start: Date, offset: TimeInterval, speed: Double) -> GPSPoint {
        GPSPoint(
            latitude: 33, longitude: -117, altitude: 0, horizontalAccuracy: 5,
            timestamp: start.addingTimeInterval(offset), speed: speed
        )
    }

    @Test("finalizeSummary computes duration, traffic, and speed stats")
    func summaryBasics() {
        let start = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let record = DriveRecord(startedAt: start)
        // 0-30s at 1 m/s (traffic), 30-60s at 20 m/s
        record.rawGPSPoints = (0...20).map { i in
            Self.point(start: start, offset: Double(i * 3), speed: i < 10 ? 1.0 : 20.0)
        }
        record.endedAt = start.addingTimeInterval(60)
        record.finalizeSummary()

        #expect(record.totalDurationSeconds == 60)
        #expect(record.maxSpeedMps == 20)
        // 10 slow samples each crediting a 3s gap
        #expect(abs((record.trafficDurationSeconds ?? 0) - 30) < 0.001)
        let expectedAvg = (10.0 * 1.0 + 11.0 * 20.0) / 21.0
        #expect(abs((record.averageSpeedMps ?? 0) - expectedAvg) < 0.001)
        #expect(record.hasSummary)
    }

    @Test("Duration comes from the GPS trace span, not back-to-back Date() calls")
    func summaryDurationFromTrace() {
        // Reproduces the production write path: `DriveRecord()` defaults
        // startedAt to NOW (the END of the drive), then endedAt is set to NOW a
        // moment later — so endedAt - startedAt ≈ 0. The real 25-minute span
        // lives only in the GPS timestamps. finalizeSummary must recover it.
        let end = Date()
        let record = DriveRecord() // startedAt defaults to ~end (the bug)
        record.endedAt = end
        let traceStart = end.addingTimeInterval(-25 * 60) // 25 min before "end"
        record.rawGPSPoints = (0...50).map { i in
            Self.point(start: traceStart, offset: Double(i) * 30, speed: 15)
        }
        record.finalizeSummary()
        // 50 intervals * 30s = 1500s = 25 min, NOT ~0.
        #expect(abs((record.totalDurationSeconds ?? 0) - 1500) < 1.0)
    }

    @Test("GPS dropouts don't count as slow time")
    func summaryGapCap() {
        let start = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let record = DriveRecord(startedAt: start)
        record.rawGPSPoints = [0, 12, 132, 144].map { Self.point(start: start, offset: $0, speed: 0.5) }
        record.endedAt = start.addingTimeInterval(144)
        record.finalizeSummary()
        #expect(record.trafficDurationSeconds == 24)
    }

    @Test("Implausible speeds are excluded from stats")
    func summaryOutlierSpeeds() {
        let start = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let record = DriveRecord(startedAt: start)
        record.rawGPSPoints = [
            Self.point(start: start, offset: 0, speed: 10),
            Self.point(start: start, offset: 3, speed: 95), // 212 mph glitch
            Self.point(start: start, offset: 6, speed: -1)  // unavailable
        ]
        record.endedAt = start.addingTimeInterval(10)
        record.finalizeSummary()
        #expect(record.maxSpeedMps == 10)
        #expect(record.averageSpeedMps == 10)
    }

    @Test("finalizeSummary without endedAt leaves the record unsummarized")
    func summaryRequiresEnd() {
        let record = DriveRecord()
        record.finalizeSummary()
        #expect(!record.hasSummary)
    }

    @Test("finalizeSummary is idempotent")
    func summaryIdempotent() {
        let start = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let record = DriveRecord(startedAt: start)
        record.rawGPSPoints = (0..<10).map { Self.point(start: start, offset: Double($0 * 3), speed: 15) }
        record.endedAt = start.addingTimeInterval(30)
        record.finalizeSummary()
        let firstPass = (record.totalDurationSeconds, record.trafficDurationSeconds, record.maxSpeedMps, record.averageSpeedMps)
        record.finalizeSummary()
        #expect(record.totalDurationSeconds == firstPass.0)
        #expect(record.trafficDurationSeconds == firstPass.1)
        #expect(record.maxSpeedMps == firstPass.2)
        #expect(record.averageSpeedMps == firstPass.3)
    }
}

// MARK: - Driving time

@Suite("Driving time of a recorded drive")
struct DriveMeasureTests {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// North at a steady speed, a fix every two seconds, standing still where a stop is given.
    static func drive(meters: Double, speed: Double = 15, stopAt: Double? = nil, stopSeconds: Double = 0) -> [GPSPoint] {
        var points: [GPSPoint] = []
        var time = 0.0
        func add(_ along: Double, _ speed: Double) {
            points.append(GPSPoint(
                latitude: 40 + along / 111_195, longitude: -100, altitude: 0, horizontalAccuracy: 5,
                timestamp: start.addingTimeInterval(time), speed: speed
            ))
        }
        var along = 0.0
        var stopLeft = stopAt != nil
        while along <= meters {
            add(along, speed)
            if stopLeft, let stopAt, along >= stopAt {
                stopLeft = false
                for _ in stride(from: 0, to: stopSeconds, by: 20) {
                    time += 20
                    add(along, 0)
                }
            }
            time += 2
            along += speed * 2
        }
        return points
    }

    @Test("An 18-minute gas stop is not driving and not slow time")
    func gasStop() {
        let measure = DriveMeasure(points: Self.drive(meters: 9_000, stopAt: 4_500, stopSeconds: 1_080), arrived: true)
        #expect(abs(measure.drivingSeconds - 600) < 30)
        #expect(abs(measure.stoppedSeconds - 1_080) < 30)
        #expect(measure.slowSeconds < 30)
    }

    @Test("Three minutes at a light stay in the driving time, as slow time")
    func longLight() {
        let measure = DriveMeasure(points: Self.drive(meters: 9_000, stopAt: 4_500, stopSeconds: 180), arrived: true)
        #expect(measure.stoppedSeconds == 0)
        #expect(abs(measure.drivingSeconds - 780) < 30)
        #expect(abs(measure.slowSeconds - 180) < 30)
    }

    @Test("With no arrival, the drive ends when the car last moved")
    func forgottenEnd() {
        let points = Self.drive(meters: 9_000, stopAt: 8_990, stopSeconds: 7_200)
        #expect(abs(DriveMeasure(points: points, arrived: false).drivingSeconds - 600) < 30)
    }

    @Test("A start that went nowhere has no driving time; an arrival close by does")
    func wentNowhere() {
        let points = Self.drive(meters: 300)
        #expect(DriveMeasure(points: points, arrived: false).drivingSeconds == 0)
        #expect(DriveMeasure(points: points, arrived: true).drivingSeconds > 0)
    }

    @Test("Only a long slow stretch is marked", arguments: [
        (299.0, 600.0, false), (300.0, 1_500.0, true), (300.0, 1_600.0, false), (600.0, 36_000.0, true),
    ])
    func heavy(slow: Double, driving: Double, marked: Bool) {
        #expect(DriveMeasure.isHeavy(slow: slow, driving: driving) == marked)
    }
}

// MARK: - Recounting older drives

@Suite("Older drives are counted again under the new rules")
struct DriveRecountTests {

    static func makeContainer() throws -> ModelContainer {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(for: ModelStoreLocator.schema, configurations: config)
    }

    /// A legacy record: ended, but with the summary fields still nil and a real
    /// GPS trace that finalizeSummary must decode.
    @discardableResult
    static func insertLegacy(_ context: ModelContext, start: Date, minutes: Double) -> DriveRecord {
        let record = DriveRecord(startedAt: start)
        record.endedAt = start.addingTimeInterval(minutes * 60)
        // Two valid fixes 1s apart at ~10 m/s so the summary computes non-trivially.
        record.rawGPSPoints = [
            GPSPoint(latitude: 34.0, longitude: -118.0, altitude: 0, horizontalAccuracy: 5, timestamp: start, speed: 10),
            GPSPoint(latitude: 34.0001, longitude: -118.0, altitude: 0, horizontalAccuracy: 5, timestamp: start.addingTimeInterval(1), speed: 10)
        ]
        // totalDurationSeconds left nil — this is what marks it as un-backfilled.
        context.insert(record)
        return record
    }

    static func allRecords(_ context: ModelContext) -> [DriveRecord] {
        (try? context.fetch(FetchDescriptor<DriveRecord>())) ?? []
    }

    @Test("Backfill finalizes legacy records and reports the count")
    func backfillFinalizes() throws {
        let container = try Self.makeContainer()
        let context = ModelContext(container)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        Self.insertLegacy(context, start: start, minutes: 20)
        Self.insertLegacy(context, start: start.addingTimeInterval(3600), minutes: 30)
        try context.save()

        let count = DriveRecount.run(container)
        #expect(count == 2)

        // Read back through a fresh context (mirrors the re-aggregate path).
        let verify = ModelContext(container)
        let records = Self.allRecords(verify)
        #expect(records.allSatisfy { $0.totalDurationSeconds != nil })
        #expect(records.allSatisfy { $0.hasSummary })
    }

    private static func stored(_ points: [GPSPoint], completed: Bool, in context: ModelContext) -> DriveRecord {
        let record = DriveRecord(startedAt: points[0].timestamp)
        record.rawGPSPoints = points
        record.endedAt = points[points.count - 1].timestamp
        record.totalDurationSeconds = points[points.count - 1].timestamp.timeIntervalSince(points[0].timestamp)
        record.completed = completed
        context.insert(record)
        return record
    }

    @Test("A drive that already had a total loses its gas stop, and an errand gets the saved place it ended at")
    func olderDrives() throws {
        let container = try Self.makeContainer()
        let context = ModelContext(container)
        let points = DriveMeasureTests.drive(meters: 9_000, stopAt: 4_500, stopSeconds: 1_080)
        let end = points[points.count - 1].coordinate
        context.insert(PinnedLocation(name: "Dentist", latitude: end.latitude + 0.0005, longitude: end.longitude))
        _ = Self.stored(points, completed: true, in: context)
        try context.save()

        #expect(DriveRecount.run(container) == 1)
        #expect(DriveRecount.run(container) == 0)
        let drive = try #require(Self.allRecords(ModelContext(container)).first)
        #expect(abs(drive.drivingSeconds - 600) < 30)
        #expect(drive.title == "To Dentist")
    }

    @Test("More drives than one batch are all counted")
    func manyDrives() throws {
        let container = try Self.makeContainer()
        let context = ModelContext(container)
        for index in 0..<(DriveRecount.batchSize + 3) {
            Self.insertLegacy(context, start: Date(timeIntervalSince1970: 1_700_000_000 + Double(index) * 3600), minutes: 20)
        }
        try context.save()
        #expect(DriveRecount.run(container) == DriveRecount.batchSize + 3)
    }

    /// The view's long-lived (main) context materializes a legacy record with
    /// its summary still nil. A background context then finalizes that SAME
    /// record in the store. Without refreshing, the main context keeps handing
    /// back the stale registered object (nil duration) on re-fetch — the
    /// just-backfilled drive only appears after relaunch. `refreshFromStore`
    /// must make the freshly-persisted value visible to the view context
    /// WITHOUT recreating the container.
    @Test("Backfilled summaries become visible to the view context without relaunch")
    @MainActor
    func backfillVisibleToViewContext() throws {
        let container = try Self.makeContainer()
        let viewContext = ModelContext(container) // stands in for the view's main context

        let start = Date(timeIntervalSince1970: 1_700_000_000)
        Self.insertLegacy(viewContext, start: start, minutes: 20)
        try viewContext.save()

        // Materialize the record in the view context, exactly as fetchRecentDrives
        // / fetchSamples would on first paint — registering it with nil duration.
        let before = Self.allRecords(viewContext)
        #expect(before.count == 1)
        #expect(before.first?.totalDurationSeconds == nil)

        // Background context finalizes the record in the store (mirrors
        // backfillMissingSummaries running off the MainActor on a fresh context).
        let backfilled = DriveRecount.run(container)
        #expect(backfilled == 1)

        // The fix: refresh the view context from the store, then re-fetch.
        AnalyticsService.refreshFromStore(viewContext)
        let fresh = Self.allRecords(viewContext)
        #expect(fresh.first?.totalDurationSeconds != nil)
        #expect((fresh.first?.totalDurationSeconds ?? 0) > 0)
        #expect(fresh.first?.hasSummary == true)
    }

    /// A failing save must never trigger the rollback that would discard the
    /// user's in-flight edits.
    struct ForcedSaveError: Error {}

    /// The shared main context holds a legitimate in-flight user edit (a commute
    /// rename) when a background backfill lands and calls `refreshFromStore`. If
    /// the flush save FAILS, `refreshFromStore` must NOT rollback — doing so would
    /// silently throw away the unsaved rename. The edit must survive intact so a
    /// later save can still flush it.
    @Test("refreshFromStore with a failing save preserves the pending edit (no rollback)")
    @MainActor
    func refreshFailingSavePreservesEdit() throws {
        let container = try Self.makeContainer()
        let viewContext = ModelContext(container)

        let commute = Commute(name: "Original")
        viewContext.insert(commute)
        try viewContext.save() // clean baseline persisted

        // User edit made through the shared main context, not yet autosaved.
        commute.name = "Renamed"
        #expect(viewContext.hasChanges)

        // The flush save fails (mirrors store I/O / constraint failure).
        var saveAttempted = false
        AnalyticsService.refreshFromStore(viewContext) { _ in
            saveAttempted = true
            throw ForcedSaveError()
        }

        // The save was attempted, but the edit was NOT discarded by a rollback.
        #expect(saveAttempted)
        #expect(commute.name == "Renamed")
        #expect(viewContext.hasChanges) // edit still pending, ready for a later save

        // And it can still be flushed for real on a later, succeeding save.
        try viewContext.save()
        let verify = ModelContext(container)
        let persisted = (try? verify.fetch(FetchDescriptor<Commute>())) ?? []
        #expect(persisted.count == 1)
        #expect(persisted.first?.name == "Renamed")
    }

    /// A pending edit with a SUCCEEDING save: the edit is flushed AND registered
    /// objects are faulted so a backfilled summary still becomes visible.
    @Test("refreshFromStore with a pending edit flushes it on a succeeding save, then faults")
    @MainActor
    func refreshSucceedingSaveFlushesAndFaults() throws {
        let container = try Self.makeContainer()
        let viewContext = ModelContext(container)

        let start = Date(timeIntervalSince1970: 1_700_000_000)
        Self.insertLegacy(viewContext, start: start, minutes: 20)
        try viewContext.save()

        // Materialize the legacy record (registered with nil duration).
        let before = Self.allRecords(viewContext)
        #expect(before.first?.totalDurationSeconds == nil)

        // Background context finalizes it in the store.
        #expect(DriveRecount.run(container) == 1)

        // The view context also holds a pending edit (a commute rename).
        let commute = Commute(name: "Original")
        viewContext.insert(commute)
        #expect(viewContext.hasChanges)

        // Default (real) save succeeds, so the edit is flushed and the stale
        // registered record is faulted — the backfilled summary is now visible.
        AnalyticsService.refreshFromStore(viewContext)

        let fresh = Self.allRecords(viewContext)
        #expect((fresh.first?.totalDurationSeconds ?? 0) > 0) // backfill visible

        // The pending rename was persisted, not lost.
        let verify = ModelContext(container)
        let persisted = (try? verify.fetch(FetchDescriptor<Commute>())) ?? []
        #expect(persisted.first?.name == "Original")
    }

    /// No pending edits: rollback runs unconditionally so backfilled drives
    /// become visible without relaunch — even via a save closure that would
    /// throw if called (it must never be called when there's nothing to flush).
    @Test("refreshFromStore with no pending edits faults/reloads and never saves")
    @MainActor
    func refreshNoPendingEditsFaultsWithoutSaving() throws {
        let container = try Self.makeContainer()
        let viewContext = ModelContext(container)

        let start = Date(timeIntervalSince1970: 1_700_000_000)
        Self.insertLegacy(viewContext, start: start, minutes: 20)
        try viewContext.save() // context is now clean — no pending edits

        let before = Self.allRecords(viewContext)
        #expect(before.first?.totalDurationSeconds == nil)
        #expect(!viewContext.hasChanges)

        #expect(DriveRecount.run(container) == 1)

        // The save closure must NOT be invoked when there are no pending edits;
        // a throwing closure proves it and would surface any spurious save.
        var saveCalled = false
        AnalyticsService.refreshFromStore(viewContext) { _ in
            saveCalled = true
            throw ForcedSaveError()
        }
        #expect(!saveCalled)

        let fresh = Self.allRecords(viewContext)
        #expect((fresh.first?.totalDurationSeconds ?? 0) > 0) // backfill visible
        #expect(fresh.first?.hasSummary == true)
    }

    @Test("Backfill leaves already-summarized records untouched and returns 0")
    func backfillSkipsFinalized() throws {
        let container = try Self.makeContainer()
        let context = ModelContext(container)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let record = DriveRecord(startedAt: start)
        record.endedAt = start.addingTimeInterval(1200)
        record.finalizeSummary()
        record.recordOutcome(commute: nil, direction: nil, routeID: nil, arrived: true)
        context.insert(record)
        try context.save()

        #expect(DriveRecount.run(container) == 0)
    }
}

// MARK: - Trends per commute and direction

@Suite("Analytics trends per commute")
@MainActor
struct CommuteTrendTests {

    private static let start = Date(timeIntervalSince1970: 1_767_600_000)

    private static func calendar() throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        return calendar
    }

    private static func drive(
        _ commute: UUID, _ direction: CommuteDirection, day: Double, minutes: Double
    ) -> DriveSample {
        DriveSample(
            startedAt: start.addingTimeInterval(day * 86_400), durationSeconds: minutes * 60, trafficSeconds: 0,
            way: DriveWay(commuteID: commute, direction: direction),
            place: direction == .originToDestination ? "Office" : "Home"
        )
    }

    @Test("Logging more slow drives home lately doesn't make the commute look slower")
    func directionsDontMix() throws {
        let id = UUID()
        let mornings = (0..<12).map { Self.drive(id, .originToDestination, day: Double($0) * 1.5, minutes: 20) }
        let evenings = (0..<10).map { Self.drive(id, .destinationToOrigin, day: 12.6 + Double($0), minutes: 45) }
        let drives = (mornings + evenings).sorted { $0.startedAt < $1.startedAt }

        let mixed = AnalyticsService.computeTrends(samples: drives, calendar: try Self.calendar())
        #expect(mixed.insights.contains { $0.sentiment == .worse })

        let split = AnalyticsService.commuteTrends(drives, calendar: try Self.calendar())
        #expect(!split.insights.contains { $0.sentiment == .worse })
    }

    @Test("Each direction gets its own named trend with a unique id")
    func namesAndIDs() throws {
        let id = UUID()
        let drives = (0..<12).flatMap { day in
            [
                Self.drive(id, .originToDestination, day: Double(day) * 2, minutes: 20),
                Self.drive(id, .destinationToOrigin, day: Double(day) * 2 + 0.4, minutes: 30)
            ]
        }
        let result = AnalyticsService.commuteTrends(drives, calendar: try Self.calendar())
        #expect(result.insights.contains { $0.message.hasPrefix("Drive to Office") })
        #expect(result.insights.contains { $0.message.hasPrefix("Drive to Home") })
        #expect(Set(result.insights.map(\.id)).count == result.insights.count)
    }

    @Test("A drive takes its direction from the trip logged when it began")
    func directionFromTrip() throws {
        let container = try ModelContainer(
            for: ModelStoreLocator.schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = container.mainContext
        let commute = Commute(
            name: "Work",
            origin: PinnedLocation(name: "Home", latitude: 40.0, longitude: -100.0),
            destination: PinnedLocation(name: "Office", latitude: 40.2, longitude: -100.0)
        )
        context.insert(commute)
        for (direction, hour) in [(CommuteDirection.originToDestination, 0.0), (.destinationToOrigin, 9.0)] {
            let trip = CommuteTrip(commute: commute, direction: direction)
            trip.timestamp = Self.start.addingTimeInterval(hour * 3600)
            context.insert(trip)
            let drive = DriveRecord(startedAt: Self.start.addingTimeInterval(hour * 3600 + 1800))
            drive.endedAt = drive.startedAt.addingTimeInterval(1800)
            drive.totalDurationSeconds = 1800
            context.insert(drive)
            drive.associatedCommute = commute
        }
        let errand = DriveRecord(startedAt: Self.start.addingTimeInterval(12 * 3600))
        errand.totalDurationSeconds = 600
        context.insert(errand)
        try context.save()

        #expect(DriveRecount.run(container) == 2)
        let drives = AnalyticsService.fetchSamples(context: ModelContext(container))
        #expect(drives.map(\.way?.direction) == [.originToDestination, .destinationToOrigin, nil])
        #expect(drives.map(\.place) == ["Office", "Home", nil])
    }

    private static func service(
        minutes: [Double], now: Date, window: AnalyticsTimeWindow
    ) async throws -> (service: AnalyticsService, context: ModelContext, container: ModelContainer) {
        let container = try ModelContainer(
            for: ModelStoreLocator.schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = container.mainContext
        for (index, minutes) in minutes.enumerated() {
            let drive = DriveRecord(startedAt: now.addingTimeInterval(-Double(index + 1) * 86_400))
            drive.totalDurationSeconds = minutes * 60
            context.insert(drive)
        }
        try context.save()
        let service = AnalyticsService()
        service.loadAnalytics(window: window, context: context, now: now)
        return (service, context, container)
    }

    @Test("Nothing is shown until the drives are counted; a deleted drive leaves the numbers and the list together")
    func deleteDrive() async throws {
        let (service, context, container) = try await Self.service(minutes: [20, 400], now: Date(), window: .all)
        _ = container
        #expect(service.aggregateStats == nil)
        #expect(service.recentDrives.count == 2)
        await service.countTask?.value
        #expect(service.aggregateStats?.driveCount == 2)
        #expect(service.aggregateStats?.totalDrivingSeconds == 25_200.0)

        let wrong = try #require(service.recentDrives.first { $0.totalDurationSeconds == 24_000 })
        try service.delete(wrong, context: context)
        #expect(service.aggregateStats?.driveCount == 1)
        #expect(service.recentDrives.count == 1)
    }

    @Test("The list goes on past fifty drives")
    func pages() async throws {
        let (service, _, container) = try await Self.service(
            minutes: Array(repeating: 20, count: 70), now: Date(), window: .all
        )
        _ = container
        await service.countTask?.value
        #expect(service.recentDrives.count == 50)
        #expect(service.hasMoreDrives)
        service.loadMore(after: try #require(service.recentDrives.first))
        #expect(service.recentDrives.count == 50)
        service.loadMore(after: try #require(service.recentDrives.last))
        #expect(service.recentDrives.count == 70)
        #expect(!service.hasMoreDrives)
    }

    @Test("An empty range still knows the last drive")
    func emptyRange() async throws {
        let now = Date()
        let (service, _, container) = try await Self.service(
            minutes: [20], now: now.addingTimeInterval(-60 * 86_400), window: .all
        )
        await service.countTask?.value
        service.show(.fourWeeks, context: container.mainContext, now: now)
        #expect(service.aggregateStats?.driveCount == 0)
        #expect(service.lastDriveAt != nil)
    }
}

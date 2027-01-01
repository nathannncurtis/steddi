import CoreLocation
import Foundation
import Testing
@testable import Steddi

@Suite("Commute ETA baseline")
struct CommuteETABaselineTests {
    private let id = UUID()
    private let home = CLLocationCoordinate2D(latitude: 40.0, longitude: -100.0)
    private let office = CLLocationCoordinate2D(latitude: 40.2, longitude: -100.0)
    private let today = Date(timeIntervalSince1970: 1_780_000_000)
    private let baseline: CommuteETABaseline

    init() throws {
        baseline = CommuteETABaseline(
            defaults: try #require(UserDefaults(suiteName: "baseline.\(UUID().uuidString)"))
        )
    }

    private func record(_ minutes: Double, daysAgo: Int, earlier: TimeInterval = 0) {
        baseline.record(
            seconds: minutes * 60, commuteId: id, direction: .originToDestination, from: home, to: office,
            now: today.addingTimeInterval(TimeInterval(-daysAgo * 86_400) - earlier), calendar: utc
        )
    }

    private func usual(to end: CLLocationCoordinate2D? = nil, earlier: TimeInterval = 0) -> TimeInterval? {
        baseline.usualSeconds(
            commuteId: id, direction: .originToDestination, from: home, to: end ?? office,
            now: today.addingTimeInterval(-earlier), calendar: utc
        )
    }

    /// `today` is 8:26 PM here, so an hour or two earlier is still the same day.
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    @Test("An early check doesn't stand for rush hour, and each half hour keeps its own reading")
    func timeOfDay() {
        for day in 1...3 {
            record(20, daysAgo: day, earlier: 2 * 3600)
            record(41, daysAgo: day)
        }
        #expect(usual() == 41.0 * 60)
        #expect(usual(earlier: 2 * 3600) == 1200.0)
        #expect(usual(earlier: 3600) == nil)
    }

    @Test("Readings from before times of day were kept say nothing about this hour")
    func oldReadings() throws {
        let defaults = try #require(UserDefaults(suiteName: "baseline.\(UUID().uuidString)"))
        let old = CommuteETABaseline(defaults: defaults)
        let days = (1...3).map { "{\"day\":\($0 * 86_400),\"seconds\":1200}" }.joined(separator: ",")
        defaults.set(
            Data("{\"endpoints\":\"40.000,-100.000;40.200,-100.000\",\"readings\":[\(days)]}".utf8),
            forKey: CommuteETABaseline.key(commuteId: id, direction: .originToDestination)
        )
        #expect(old.usualSeconds(
            commuteId: id, direction: .originToDestination, from: home, to: office, now: today, calendar: utc
        ) == nil)
    }

    @Test("Three earlier days make a baseline, and one jam doesn't move it")
    func median() {
        record(20, daysAgo: 1)
        record(60, daysAgo: 2)
        #expect(usual() == nil)
        record(22, daysAgo: 3)
        #expect(usual() == 1320.0)
    }

    @Test("Today's jam never counts as usual")
    func todayIsLeftOut() {
        for day in 1...3 { record(20, daysAgo: day) }
        record(90, daysAgo: 0)
        #expect(usual() == 1200.0)
    }

    @Test("A new workplace starts over")
    func newPlace() {
        for day in 1...3 { record(20, daysAgo: day) }
        #expect(usual(to: CLLocationCoordinate2D(latitude: 40.5, longitude: -100.0)) == nil)
    }

    @Test("Another preferred route starts over")
    func newRoute() {
        let route = UUID()
        for day in 1...3 { record(20, daysAgo: day) }
        #expect(baseline.usualSeconds(
            commuteId: id, direction: .originToDestination, route: route, from: home, to: office, now: today,
            calendar: utc
        ) == nil)
        #expect(usual() == 1200.0)
    }

    @Test("Forgetting a commute removes its numbers")
    func forget() {
        for day in 1...3 { record(20, daysAgo: day) }
        baseline.forget(commuteId: id)
        #expect(usual() == nil)
    }
}

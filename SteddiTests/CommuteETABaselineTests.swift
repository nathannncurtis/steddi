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

    private func record(_ minutes: Double, daysAgo: Int) {
        baseline.record(
            seconds: minutes * 60, commuteId: id, direction: .originToDestination, from: home, to: office,
            now: today.addingTimeInterval(TimeInterval(-daysAgo * 86_400))
        )
    }

    private func usual(to end: CLLocationCoordinate2D? = nil) -> TimeInterval? {
        baseline.usualSeconds(
            commuteId: id, direction: .originToDestination, from: home, to: end ?? office, now: today
        )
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
            commuteId: id, direction: .originToDestination, route: route, from: home, to: office, now: today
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

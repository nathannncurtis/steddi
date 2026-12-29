import Testing
import Foundation
import CoreLocation
@testable import Steddi

@Suite("Checking an offline reroute against live traffic")
struct LiveRouteCheckTests {

    private let now = Date(timeIntervalSince1970: 1_000_000)
    private let car = LiveRouteCheck.Car(
        coordinate: CLLocationCoordinate2D(latitude: 0, longitude: 0), courseDegrees: 90, speedMPS: 20
    )

    private func line(_ points: [(Double, Double)]) -> [CLLocationCoordinate2D] {
        points.map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
    }

    /// Straight east for about 11 km.
    private func current(_ seconds: TimeInterval) -> LiveRouteCheck.Option {
        .init(polyline: line([(0, 0), (0, 0.1)]), seconds: seconds)
    }

    /// Leaves the current route `splitAt` degrees ahead and comes back at the end.
    private func other(_ seconds: TimeInterval, splitAt: Double = 0.01, uTurn: Bool = false) -> LiveRouteCheck.Option {
        .init(
            polyline: line([(0, 0), (0, splitAt), (0.01, splitAt), (0.01, 0.1), (0, 0.1)]),
            seconds: seconds, beginsWithUTurn: uTurn
        )
    }

    private func started() -> LiveRouteCheck {
        var check = LiveRouteCheck()
        check.begin()
        return check
    }

    @Test("Without signal it waits longer each time and never switches")
    func noSignal() {
        var check = started()
        let waits = (0..<5).map { _ in check.evaluate(current: current(1_000), live: [], car: car, now: now) }
        let expected: [TimeInterval] = [10, 20, 40, 60, 60]
        #expect(waits == expected.map { LiveRouteCheck.Verdict.checkAgain(after: $0) })
        #expect(!check.isSettled)
    }

    @Test("A live time for the same way with nothing clearly better settles it")
    func keeps() {
        var check = started()
        let first = check.evaluate(current: current(1_000), live: [current(1_100), other(1_000)], car: car, now: now)
        #expect(first == .keep)
        #expect(check.isSettled)
        let second = check.evaluate(current: current(1_000), live: [current(1_100), other(100)], car: car, now: now)
        #expect(second == .keep)
    }

    @Test("A clear saving is confirmed once before switching")
    func confirmed() {
        var check = started()
        let live = [current(1_000), other(800)]
        let first = check.evaluate(current: current(900), live: live, car: car, now: now)
        #expect(first == .checkAgain(after: 15))
        let second = check.evaluate(current: current(900), live: live, car: car, now: now + 15)
        #expect(second == .switchTo(1))
        #expect(check.isSettled)
    }

    @Test("A very large saving switches at once")
    func decisive() {
        var check = started()
        let first = check.evaluate(current: current(900), live: [current(1_500), other(800)], car: car, now: now)
        #expect(first == .switchTo(1))
    }

    @Test("Savings that come and go never switch")
    func noFlapping() {
        var check = started()
        for index in 0..<10 {
            let live = [other(index.isMultiple(of: 2) ? 800 : 950)]
            let verdict = check.evaluate(current: current(1_000), live: live, car: car, now: now + Double(index) * 15)
            #expect(verdict != .switchTo(0))
        }
        #expect(check.isSettled)
    }

    @Test("Routes that need a U-turn, or turn off too soon to make, are not taken")
    func undrivable() {
        for option in [other(300, uTurn: true), other(300, splitAt: 0.0004)] {
            var check = started()
            for index in 0..<4 {
                let verdict = check.evaluate(current: current(1_000), live: [option], car: car, now: now + Double(index) * 15)
                #expect(verdict != .switchTo(0))
            }
        }
    }

    @Test("Live routes that all avoid the way chosen, at much greater length, mean it is blocked")
    func blocked() {
        var check = started()
        let first = check.evaluate(current: current(500), live: [other(1_000)], car: car, now: now)
        #expect(first == .checkAgain(after: 15))
        let second = check.evaluate(current: current(500), live: [other(1_000)], car: car, now: now + 15)
        #expect(second == .switchTo(0))
    }

    @Test("Soon after a switch, the next one has to save twice as much")
    func harderAfterSwitch() {
        var check = started()
        let first = check.evaluate(current: current(1_000), live: [other(600)], car: car, now: now)
        #expect(first == .switchTo(0))
        check.begin()
        for index in 0..<4 {
            let verdict = check.evaluate(current: current(1_000), live: [other(800)], car: car, now: now + 60 + Double(index) * 15)
            #expect(verdict != .switchTo(0))
        }
    }
}

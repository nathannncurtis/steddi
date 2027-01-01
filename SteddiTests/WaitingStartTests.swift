import CoreLocation
import Foundation
import Testing
@testable import Steddi

@Suite("A drive asked for without a position or a signal")
@MainActor
struct WaitingStartTests {

    private let depot = DriveStartRequest.place(
        name: "Depot", coordinate: DriveTestRoad.point(east: 8_000), address: nil
    )

    private func seconds(_ h: DriveHarness, since start: Date) -> TimeInterval { h.clock.now.timeIntervalSince(start) }

    private func fix(_ h: DriveHarness, east: Double = 0, speed: Double = 0, accuracy: Double = 5) -> CLLocation {
        DriveTestRoad.fix(east: east, speed: speed, accuracy: accuracy, at: h.clock.now)
    }

    private func isPreview(_ outcome: DriveStartOutcome) -> Bool {
        if case .needsPreview = outcome { return true }
        return false
    }

    @Test("In a garage the request is kept, and the first good position brings up the route screen")
    func garage() async {
        let h = DriveHarness()
        let start = h.clock.now
        var message: String?
        h.onSleep = {
            if seconds(h, since: start) == 30 { message = h.session.waitingStart?.message }
            if seconds(h, since: start) == 40 { h.location.currentLocation = fix(h, accuracy: 400) }
            if seconds(h, since: start) == 60 { h.location.currentLocation = fix(h) }
        }
        let outcome = await h.session.start(depot, preview: .always, waits: true)
        #expect(message == "Waiting for GPS. The route to Depot comes up by itself.")
        #expect(isPreview(outcome))
        #expect(seconds(h, since: start) == 60)
        #expect(h.session.waitingStart == nil)
        #expect(h.session.failedStart == nil)
        #expect(h.screenAwake == [true, false])
    }

    @Test("After five minutes it gives up with the usual message")
    func givesUp() async {
        let h = DriveHarness()
        let start = h.clock.now
        _ = await h.session.start(depot, preview: .always, waits: true)
        #expect(seconds(h, since: start) == WaitingStart.longestSeconds)
        #expect(h.session.failedStart?.failure == .noLocation)
        #expect(h.session.waitingStart == nil)
    }

    @Test("Location switched off is said at once")
    func locationOff() async {
        let h = DriveHarness()
        h.location.accessProblem = .off
        let start = h.clock.now
        _ = await h.session.start(depot, preview: .always, waits: true)
        #expect(seconds(h, since: start) == 0)
        #expect(h.session.failedStart?.failure == .noLocation)
    }

    @Test("Cancel ends the wait, and a position that comes later starts nothing")
    func cancelled() async {
        let h = DriveHarness()
        let start = h.clock.now
        h.onSleep = {
            if seconds(h, since: start) == 20 {
                h.session.cancelStart()
                h.location.currentLocation = fix(h)
            }
        }
        let outcome = await h.session.start(depot, preview: .always, waits: true)
        #expect(!isPreview(outcome) && !outcome.didStart)
        #expect(h.session.waitingStart == nil)
        #expect(h.session.failedStart == nil)
        #expect(h.fetcher.calls.isEmpty)
    }

    @Test("With no signal it looks again once the signal has held for three seconds")
    func noSignal() async {
        let h = DriveHarness()
        h.placeFreshFix()
        h.isConnected = false
        h.fetcher.fails = true
        h.fetcher.error = URLError(.notConnectedToInternet)
        let start = h.clock.now
        var message: String?
        h.onSleep = {
            h.placeFreshFix()
            message = h.session.waitingStart?.message
            if seconds(h, since: start) == 30 {
                h.isConnected = true
                h.fetcher.fails = false
            }
        }
        let outcome = await h.session.start(depot, preview: .always, waits: true)
        #expect(message == "No signal. The route to Depot comes up when it returns.")
        #expect(isPreview(outcome))
        #expect(seconds(h, since: start) == 30 + WaitingStart.steadySignalSeconds)
    }

    @Test("When there is no road there, nothing is waited for")
    func noRoad() async {
        let h = DriveHarness()
        h.placeFreshFix()
        h.fetcher.respond = { _, _ in [] }
        let start = h.clock.now
        _ = await h.session.start(depot, preview: .always, waits: true)
        #expect(seconds(h, since: start) == 0)
        #expect(h.session.failedStart != nil)
    }

    @Test("Found while driving, the route screen waits for a stop and is looked up again from there")
    func foundWhileDriving() async {
        let h = DriveHarness()
        let start = h.clock.now
        var wasReady = false
        h.onSleep = {
            let time = seconds(h, since: start)
            if time >= 10 { h.location.currentLocation = fix(h, east: min(time, 40) * 13, speed: time < 40 ? 13 : 0) }
            if time == 30 { wasReady = h.session.waitingStart?.isReady == true }
        }
        let outcome = await h.session.start(depot, preview: .always, waits: true)
        #expect(wasReady)
        #expect(isPreview(outcome))
        #expect(seconds(h, since: start) == 40)
        #expect(h.fetcher.calls.count == 2)
    }

    @Test("The driver can ask for the found route while still moving")
    func askedForWhileDriving() async {
        let h = DriveHarness()
        let start = h.clock.now
        h.onSleep = {
            let time = seconds(h, since: start)
            if time >= 10 { h.location.currentLocation = fix(h, speed: 13) }
            if time == 15 { h.session.showWaitingRoute() }
        }
        let outcome = await h.session.start(depot, preview: .always, waits: true)
        #expect(isPreview(outcome))
        #expect(seconds(h, since: start) == 15)
    }

    @Test("A drive with no route screen names its place when it begins after a wait")
    func namesThePlace() async {
        let h = DriveHarness()
        let start = h.clock.now
        h.onSleep = { if seconds(h, since: start) == 20 { h.location.currentLocation = fix(h) } }
        let outcome = await h.session.start(depot, waits: true)
        #expect(outcome.didStart)
        #expect(h.spoken.contains("Directions to Depot."))
        #expect(h.screenAwake.last == true)
    }

    @Test("Nothing starts while neither the phone nor the car shows the app")
    func offScreen() async {
        let h = DriveHarness()
        let start = h.clock.now
        h.onSleep = {
            h.location.currentLocation = fix(h)
            h.isOnScreen = seconds(h, since: start) >= 100
        }
        let outcome = await h.session.start(depot, preview: .always, waits: true)
        #expect(isPreview(outcome))
        #expect(seconds(h, since: start) == 100)
    }
}

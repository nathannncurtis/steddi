import CoreLocation
import Foundation
import Testing
@testable import Steddi

@Suite("Arrival on two clocks")
@MainActor
struct ArrivalClockTests {
    private let central = TimeZone(identifier: "America/Chicago")!
    private let eastern = TimeZone(identifier: "America/New_York")!
    private let arizona = TimeZone(identifier: "America/Phoenix")!
    private let mountain = TimeZone(identifier: "America/Denver")!

    private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    /// Spaces between the time and its marker differ between iOS versions.
    private func text(_ arrival: Date, there: TimeZone?, here: TimeZone, locale: String = "en_US") -> String {
        Steddi.ArrivalClock.text(arrival, there: there, here: here, locale: Locale(identifier: locale))
            .replacingOccurrences(of: "\u{202F}", with: " ")
    }

    @Test("A place on another clock shows both times, one on the same clock shows one")
    func bothClocks() {
        let arrival = date("2026-06-15T23:20:00Z")
        #expect(text(arrival, there: eastern, here: central) == "6:20 PM (7:20 there)")
        #expect(text(arrival, there: eastern, here: eastern) == "7:20 PM")
        #expect(text(arrival, there: nil, here: central) == "6:20 PM")
        #expect(text(arrival, there: eastern, here: central, locale: "en_GB") == "18:20 (19:20 there)")
    }

    @Test("The clocks are compared on the day of arrival: two zones can agree for half the year")
    func offsetAtArrival() {
        #expect(text(date("2026-01-15T19:00:00Z"), there: arizona, here: mountain) == "12:00 PM")
        #expect(text(date("2026-06-15T19:00:00Z"), there: arizona, here: mountain) == "1:00 PM (12:00 there)")
    }

    @Test("A place's time zone is asked for once, and again only after a failed try")
    func zoneIsKept() async {
        let name = "ArrivalClockTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        var asked = 0
        var answer: TimeZone?
        let place = CLLocationCoordinate2D(latitude: 40, longitude: -100)
        let zones = PlaceTimeZones(defaults: defaults) { _ in
            asked += 1
            return answer
        }
        #expect(await zones.zone(at: place) == nil)
        answer = central
        #expect(await zones.zone(at: place)?.identifier == central.identifier)
        #expect(await zones.zone(at: place)?.identifier == central.identifier)
        #expect(asked == 2)
    }

    @Test("The running drive's arrival shows the second clock as soon as the zone is known")
    func engineArrival() throws {
        let (engine, _, _) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: TestGeometry.path(legs: [(0, 3000)]), steps: [])
        #expect(!engine.arrivalTime.contains("there"))
        let arrival = try #require(engine.arrivalDate)
        let offset = TimeZone.current.secondsFromGMT(for: arrival)
        engine.destinationZone = TimeZone(secondsFromGMT: offset > 0 ? offset - 3600 : offset + 3600)
        #expect(engine.arrivalTime.hasSuffix(" there)"))
        engine.stopNavigation()
    }
}

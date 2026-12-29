import Testing
import Foundation
@testable import Steddi

@Suite("CarPlay time to the next maneuver")
struct CarPlayManeuverEstimateTests {

    private func seconds(_ meters: Double, mph: Double) -> TimeInterval {
        CarPlayGuidance.secondsToManeuver(meters: meters, speedMph: mph, tripMeters: 10_000, tripSeconds: 1_000)
    }

    @Test("Moving: the distance to the turn over the car's speed, not the whole trip's time")
    func moving() {
        #expect(seconds(300, mph: 60) > 10 && seconds(300, mph: 60) < 13)
        #expect(seconds(61, mph: 30) > 3 && seconds(61, mph: 30) < 6)
        #expect(seconds(6_100, mph: 30) > seconds(61, mph: 30) * 90)
    }

    @Test("At the turn, or past it, the time is zero")
    func atTheTurn() {
        #expect(seconds(0, mph: 60) == 0)
        #expect(seconds(-50, mph: 60) == 0)
    }

    @Test("Stopped at a red light: the trip's own pace, not zero")
    func stopped() {
        #expect(seconds(300, mph: 0) == 30)
        #expect(seconds(300, mph: 0.5) == 30)
    }
}

@Suite("MeasurementUnit.formatDistance")
struct MeasurementUnitFormatTests {

    @Test("Miles: short distance gets one decimal")
    func milesShort() {
        // 1609.34 m == 1.0 mi
        #expect(MeasurementUnit.miles.formatDistance(meters: 1609.34) == "1.0 mi")
    }

    @Test("Miles: long distance is a whole number")
    func milesLong() {
        // 32186.8 m == 20 mi
        #expect(MeasurementUnit.miles.formatDistance(meters: 32186.8) == "20 mi")
    }

    @Test("Kilometers: short distance gets one decimal in km")
    func kmShort() {
        // 1500 m == 1.5 km (must NOT render as miles)
        #expect(MeasurementUnit.kilometers.formatDistance(meters: 1500) == "1.5 km")
    }

    @Test("Kilometers: long distance is a whole number in km")
    func kmLong() {
        // 20000 m == 20 km
        #expect(MeasurementUnit.kilometers.formatDistance(meters: 20000) == "20 km")
    }

    @Test("Same input differs by unit preference")
    func differsByUnit() {
        let meters = 5000.0
        #expect(MeasurementUnit.miles.formatDistance(meters: meters) != MeasurementUnit.kilometers.formatDistance(meters: meters))
        #expect(MeasurementUnit.kilometers.formatDistance(meters: meters) == "5.0 km")
    }

    // Rounding (not truncation) above 10 units: Int(10.95) truncated to "10",
    // understating the distance by nearly a unit. .rounded() fixes it.
    @Test("Miles: 10.95 mi rounds up to 11 mi (not truncated to 10)")
    func milesRoundsUp() {
        #expect(MeasurementUnit.miles.formatDistance(meters: 10.95 * 1609.34) == "11 mi")
    }

    @Test("Miles: 10.4 mi rounds down to 10 mi")
    func milesRoundsDown() {
        #expect(MeasurementUnit.miles.formatDistance(meters: 10.4 * 1609.34) == "10 mi")
    }

    @Test("Kilometers: 10.95 km rounds up to 11 km")
    func kmRoundsUp() {
        #expect(MeasurementUnit.kilometers.formatDistance(meters: 10_950) == "11 km")
    }

    @Test("Kilometers: 10.4 km rounds down to 10 km")
    func kmRoundsDown() {
        #expect(MeasurementUnit.kilometers.formatDistance(meters: 10_400) == "10 km")
    }

    // Band-boundary edge: distances that round to 10 must use the whole-number
    // style ("10 km"), not the "%.1f" path that rendered a stray-decimal
    // "10.0 km". The whole/decimal decision is made off the rounded value.
    @Test("Kilometers: 9.95 km rounds to whole 10 km (no stray decimal)")
    func kmBoundary995() {
        #expect(MeasurementUnit.kilometers.formatDistance(meters: 9_950) == "10 km")
    }

    @Test("Kilometers: 9.99 km rounds to whole 10 km (no stray decimal)")
    func kmBoundary999() {
        #expect(MeasurementUnit.kilometers.formatDistance(meters: 9_990) == "10 km")
    }

    @Test("Kilometers: exactly 10.0 km is whole 10 km")
    func kmBoundary10() {
        #expect(MeasurementUnit.kilometers.formatDistance(meters: 10_000) == "10 km")
    }

    @Test("Miles: 9.95 mi rounds to whole 10 mi (no stray decimal)")
    func milesBoundary995() {
        #expect(MeasurementUnit.miles.formatDistance(meters: 9.95 * 1609.34) == "10 mi")
    }

    @Test("Miles: 9.99 mi rounds to whole 10 mi (no stray decimal)")
    func milesBoundary999() {
        #expect(MeasurementUnit.miles.formatDistance(meters: 9.99 * 1609.34) == "10 mi")
    }

    @Test("Miles: exactly 10.0 mi is whole 10 mi")
    func milesBoundary10() {
        #expect(MeasurementUnit.miles.formatDistance(meters: 10.0 * 1609.34) == "10 mi")
    }

    @Test("Just below the band: 9.4 km keeps one decimal")
    func kmBelowBand() {
        #expect(MeasurementUnit.kilometers.formatDistance(meters: 9_400) == "9.4 km")
    }
}

@Suite("MeasurementUnit.formatNavDistance")
struct MeasurementUnitNavFormatTests {

    // Band-boundary edge for the NAV formatter (the live HUD / Live Activity /
    // CarPlay / route-preview distance readout). Distances whose one-decimal
    // render crosses 10.0 must use the whole-number style ("10 mi"/"10 km"), not
    // the "%.1f" path that rendered a stray-decimal "10.0 mi". 9.95–9.99 sit in the
    // [9.95, 10.0) window that previously slipped through ("%.1f" of 9.97 rounds to
    // "10.0"); 9.9 stays "9.9 mi" because it does not cross 10.0 at one decimal.

    @Test("Miles: 9.95 mi rounds to whole 10 mi (no stray decimal)")
    func milesNavBoundary995() {
        #expect(MeasurementUnit.miles.formatNavDistance(meters: 9.95 * 1609.34) == "10 mi")
    }

    @Test("Miles: 9.97 mi rounds to whole 10 mi (no stray decimal)")
    func milesNavBoundary997() {
        #expect(MeasurementUnit.miles.formatNavDistance(meters: 9.97 * 1609.34) == "10 mi")
    }

    @Test("Miles: exactly 10.0 mi is whole 10 mi")
    func milesNavBoundary10() {
        #expect(MeasurementUnit.miles.formatNavDistance(meters: 10.0 * 1609.34) == "10 mi")
    }

    @Test("Kilometers: 9.95 km rounds to whole 10 km (no stray decimal)")
    func kmNavBoundary995() {
        #expect(MeasurementUnit.kilometers.formatNavDistance(meters: 9_950) == "10 km")
    }

    @Test("Kilometers: 9.97 km rounds to whole 10 km (no stray decimal)")
    func kmNavBoundary997() {
        #expect(MeasurementUnit.kilometers.formatNavDistance(meters: 9_970) == "10 km")
    }

    @Test("Kilometers: exactly 10.0 km is whole 10 km")
    func kmNavBoundary10() {
        #expect(MeasurementUnit.kilometers.formatNavDistance(meters: 10_000) == "10 km")
    }

    // A genuine one-decimal value just below the band must KEEP its decimal — the
    // band check operates at one-decimal precision, so 9.9 (which does not cross
    // 10.0 at one decimal) stays "9.9 mi"/"9.9 km" rather than being swept into the
    // whole-number path. Guards the band fix from over-rounding; this is also the
    // value the delegating NavigationEngine/NavigationStateManager.formatDistance
    // tests assert ("just under 10 miles shows one decimal").
    @Test("Miles: 9.9 mi keeps one decimal (9.9 mi)")
    func milesNav99KeepsDecimal() {
        #expect(MeasurementUnit.miles.formatNavDistance(meters: 9.9 * 1609.34) == "9.9 mi")
    }

    @Test("Kilometers: 9.9 km keeps one decimal (9.9 km)")
    func kmNav99KeepsDecimal() {
        #expect(MeasurementUnit.kilometers.formatNavDistance(meters: 9_900) == "9.9 km")
    }
}

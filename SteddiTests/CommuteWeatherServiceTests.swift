import Testing
import Foundation
import CoreLocation
#if canImport(WeatherKit)
import WeatherKit
#endif
@testable import Steddi

// MARK: - Helpers

/// Isolated UserDefaults suite per test so budget bookkeeping never collides.
private func freshDefaults() -> UserDefaults {
    let name = "weathertest.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
}

private func date(year: Int, month: Int, day: Int = 1) -> Date {
    Calendar.current.date(from: DateComponents(year: year, month: month, day: day))!
}

// MARK: - Budget Guard

@Suite("CommuteWeatherService budget guard")
struct WeatherBudgetTests {

    @Test("Fresh install starts with full monthly budget")
    func freshBudget() {
        let defaults = freshDefaults()
        let service = CommuteWeatherService(defaults: defaults, now: { date(year: 2026, month: 6) })
        #expect(service.budgetRemaining == CommuteWeatherService.monthlyBudget)
        #expect(service.hasBudget)
    }

    @Test("Budget resets on a new month")
    func budgetResetsNewMonth() {
        let defaults = freshDefaults()
        // Simulate a depleted budget recorded in May.
        defaults.set("2026-5", forKey: CommuteWeatherService.budgetMonthKey)
        defaults.set(0, forKey: CommuteWeatherService.budgetRemainingKey)

        // Init in June — rollover restores full budget.
        let service = CommuteWeatherService(defaults: defaults, now: { date(year: 2026, month: 6) })
        #expect(service.budgetRemaining == CommuteWeatherService.monthlyBudget)
    }

    @Test("Same-month depleted budget is preserved")
    func sameMonthDepletedPreserved() {
        let defaults = freshDefaults()
        defaults.set("2026-6", forKey: CommuteWeatherService.budgetMonthKey)
        defaults.set(5, forKey: CommuteWeatherService.budgetRemainingKey)

        let service = CommuteWeatherService(defaults: defaults, now: { date(year: 2026, month: 6) })
        #expect(service.budgetRemaining == 5)
        #expect(service.hasBudget)
    }

    @Test("Exhausted budget degrades to unavailable without a WeatherKit call")
    func exhaustedDegrades() async {
        let defaults = freshDefaults()
        defaults.set("2026-6", forKey: CommuteWeatherService.budgetMonthKey)
        defaults.set(0, forKey: CommuteWeatherService.budgetRemainingKey)

        let service = CommuteWeatherService(defaults: defaults, now: { date(year: 2026, month: 6) })
        #expect(!service.hasBudget)
        let condition = await service.condition(for: CLLocationCoordinate2D(latitude: 34, longitude: -118), until: .distantFuture)
        #expect(condition == .unavailable)
        // Budget never goes negative.
        #expect(service.budgetRemaining == 0)
    }
}

// MARK: - Cache Key

@Suite("CommuteWeatherService cache key")
struct WeatherCacheKeyTests {

    @Test("Nearby coordinates share a cache key")
    func nearbyShareKey() {
        let a = CommuteWeatherService.cacheKey(CLLocationCoordinate2D(latitude: 34.0512, longitude: -118.2491))
        let b = CommuteWeatherService.cacheKey(CLLocationCoordinate2D(latitude: 34.0498, longitude: -118.2503))
        #expect(a == b)
    }

    @Test("Distant coordinates use distinct keys")
    func distantDistinctKeys() {
        let a = CommuteWeatherService.cacheKey(CLLocationCoordinate2D(latitude: 34.05, longitude: -118.25))
        let b = CommuteWeatherService.cacheKey(CLLocationCoordinate2D(latitude: 40.71, longitude: -74.00))
        #expect(a != b)
    }
}

// MARK: - Worst-Condition Window Bounding

@Suite("CommuteWeatherService worst-condition window")
struct WeatherWorstConditionTests {

    private let clear: (severity: Steddi.WeatherSeverity, summary: String) = (.clear, "")
    private let heavyRain: (severity: Steddi.WeatherSeverity, summary: String) = (.harsh, "Heavy rain")
    private let steadyRain: (severity: Steddi.WeatherSeverity, summary: String) = (.moderate, "Steady rain")

    private func at(_ now: Date, plus hours: Double) -> Date {
        now.addingTimeInterval(hours * 3600)
    }

    @Test("A past harsh hour does NOT inflate severity (ignored below the lower bound)")
    func pastHarshIgnored() {
        let now = Date()
        // Heavy rain an hour ago that has since cleared; everything from now on is clear.
        let hourly: [(date: Date, severity: (severity: Steddi.WeatherSeverity, summary: String))] = [
            (at(now, plus: -1), heavyRain),
            (at(now, plus: 1), clear),
            (at(now, plus: 2), clear),
        ]
        let result = CommuteWeatherService.worstCondition(
            current: clear, hourly: hourly, now: now, until: at(now, plus: 3)
        )
        #expect(result.severity == .clear)
        #expect(result.summary.isEmpty)
    }

    @Test("Rain during the drive counts")
    func futureHarshReflected() {
        let now = Date()
        let hourly: [(date: Date, severity: (severity: Steddi.WeatherSeverity, summary: String))] = [
            (at(now, plus: -2), heavyRain),   // past — ignored
            (at(now, plus: 3), heavyRain),    // future — counts
        ]
        let result = CommuteWeatherService.worstCondition(
            current: clear, hourly: hourly, now: now, until: at(now, plus: 4)
        )
        #expect(result.severity == .harsh)
        #expect(result.summary == "Heavy rain")
    }

    @Test("At 7 AM, rain at 5 PM says nothing about the drive to work")
    func afterTheDriveExcluded() {
        let now = Date()
        let hourly: [(date: Date, severity: (severity: Steddi.WeatherSeverity, summary: String))] = [
            (at(now, plus: 0.5), steadyRain),
            (at(now, plus: 10), heavyRain),
        ]
        let result = CommuteWeatherService.worstCondition(
            current: clear, hourly: hourly, now: now, until: at(now, plus: 1)
        )
        #expect(result.severity == .moderate)
        #expect(result.summary == "Steady rain")
    }

    @Test("The hour under way counts; one that is over does not")
    func currentHour() {
        let now = Date()
        func worst(hourStarting hours: Double) -> Steddi.WeatherSeverity {
            CommuteWeatherService.worstCondition(
                current: clear, hourly: [(at(now, plus: hours), heavyRain)], now: now, until: at(now, plus: 1)
            ).severity
        }
        #expect(worst(hourStarting: -1) == .clear)
        #expect(worst(hourStarting: -0.5) == .harsh)
        #expect(worst(hourStarting: 0) == .harsh)
    }

    @Test("Current condition stands when no future hour is worse")
    func currentConditionStands() {
        let now = Date()
        let hourly: [(date: Date, severity: (severity: Steddi.WeatherSeverity, summary: String))] = [
            (at(now, plus: 1), clear),
            (at(now, plus: 2), steadyRain),
        ]
        let result = CommuteWeatherService.worstCondition(
            current: heavyRain, hourly: hourly, now: now, until: at(now, plus: 3)
        )
        #expect(result.severity == .harsh)
        #expect(result.summary == "Heavy rain")
    }
}

// MARK: - Severity Mapping (WeatherKit-gated)

#if canImport(WeatherKit)
@Suite("CommuteWeatherService severity mapping")
struct WeatherSeverityTests {

    @Test("A light breeze is no weather to warn about")
    func breeze() {
        let result = CommuteWeatherService.severity(
            precipMmPerHour: 0, temperatureC: 20, visibilityMeters: 12_000, windKmh: 22, condition: .breezy
        )
        #expect(result.severity == .clear)
    }

    @Test("Snow is always harsh")
    func snowHarsh() {
        let result = CommuteWeatherService.severity(
            precipMmPerHour: 0, temperatureC: 0, visibilityMeters: 10_000,
            windKmh: 0, condition: .snow
        )
        #expect(result.severity == .harsh)
        #expect(result.summary == "Snow expected")
    }

    @Test("Heavy rain over 25mm/hr is harsh")
    func heavyRainHarsh() {
        let result = CommuteWeatherService.severity(
            precipMmPerHour: 30, temperatureC: 15, visibilityMeters: 10_000,
            windKmh: 10, condition: .rain
        )
        #expect(result.severity == .harsh)
    }

    @Test("Extreme cold and heat are harsh")
    func extremeTemps() {
        let cold = CommuteWeatherService.severity(
            precipMmPerHour: 0, temperatureC: -15, visibilityMeters: 10_000, windKmh: 0, condition: .clear)
        let hot = CommuteWeatherService.severity(
            precipMmPerHour: 0, temperatureC: 42, visibilityMeters: 10_000, windKmh: 0, condition: .clear)
        #expect(cold.severity == .harsh)
        #expect(hot.severity == .harsh)
    }

    @Test("Low visibility and high wind are harsh")
    func visibilityWind() {
        let fog = CommuteWeatherService.severity(
            precipMmPerHour: 0, temperatureC: 15, visibilityMeters: 500, windKmh: 0, condition: .foggy)
        let gale = CommuteWeatherService.severity(
            precipMmPerHour: 0, temperatureC: 15, visibilityMeters: 10_000, windKmh: 60, condition: .windy)
        #expect(fog.severity == .harsh)
        #expect(gale.severity == .harsh)
    }

    @Test("Steady rain is moderate")
    func steadyRainModerate() {
        let result = CommuteWeatherService.severity(
            precipMmPerHour: 10, temperatureC: 15, visibilityMeters: 10_000, windKmh: 10, condition: .rain)
        #expect(result.severity == .moderate)
    }

    @Test("Clear calm conditions are clear")
    func clearConditions() {
        let result = CommuteWeatherService.severity(
            precipMmPerHour: 0, temperatureC: 20, visibilityMeters: 12_000, windKmh: 5, condition: .clear)
        #expect(result.severity == .clear)
        #expect(result.summary.isEmpty)
    }
}
#endif

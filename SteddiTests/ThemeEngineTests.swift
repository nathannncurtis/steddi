import Testing
import Foundation
import CoreLocation
import Observation
import UIKit
@testable import Steddi

@Suite("goldenHourFactor")
struct GoldenHourFactorTests {

    @Test("Peaks at the horizon")
    func peaksAtHorizon() {
        #expect(ThemeEngine.goldenHourFactor(forSolarElevation: 0) == 1)
    }

    @Test("Reaches zero exactly at the −8° lower edge")
    func zeroAtLowerEdge() {
        #expect(ThemeEngine.goldenHourFactor(forSolarElevation: -8) == 0)
    }

    @Test("Reaches zero exactly at the +10° upper edge")
    func zeroAtUpperEdge() {
        #expect(ThemeEngine.goldenHourFactor(forSolarElevation: 10) == 0)
    }

    @Test("Stays clamped to zero below the lower edge (regression: was 2.25 at −10°)")
    func clampedBelowLowerEdge() {
        for elevation in stride(from: -8.0, through: -90.0, by: -2.0) {
            let factor = ThemeEngine.goldenHourFactor(forSolarElevation: elevation)
            #expect(factor == 0, "expected 0 at \(elevation)°, got \(factor)")
        }
        // The specific value called out in review.
        #expect(ThemeEngine.goldenHourFactor(forSolarElevation: -10) == 0)
    }

    @Test("Stays clamped to zero above the upper edge")
    func clampedAboveUpperEdge() {
        for elevation in stride(from: 10.0, through: 90.0, by: 5.0) {
            #expect(ThemeEngine.goldenHourFactor(forSolarElevation: elevation) == 0)
        }
    }

    @Test("Never leaves [0, 1] across the full elevation range")
    func boundedEverywhere() {
        for elevation in stride(from: -90.0, through: 90.0, by: 0.5) {
            let factor = ThemeEngine.goldenHourFactor(forSolarElevation: elevation)
            #expect(factor >= 0 && factor <= 1, "out of range at \(elevation)°: \(factor)")
        }
    }

    @Test("Rises monotonically from the lower edge up to the horizon")
    func monotonicBelowHorizon() {
        var previous = -Double.infinity
        for elevation in stride(from: -8.0, through: 0.0, by: 0.25) {
            let factor = ThemeEngine.goldenHourFactor(forSolarElevation: elevation)
            #expect(factor >= previous, "not monotonic at \(elevation)°")
            previous = factor
        }
    }

    @Test("Falls monotonically from the horizon up to the upper edge")
    func monotonicAboveHorizon() {
        var previous = Double.infinity
        for elevation in stride(from: 0.0, through: 10.0, by: 0.25) {
            let factor = ThemeEngine.goldenHourFactor(forSolarElevation: elevation)
            #expect(factor <= previous, "not monotonic at \(elevation)°")
            previous = factor
        }
    }
}

// MARK: - Location-driven solar theming (vs the no-location 7am–7pm fallback)

/// `ThemeEngine.shared` previously got no working location provider, so dynamic
/// solar theming silently degraded to a fixed 7am–7pm clock and golden-hour
/// warmth never fired. These verify that WHEN a real coordinate is provided the
/// solar pipeline engages: the day-progress is the accurate solar value (not the
/// crude hour ramp) and golden-hour warmth is produced — neither of which the
/// location-less fallback path can do.
@Suite("ThemeEngine solar theming with a provided location")
struct ThemeEngineSolarTests {

    /// Equator / prime-meridian on the June solstice at 06:00 UTC: the sun sits
    /// exactly on the horizon (local solar hour 12 ± ... actually 06:00 → sunrise),
    /// elevation ≈ 0°, which is the peak of the golden-hour band.
    private static let equator = CLLocationCoordinate2D(latitude: 0, longitude: 0)
    private static func solsticeSunrise() -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal.date(from: DateComponents(year: 2026, month: 6, day: 21, hour: 6))!
    }

    @Test("Provided location yields solar elevation ≈ horizon, far from the fallback hours")
    func solarElevationFromLocation() {
        let elevation = ThemeEngine.computeSolarElevation(at: Self.equator, timestamp: Self.solsticeSunrise())
        // Sun on the horizon at this instant — solar, not the 7am/7pm clock.
        #expect(abs(elevation) < 1.0, "expected near-horizon elevation, got \(elevation)")
    }

    @Test("Solar day-progress differs from the fixed 7am–7pm fallback at the same instant")
    func solarDayProgressDiffersFromFallback() {
        let elevation = ThemeEngine.computeSolarElevation(at: Self.equator, timestamp: Self.solsticeSunrise())
        let solarProgress = ThemeEngine.dayProgress(forSolarElevation: elevation)

        // The fallback maps 06:00 (just before the 7am ramp) to ~full night (≈0),
        // while the real sun is on the horizon mid-twilight (≈0.65). They must
        // genuinely diverge — proving the engine uses the solar value, not the clock.
        let fallbackProgress = ThemeEngine.fallbackDayProgress(forHour: 6.0)
        #expect(abs(solarProgress - fallbackProgress) > 0.2,
                "solar \(solarProgress) should differ from 7-7 fallback \(fallbackProgress)")
    }

    @Test("Golden-hour warmth fires from a provided solar elevation but never from the fallback")
    func goldenHourWarmthGatedOnSolar() {
        let elevation = ThemeEngine.computeSolarElevation(at: Self.equator, timestamp: Self.solsticeSunrise())
        var components = DynamicThemeComponents()
        components.solarCycle = true

        // With a real solar elevation, golden-hour warmth engages.
        let withSolar = ThemeEngine.composeState(
            mode: .dynamic, components: components,
            solarElevation: elevation, fallbackHour: 6.0
        )
        #expect(withSolar.warmthVector != .zero, "golden-hour warmth should fire at the horizon")

        // The location-less fallback path (nil solar elevation) can NEVER produce
        // golden-hour warmth — the exact degradation the missing provider caused.
        let withoutSolar = ThemeEngine.composeState(
            mode: .dynamic, components: components,
            solarElevation: nil, fallbackHour: 6.0
        )
        #expect(withoutSolar.warmthVector == .zero, "fallback must not produce golden-hour warmth")
    }

    @Test("Engine built with a location provider feeds the solar value into its published state")
    @MainActor
    func engineWiresProvidedLocation() {
        // An engine GIVEN a location provider must compute solar-derived state and
        // golden-hour warmth — the regression was the shared singleton getting no
        // working provider at all.
        let engine = ThemeEngine(
            locationProvider: { Self.equator },
            now: { Self.solsticeSunrise() }
        )
        engine.baseMode = .dynamic
        var components = DynamicThemeComponents()
        components.solarCycle = true
        engine.dynamicComponents = components

        // Solar pipeline engaged: horizon sun => active solar transition + warmth.
        #expect(engine.currentState.warmthVector != .zero,
                "wired location should drive golden-hour warmth")
        #expect(engine.currentState.solarElevationNorm > 0.0 && engine.currentState.solarElevationNorm < 1.0,
                "twilight day-progress should be mid-range, got \(engine.currentState.solarElevationNorm)")
    }

    @Test("Engine with no location available still falls back to the clock (no warmth)")
    @MainActor
    func engineFallsBackWhenNoLocation() {
        // Genuinely no location: provider returns nil. The clock fallback must
        // still work — we keep it ONLY for the no-location case.
        let engine = ThemeEngine(
            locationProvider: { nil },
            now: { Self.solsticeSunrise() }
        )
        engine.baseMode = .dynamic
        var components = DynamicThemeComponents()
        components.solarCycle = true
        engine.dynamicComponents = components

        #expect(engine.currentState.warmthVector == .zero,
                "no location => no solar elevation => no golden-hour warmth")
    }
}

// MARK: - Readable text

@Suite("Theme text stays readable")
struct ThemeReadableTextTests {

    @Test("Text reads on every surface in all weather, at any sun height and tunnel depth",
          arguments: WeatherConditionSnapshot.Kind.allCases)
    func contrastEverywhere(kind: WeatherConditionSnapshot.Kind) {
        for greyMode in [false, true] {
            var components = DynamicThemeComponents()
            components.greyMode = greyMode
            for elevation in stride(from: -8.0, through: 12, by: 0.25) {
                for tunnel in stride(from: 0.0, through: 1, by: 0.1) {
                    let state = ThemeEngine.composeState(
                        mode: .dynamic, components: components,
                        solarElevation: elevation, fallbackHour: 12,
                        weatherCoefficients: WeatherKitService.coefficients(for: kind),
                        tunnelProgress: tunnel
                    )
                    let texts = [state.textPrimary, state.textSecondary, state.textMuted]
                    let onPrimary = texts.map { ContrastRatio.ratio($0, state.surfacePrimary) }.min() ?? 0
                    let onOthers = texts.flatMap {
                        [ContrastRatio.ratio($0, state.surfaceSecondary), ContrastRatio.ratio($0, state.surfaceElevated)]
                    }.min() ?? 0
                    if onPrimary < 4.5 || onOthers < 3 {
                        Issue.record("\(kind) sun \(elevation) tunnel \(tunnel): \(onPrimary), \(onOthers)")
                    }
                }
            }
        }
    }

    @Test("The fixed themes keep their own text colors", arguments: [
        (ThemeModeEx.dark, ThemePalette.dark), (.light, .light), (.grey, .grey),
    ])
    func fixedThemesUnchanged(mode: ThemeModeEx, palette: ThemePalette) {
        let state = ThemeEngine.composeState(
            mode: mode, components: DynamicThemeComponents(), solarElevation: 30, fallbackHour: 12
        )
        let pairs = [
            (state.textPrimary, palette.textPrimary),
            (state.textSecondary, palette.textSecondary),
            (state.textMuted, palette.textMuted),
        ]
        for (shown, expected) in pairs {
            #expect(abs(shown.r - expected.r) < 0.001)
            #expect(abs(shown.g - expected.g) < 0.001)
            #expect(abs(shown.b - expected.b) < 0.001)
        }
    }
}

// MARK: - Sun and clouds

@Suite("Sun and clouds")
struct SunAndCloudsTests {

    @Test("A rainy or snowy night is as dark as a clear one", arguments: WeatherConditionSnapshot.Kind.allCases)
    func cloudsAtNight(kind: WeatherConditionSnapshot.Kind) {
        func night(_ weather: WeatherThemeCoefficients) -> ThemeState {
            ThemeEngine.composeState(
                mode: .dynamic, components: DynamicThemeComponents(), solarElevation: -20, fallbackHour: 0,
                weatherCoefficients: weather
            )
        }
        #expect(night(WeatherKitService.coefficients(for: kind)).surfacePrimary == night(.neutral).surfacePrimary)
    }

    @Test("Noon follows the sun, which is early in November and late in February")
    func realNoon() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        func highest(month: Int, day: Int) throws -> Double {
            let noon = try #require(calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12)))
            let place = CLLocationCoordinate2D(latitude: 40, longitude: 0)
            let minutes = stride(from: -30.0, through: 30, by: 0.5)
            return try #require(minutes.max {
                ThemeEngine.computeSolarElevation(at: place, timestamp: noon.addingTimeInterval($0 * 60))
                    < ThemeEngine.computeSolarElevation(at: place, timestamp: noon.addingTimeInterval($1 * 60))
            })
        }
        #expect(abs(try highest(month: 11, day: 3) + 16.4) < 1.5)
        #expect(abs(try highest(month: 2, day: 11) - 14.2) < 1.5)
    }

    @Test("The rough place is whole degrees, and another time zone forgets it")
    func sunPlace() throws {
        let name = "sun-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let eastern = try #require(TimeZone(identifier: "America/New_York"))
        let central = try #require(TimeZone(identifier: "America/Chicago"))

        #expect(SunPlace.load(from: defaults, timeZone: eastern) == nil)
        SunPlace(CLLocationCoordinate2D(latitude: 40.689, longitude: -74.045), timeZone: eastern).save(to: defaults)
        let place = try #require(SunPlace.load(from: defaults, timeZone: eastern))
        #expect(place.latitude == 41 && place.longitude == -74)
        #expect(SunPlace.load(from: defaults, timeZone: central) == nil)
        #expect(SunPlace.load(from: defaults, timeZone: eastern) == nil)
    }

    @Test("A calm moment is standing still, or a turn far ahead with the last one behind")
    func calmMoment() {
        var moment = CalmMoment()
        let start = Date(timeIntervalSince1970: 1_750_000_000)
        func isCalm(turn: Int, metersToTurn: Double, speedMPS: Double, after seconds: TimeInterval) -> Bool {
            moment.isCalm(
                turn: turn, metersToTurn: metersToTurn, speedMPS: speedMPS, at: start.addingTimeInterval(seconds)
            )
        }
        #expect(!isCalm(turn: 3, metersToTurn: 2_000, speedMPS: 20, after: 0), "Just turned")
        #expect(isCalm(turn: 3, metersToTurn: 2_000, speedMPS: 20, after: 5))
        #expect(!isCalm(turn: 3, metersToTurn: 290, speedMPS: 20, after: 90))
        #expect(isCalm(turn: 3, metersToTurn: 290, speedMPS: 0, after: 95))
        #expect(!isCalm(turn: 4, metersToTurn: 2_000, speedMPS: 20, after: 100))
    }
}

// MARK: - Changes over time

/// Runs the engine's timer by hand.
@MainActor
private final class ManualClock {
    private(set) var now: Date
    private var pending: (at: Date, action: @MainActor () -> Void)?

    init(_ start: Date) { now = start }

    func schedule(_ interval: TimeInterval, _ action: @escaping @MainActor () -> Void) -> () -> Void {
        pending = (now.addingTimeInterval(interval), action)
        return { [weak self] in
            MainActor.assumeIsolated { self?.pending = nil }
        }
    }

    func run(for seconds: TimeInterval) {
        let end = now.addingTimeInterval(seconds)
        while let next = pending, next.at <= end {
            now = next.at
            pending = nil
            next.action()
        }
        now = end
    }
}

@MainActor
private final class MapStyle {
    var isDark: Bool
    var notices = 0
    init(isDark: Bool) { self.isDark = isDark }
}

@Suite("Theme changes over time", .serialized)
@MainActor
struct ThemeEngineTimeTests {

    private static let place = CLLocationCoordinate2D(latitude: 0, longitude: 0)

    private func date(hour: Int, minute: Int = 0) throws -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        return try #require(calendar.date(from: DateComponents(
            year: 2026, month: 3, day: 21, hour: hour, minute: minute
        )))
    }

    private func makeEngine(_ clock: ManualClock) -> ThemeEngine {
        let engine = ThemeEngine(
            locationProvider: { Self.place },
            now: { MainActor.assumeIsolated { clock.now } },
            schedule: { clock.schedule($0, $1) }
        )
        engine.baseMode = .dynamic
        engine.dynamicComponents = DynamicThemeComponents()
        return engine
    }

    /// Seconds until the words change side.
    private func untilFlip(_ engine: ThemeEngine, _ clock: ManualClock, atMost seconds: Int) -> Int? {
        let wasDark = engine.currentState.prefersDarkChrome
        for second in 1...seconds {
            clock.run(for: 1)
            if engine.currentState.prefersDarkChrome != wasDark { return second }
        }
        return nil
    }

    @Test("At dusk during a drive, the screen flips at a calm moment, or after 3 minutes")
    func flipWaits() throws {
        let free = ManualClock(try date(hour: 17, minute: 30))
        let natural = try #require(untilFlip(makeEngine(free), free, atMost: 5_400))

        // A turn is close for one minute, and then it is not.
        let waiting = ManualClock(try date(hour: 17, minute: 30))
        let engine = makeEngine(waiting)
        engine.isCalm = { false }
        waiting.run(for: Double(natural) + 60)
        #expect(!engine.currentState.prefersDarkChrome)
        #expect(ContrastRatio.ratio(engine.currentState.textPrimary, engine.currentState.surfacePrimary) >= 3.5)
        engine.isCalm = { true }
        waiting.run(for: 2)
        #expect(engine.currentState.prefersDarkChrome)

        let busy = ManualClock(try date(hour: 17, minute: 30))
        let neverCalm = makeEngine(busy)
        neverCalm.isCalm = { false }
        let flipped = try #require(untilFlip(neverCalm, busy, atMost: 5_400))
        #expect(flipped > natural + 170 && flipped < natural + 200)
    }

    @Test("A tunnel and a theme picked by hand never wait for a calm moment")
    func flipAtOnce() throws {
        let clock = ManualClock(try date(hour: 12))
        let engine = makeEngine(clock)
        engine.isCalm = { false }
        engine.setTunnel(isDetected: true)
        clock.run(for: 2)
        #expect(engine.currentState.prefersDarkChrome)
        engine.setTunnel(isDetected: false)
        clock.run(for: 6)
        #expect(!engine.currentState.prefersDarkChrome)
        engine.baseMode = .dark
        #expect(engine.currentState.prefersDarkChrome)
    }

    @Test("Before the first position, the sun is worked out from the last rough place")
    func opensInTheRightColors() throws {
        let clock = ManualClock(try date(hour: 12))
        // Noon in UTC is the middle of the night at the 180th meridian.
        let engine = ThemeEngine(
            locationProvider: { nil }, rememberedPlace: { CLLocationCoordinate2D(latitude: 0, longitude: 180) },
            now: { MainActor.assumeIsolated { clock.now } }, schedule: { clock.schedule($0, $1) }
        )
        engine.baseMode = .dynamic
        engine.dynamicComponents = DynamicThemeComponents()
        #expect(engine.currentState.solarElevationNorm == 0)
        #expect(engine.currentState.prefersDarkChrome)
    }

    private func show(_ kind: WeatherConditionSnapshot.Kind, on engine: ThemeEngine) {
        engine.setWeather(
            condition: WeatherConditionSnapshot(kind: kind),
            coefficients: WeatherKitService.coefficients(for: kind)
        )
    }

    @Test("The map follows the panels through sunrise and sunset",
          arguments: [WeatherConditionSnapshot.Kind.clear, .rain, .storm], [5, 17])
    func mapFollowsTheSun(kind: WeatherConditionSnapshot.Kind, startHour: Int) throws {
        let clock = ManualClock(try date(hour: startHour))
        let engine = makeEngine(clock)
        show(kind, on: engine)

        // The maps only look when told to.
        let map = MapStyle(isDark: engine.currentState.prefersDarkChrome)
        let observer = NotificationCenter.default.addObserver(
            forName: .steddiThemeModeChanged, object: nil, queue: nil
        ) { _ in
            MainActor.assumeIsolated {
                map.isDark = !ThemeMode.isDaytime
                map.notices += 1
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let sunRises = startHour < 12
        #expect(map.isDark == sunRises)
        clock.run(for: 2 * 3_600)
        #expect(map.isDark == !sunRises)
        #expect(map.isDark == engine.currentState.prefersDarkChrome)
        #expect(map.notices == 1)
    }

    @Test("The maps hear when the engine's first answer differs from the last colors shown")
    func firstAnswerIsAnnounced() throws {
        _ = makeEngine(ManualClock(try date(hour: 12)))
        #expect(ThemeMode.isDaytime)

        let map = MapStyle(isDark: false)
        let observer = NotificationCenter.default.addObserver(
            forName: .steddiThemeModeChanged, object: nil, queue: nil
        ) { _ in
            MainActor.assumeIsolated { map.isDark = !ThemeMode.isDaytime }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        _ = makeEngine(ManualClock(try date(hour: 0)))
        #expect(map.isDark)
    }

    @Test("A page left open changes its map when night falls")
    func openMapFollows() throws {
        _ = makeEngine(ManualClock(try date(hour: 12)))
        let map = ThemedMapView(frame: .zero)
        #expect(map.overrideUserInterfaceStyle == .light)
        _ = makeEngine(ManualClock(try date(hour: 0)))
        #expect(map.overrideUserInterfaceStyle == .dark)
    }

    @Test("The speed turns the same yellow and red on a gray day as on a clear one")
    func panelsIgnoreTheWeather() throws {
        let clock = ManualClock(try date(hour: 12))
        let engine = makeEngine(clock)
        show(.clear, on: engine)
        let clear = try #require(PanelColors.overMap)
        #expect(clear == .day)
        show(.fog, on: engine)
        clock.run(for: 20)
        #expect(engine.currentState.surfacePrimary.r < ThemePalette.light.surfacePrimary.r - 0.3)
        let fog = try #require(PanelColors.overMap)
        for hue in [SteddiTheme.warningAmberRGB, SteddiTheme.warmRedRGB] {
            #expect(fog.legible(hue) == clear.legible(hue))
        }
        // Still a yellow and a red, not two near-blacks.
        #expect(clear.legible(SteddiTheme.warningAmberRGB).r > 0.5)
        #expect(clear.legible(SteddiTheme.warmRedRGB).r > 0.65)
    }

    @Test("The car's weather and speed sit on the turn card's color, with words that read on it")
    func carCards() {
        let card = PanelColors.car
        #expect(card.surface == CarPlayScreen.cardColor)
        #expect(ContrastRatio.ratio(card.text, card.surface) >= ContrastRatio.aaBody)
        #expect(ContrastRatio.ratio(card.secondaryText, card.surface) >= ContrastRatio.aaBody)
    }

    private final class Flag: @unchecked Sendable {
        var isRaised = false
    }

    @Test("A page left open hears that light and dark flipped")
    func openPageHears() {
        let engine = ThemeEngine.shared
        let mode = engine.baseMode
        defer { engine.baseMode = mode }
        engine.baseMode = .light
        let flag = Flag()
        withObservationTracking {
            #expect(ThemeModeEx.dynamic.colorScheme == .light)
        } onChange: {
            flag.isRaised = true
        }
        engine.baseMode = .dark
        #expect(flag.isRaised)
        #expect(ThemeModeEx.dynamic.colorScheme == .dark)
    }

    @Test("Entering a tunnel at noon darkens in steps and takes the map with it")
    func tunnelFades() throws {
        let clock = ManualClock(try date(hour: 12))
        let engine = makeEngine(clock)
        #expect(!engine.currentState.prefersDarkChrome)

        engine.setTunnel(isDetected: true)
        var steps: Set<Double> = []
        for _ in 0..<20 {
            clock.run(for: 0.1)
            let progress = engine.currentState.tunnelTransitionProgress
            if progress > 0 && progress < 1 { steps.insert(progress) }
        }
        #expect(steps.count >= 4)
        #expect(engine.currentState.tunnelTransitionProgress == 1)
        #expect(engine.currentState.prefersDarkChrome)

        engine.setTunnel(isDetected: false)
        clock.run(for: 2)
        #expect(engine.currentState.tunnelTransitionProgress > 0)
        clock.run(for: 4)
        #expect(engine.currentState.tunnelTransitionProgress == 0)
        #expect(!engine.currentState.prefersDarkChrome)
    }

    @Test("The first weather fades in within two seconds")
    func firstWeatherFades() throws {
        let clock = ManualClock(try date(hour: 12))
        let engine = makeEngine(clock)
        let clear = engine.currentState.surfacePrimary.r
        show(.overcast, on: engine)
        #expect(engine.currentState.surfacePrimary.r == clear)
        clock.run(for: 0.8)
        let halfway = engine.currentState.surfacePrimary.r
        clock.run(for: 1.2)
        let overcast = engine.currentState.surfacePrimary.r
        #expect(halfway < clear)
        #expect(overcast < halfway)
        clock.run(for: 10)
        #expect(engine.currentState.surfacePrimary.r == overcast)
    }

    @Test("A change in the weather eases in")
    func weatherEases() throws {
        let clock = ManualClock(try date(hour: 12))
        let engine = makeEngine(clock)
        let clear = engine.currentState.surfacePrimary.r
        show(.clear, on: engine)
        #expect(engine.currentState.surfacePrimary.r == clear)

        show(.overcast, on: engine)
        #expect(engine.currentState.surfacePrimary.r == clear)
        clock.run(for: 4)
        let halfway = engine.currentState.surfacePrimary.r
        clock.run(for: 6)
        let overcast = engine.currentState.surfacePrimary.r
        #expect(halfway < clear)
        #expect(overcast < halfway)
    }
}

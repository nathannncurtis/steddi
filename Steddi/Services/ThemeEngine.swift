import SwiftUI
import CoreLocation
import Observation

// MARK: - Theme Domain Types

/// The weather as far as the theme cares. Holds no WeatherKit types, so it works without the entitlement.
struct WeatherConditionSnapshot: Equatable {
    enum Kind: String, CaseIterable {
        case clear, partlyCloudy, overcast, fog, rain, snow, storm, unknown
    }

    var kind: Kind = .unknown
    var temperatureF: Double?
    var fetchedAt: Date?
    /// Apple's symbol and words for it, day or night.
    var symbol: String?
    var summary: String?

    static let unknown = WeatherConditionSnapshot()

    /// In the unit the phone is set to, such as "52°".
    func temperatureText(locale: Locale = .autoupdatingCurrent) -> String? {
        guard let temperatureF else { return nil }
        let whole = FloatingPointFormatStyle<Double>().precision(.fractionLength(0))
        return Measurement(value: temperatureF, unit: UnitTemperature.fahrenheit).formatted(
            .measurement(width: .narrow, usage: .weather, numberFormatStyle: whole).locale(locale)
        )
    }
}

struct WeatherThemeCoefficients: Equatable {
    /// 0 = no pull, 1 = fully grey.
    var greyPull: Double = 0
    /// Negative darkens, positive brightens.
    var brightnessShift: Double = 0

    static let neutral = WeatherThemeCoefficients()
}

/// What counts as a normal day here: 65°F is warm in Anchorage and cool in Miami.
struct TemperatureNorm: Equatable {
    var typicalHighF: Double
    var typicalLowF: Double

    /// Continental-US average.
    static let nationalAverage = TemperatureNorm(typicalHighF: 65, typicalLowF: 45)
}

/// Every theme color at one moment.
struct ThemeState: Equatable {
    var surfacePrimary: RGBColor
    var surfaceSecondary: RGBColor
    var surfaceElevated: RGBColor
    var textPrimary: RGBColor
    var textSecondary: RGBColor
    var textMuted: RGBColor

    /// Offset already applied to the surfaces above.
    var warmthVector: SIMD3<Float> = .zero
    /// 0 = full night, 1 = full day.
    var solarElevationNorm: Double = 0
    var weatherCondition: WeatherConditionSnapshot = .unknown
    var isTunnelDetected: Bool = false
    var tunnelTransitionProgress: Double = 0
    /// True when the text is light. Panels, status bar and map all follow this one answer.
    var prefersDarkChrome: Bool = true

    init(palette: ThemePalette) {
        surfacePrimary = palette.surfacePrimary
        surfaceSecondary = palette.surfaceSecondary
        surfaceElevated = palette.surfaceElevated
        textPrimary = palette.textPrimary
        textSecondary = palette.textSecondary
        textMuted = palette.textMuted
        prefersDarkChrome = ThemeEngine.wantsLightText(on: palette.surfacePrimary)
    }
}

// MARK: - ThemeEngine

/// Turns the sun, weather, temperature and tunnels into one `ThemeState`. The services push
/// what they see; the engine eases toward it and tells the app when the colors change.
@Observable
@MainActor
final class ThemeEngine {
    static let shared = ThemeEngine()

    /// Runs the action once after the interval; the returned closure cancels it.
    typealias Scheduler = @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void

    /// `currentState` for the SteddiTheme colors, which are read off the main actor.
    /// A torn read can at worst mix two neighboring frames of color.
    nonisolated(unsafe) private(set) static var snapshot: ThemeState = ThemeEngine.bootstrapState()

    /// Bumped on every change; `ThemeRevisionTrait` carries it into the views so colors resolve again.
    nonisolated(unsafe) private(set) static var revision: Int = 0

    private(set) var currentState: ThemeState

    var baseMode: ThemeModeEx {
        didSet {
            guard baseMode != oldValue else { return }
            UserDefaults.standard.set(baseMode.rawValue, forKey: ThemeModeEx.defaultsKey)
            ThemeModeEx.syncLegacyShadow(baseMode)
            updateThemeState(byHand: true)
            NotificationCenter.default.post(name: .steddiThemeModeChanged, object: nil)
        }
    }

    var dynamicComponents: DynamicThemeComponents {
        didSet {
            guard dynamicComponents != oldValue else { return }
            dynamicComponents.save()
            updateThemeState(byHand: true)
        }
    }

    var isDynamicTheming: Bool { baseMode.isDynamic }

    // MARK: Inputs

    private(set) var weatherCondition: WeatherConditionSnapshot = .unknown
    private(set) var weatherCoefficients: WeatherThemeCoefficients = .neutral
    private(set) var currentTemperatureF: Double?
    private(set) var localNorm: TemperatureNorm?
    private(set) var isTunnelDetected = false
    /// During a drive, whether now is a good moment to flip between light and dark. Nil without a drive.
    @ObservationIgnored var isCalm: (@MainActor () -> Bool?)?
    @ObservationIgnored private var holdingSince: Date?

    // MARK: Eased values

    @ObservationIgnored private var tunnel = Ramp(at: 0)
    @ObservationIgnored private var greyPull = Ramp(at: 0)
    @ObservationIgnored private var brightnessShift = Ramp(at: 0)
    @ObservationIgnored private var temperature: Ramp?

    @ObservationIgnored private var cancelUpdate: (() -> Void)?
    @ObservationIgnored private var scheduledInterval: TimeInterval?
    @ObservationIgnored private var scheduleCount = 0
    private let schedule: Scheduler
    private let locationProvider: () -> CLLocationCoordinate2D?
    private let rememberedPlace: () -> CLLocationCoordinate2D?
    private let now: () -> Date
    private let normsProvider = LocalNormsProvider()

    init(
        locationProvider: (() -> CLLocationCoordinate2D?)? = nil,
        rememberedPlace: (() -> CLLocationCoordinate2D?)? = nil,
        now: @escaping () -> Date = { Date() },
        schedule: Scheduler? = nil
    ) {
        if let locationProvider {
            self.locationProvider = locationProvider
            self.rememberedPlace = rememberedPlace ?? { nil }
        } else {
            self.rememberedPlace = rememberedPlace ?? { SunPlace.load()?.coordinate }
            // A new manager's cached location is almost always nil, so the live feed's last fix goes first.
            let manager = CLLocationManager()
            self.locationProvider = { LastKnownLocation.current ?? manager.location?.coordinate }
        }
        self.now = now
        if let schedule {
            self.schedule = schedule
        } else {
            self.schedule = ThemeEngine.runLoopScheduler
        }
        baseMode = ThemeModeEx.current()
        dynamicComponents = DynamicThemeComponents.load()
        currentState = ThemeEngine.snapshot
        updateThemeState()
        if schedule == nil { followTheClock() }
    }

    /// A timer stands still while the phone sleeps, so opening the app in the morning would show the night's colors.
    private func followTheClock() {
        for name in [UIApplication.willEnterForegroundNotification, UIApplication.significantTimeChangeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateThemeState() }
            }
        }
    }

    // MARK: - Input setters

    func setWeather(condition: WeatherConditionSnapshot, coefficients: WeatherThemeCoefficients) {
        guard condition != weatherCondition || coefficients != weatherCoefficients else { return }
        // The first observation is what it already looks like outside, so it comes in quickly.
        let duration = weatherCondition.kind == .unknown ? Tuning.firstWeatherSeconds : Tuning.weatherSeconds
        weatherCondition = condition
        weatherCoefficients = coefficients
        let time = now()
        greyPull.move(to: coefficients.greyPull, over: duration, from: time)
        brightnessShift.move(to: coefficients.brightnessShift, over: duration, from: time)
        if let temp = condition.temperatureF { easeTemperature(to: temp) }
        updateThemeState()
    }

    func setTemperature(currentF: Double?, norm: TemperatureNorm?) {
        guard currentF != currentTemperatureF || norm != localNorm else { return }
        easeTemperature(to: currentF)
        localNorm = norm
        updateThemeState()
    }

    private func easeTemperature(to target: Double?) {
        currentTemperatureF = target
        guard let target else {
            temperature = nil
            return
        }
        guard temperature != nil else {
            temperature = Ramp(at: target)
            return
        }
        temperature?.move(to: target, over: Tuning.temperatureSeconds, from: now())
    }

    /// Darkens fast on the way in and lifts slowly on the way out, so a short dropout never flickers.
    func setTunnel(isDetected: Bool) {
        guard isDetected != isTunnelDetected else { return }
        isTunnelDetected = isDetected
        tunnel.move(
            to: isDetected ? 1 : 0,
            over: isDetected ? Tuning.tunnelEntrySeconds : Tuning.tunnelExitSeconds,
            from: now()
        )
        updateThemeState()
    }

    // MARK: - State computation

    /// Work out the colors for right now, publish them if they changed, and plan the next look.
    func updateThemeState() { updateThemeState(byHand: false) }

    private func updateThemeState(byHand: Bool) {
        let coordinate = locationProvider()
        let timestamp = now()
        let elevation = (coordinate ?? rememberedPlace()).map {
            Self.computeSolarElevation(at: $0, timestamp: timestamp)
        }

        func compose(lightText: Bool? = nil) -> ThemeState {
            Self.composeState(
                mode: baseMode,
                components: dynamicComponents,
                solarElevation: elevation,
                fallbackHour: Self.fractionalHour(of: timestamp),
                weatherCondition: weatherCondition,
                weatherCoefficients: WeatherThemeCoefficients(
                    greyPull: greyPull.value(at: timestamp),
                    brightnessShift: brightnessShift.value(at: timestamp)
                ),
                temperatureF: temperature?.value(at: timestamp),
                localNorm: localNorm ?? coordinate.map { normsProvider.getNormForToday(at: $0) },
                tunnelProgress: tunnel.value(at: timestamp),
                isTunnelDetected: isTunnelDetected,
                lightText: lightText
            )
        }

        var newState = compose()
        if !byHand, holdsFlip(to: newState, at: timestamp) {
            newState = compose(lightText: currentState.prefersDarkChrome)
        } else {
            holdingSince = nil
        }

        if newState != currentState {
            let chromeFlipped = newState.prefersDarkChrome != currentState.prefersDarkChrome
            currentState = newState
            Self.snapshot = newState
            Self.revision &+= 1
            NotificationCenter.default.post(name: .steddiDynamicThemeUpdated, object: nil)
            if chromeFlipped {
                NotificationCenter.default.post(name: .steddiThemeModeChanged, object: nil)
            }
        }

        scheduleNextUpdate(solarElevation: elevation, at: timestamp)
    }

    /// The page colors drift on while a flip waits; only the words, the map and the clock keep their side.
    private func holdsFlip(to next: ThemeState, at time: Date) -> Bool {
        guard next.prefersDarkChrome != currentState.prefersDarkChrome,
              !isTunnelDetected, !tunnel.isMoving(at: time), isCalm?() == false else { return false }
        let since = holdingSince ?? time
        holdingSince = since
        return abs(time.timeIntervalSince(since)) < Tuning.longestHold
    }

    /// `lightText` keeps the words light or dark whatever the surface asks for.
    nonisolated static func composeState(
        mode: ThemeModeEx,
        components: DynamicThemeComponents,
        solarElevation: Double?,
        fallbackHour: Double,
        weatherCondition: WeatherConditionSnapshot = .unknown,
        weatherCoefficients: WeatherThemeCoefficients = .neutral,
        temperatureF: Double? = nil,
        localNorm: TemperatureNorm? = nil,
        tunnelProgress: Double = 0,
        isTunnelDetected: Bool = false,
        lightText: Bool? = nil
    ) -> ThemeState {
        let dayProgress: Double
        if let solarElevation {
            dayProgress = Self.dayProgress(forSolarElevation: solarElevation)
        } else {
            dayProgress = Self.fallbackDayProgress(forHour: fallbackHour)
        }

        var progress: Double
        var throughGrey = false
        switch mode {
        case .dark:
            progress = 0
        case .light:
            progress = 1
        case .grey:
            progress = 0.5
            throughGrey = true
        case .dynamic:
            progress = components.solarCycle ? dayProgress : (dayProgress >= 0.5 ? 1 : 0)
            throughGrey = components.greyMode
        }

        var greyPull: Double = 0
        if mode == .dynamic && components.weatherResponse {
            // Clouds change the daylight, and at night there is none.
            greyPull = min(1, max(0, weatherCoefficients.greyPull)) * progress
            progress = min(1, max(0, progress * (1 + weatherCoefficients.brightnessShift)))
        }

        var palette = ThemePalette.blend(progress: progress, throughGrey: throughGrey)
        if greyPull > 0 {
            palette = ThemePalette.lerp(palette, .grey, greyPull)
        }

        let effectiveTunnel = (mode == .dynamic && components.tunnelDetection) ? min(1, max(0, tunnelProgress)) : 0
        if effectiveTunnel > 0 {
            palette = ThemePalette.lerp(palette, .dark, effectiveTunnel)
        }

        var warmth: Double = 0
        if mode == .dynamic && components.solarCycle, let solarElevation {
            warmth += Tuning.goldenHourWarmth * goldenHourFactor(forSolarElevation: solarElevation)
        }
        if mode == .dynamic && components.temperatureTinting,
           let temperatureF, let localNorm {
            warmth += Tuning.temperatureWarmth * temperatureWarmth(temperatureF: temperatureF, norm: localNorm)
        }
        warmth *= (1 - effectiveTunnel)
        let warmthVector = Self.warmthVector(for: warmth)
        if warmthVector != .zero {
            palette.surfacePrimary = palette.surfacePrimary.offset(by: warmthVector)
            palette.surfaceSecondary = palette.surfaceSecondary.offset(by: warmthVector)
            palette.surfaceElevated = palette.surfaceElevated.offset(by: warmthVector)
        }

        let isLight = lightText ?? wantsLightText(on: palette.surfacePrimary)
        var state = ThemeState(palette: withReadableText(palette, isLight: isLight))
        state.prefersDarkChrome = isLight
        state.warmthVector = warmthVector
        state.solarElevationNorm = dayProgress
        state.weatherCondition = weatherCondition
        state.isTunnelDetected = isTunnelDetected
        state.tunnelTransitionProgress = effectiveTunnel
        return state
    }

    // MARK: - Text

    nonisolated static func wantsLightText(on surface: RGBColor) -> Bool {
        ContrastRatio.relativeLuminance(surface) <= ContrastRatio.foregroundFlipLuminance
    }

    /// Text cannot be blended like the surfaces: dark text turning light passes through the
    /// surface color. Take the light or the dark set, then push each tier until it reads.
    private nonisolated static func withReadableText(_ blended: ThemePalette, isLight: Bool) -> ThemePalette {
        var base = ThemePalette.light
        if isLight {
            let dark = ContrastRatio.relativeLuminance(ThemePalette.dark.surfacePrimary)
            let grey = ContrastRatio.relativeLuminance(ThemePalette.grey.surfacePrimary)
            let surface = ContrastRatio.relativeLuminance(blended.surfacePrimary)
            base = ThemePalette.lerp(.dark, .grey, min(1, max(0, (surface - dark) / (grey - dark))))
        }

        func readable(_ text: RGBColor) -> RGBColor {
            let shift: (Double) -> RGBColor = {
                isLight ? ContrastRatio.lighten(text, by: $0) : ContrastRatio.darken(text, by: $0)
            }
            let reads: (RGBColor) -> Bool = {
                ContrastRatio.ratio($0, blended.surfacePrimary) >= ContrastRatio.aaBody
                    && ContrastRatio.ratio($0, blended.surfaceSecondary) >= ContrastRatio.aaLarge
                    && ContrastRatio.ratio($0, blended.surfaceElevated) >= ContrastRatio.aaLarge
            }
            if reads(text) { return text }
            var low = 0.0, high = 1.0
            for _ in 0..<12 {
                let middle = (low + high) / 2
                if reads(shift(middle)) { high = middle } else { low = middle }
            }
            return shift(high)
        }

        var palette = blended
        palette.textPrimary = readable(base.textPrimary)
        palette.textSecondary = readable(base.textSecondary)
        palette.textMuted = readable(base.textMuted)
        return palette
    }

    // MARK: - Solar math

    /// Degrees above the horizon: sin(el) = sin(lat)·sin(dec) + cos(lat)·cos(dec)·cos(hourAngle).
    nonisolated static func computeSolarElevation(
        at coordinate: CLLocationCoordinate2D,
        timestamp: Date
    ) -> Double {
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(identifier: "UTC") ?? TimeZone(secondsFromGMT: 0) ?? .gmt

        let dayOfYear = Double(utcCal.ordinality(of: .day, in: .year, for: timestamp) ?? 1)
        let declination = -23.44 * cos(2.0 * .pi / 365.0 * (dayOfYear + 10))

        let latRad = coordinate.latitude * .pi / 180
        let decRad = declination * .pi / 180

        let utcHour = Double(utcCal.component(.hour, from: timestamp))
            + Double(utcCal.component(.minute, from: timestamp)) / 60.0
            + Double(utcCal.component(.second, from: timestamp)) / 3600.0
        var localSolarHour = (utcHour + coordinate.longitude / 15.0 + sundialMinutes(dayOfYear: dayOfYear) / 60).truncatingRemainder(dividingBy: 24.0)
        if localSolarHour < 0 { localSolarHour += 24.0 }

        let hourAngleRad = (localSolarHour - 12.0) * 15.0 * .pi / 180.0
        let sinElevation = sin(latRad) * sin(decRad) + cos(latRad) * cos(decRad) * cos(hourAngleRad)
        return asin(min(1, max(-1, sinElevation))) * 180.0 / .pi
    }

    /// How far the sun runs ahead of the clock: +16 minutes in early November, −14 in mid-February.
    nonisolated static func sundialMinutes(dayOfYear: Double) -> Double {
        let angle = 2.0 * .pi * (dayOfYear - 81) / 364
        return 9.87 * sin(2 * angle) - 7.53 * cos(angle) - 1.5 * sin(angle)
    }

    /// The −6° to +4° band is about 45 minutes of sunrise or sunset at mid latitudes.
    nonisolated static func dayProgress(forSolarElevation elevation: Double) -> Double {
        smoothstep(elevation, from: Tuning.nightElevation, to: Tuning.dayElevation)
    }

    /// 1 at the horizon, 0 from +10° up and from −8° down.
    nonisolated static func goldenHourFactor(forSolarElevation elevation: Double) -> Double {
        let factor: Double
        if elevation >= 0 {
            factor = 1 - elevation / Tuning.goldenUpperElevation
        } else {
            factor = 1 + elevation / Tuning.goldenLowerElevation
        }
        return min(1, max(0, factor))
    }

    /// No-location fallback: 7am–7pm daytime with 45-minute ramps at each edge.
    nonisolated static func fallbackDayProgress(forHour hour: Double) -> Double {
        let ramp = 0.75 // 45 minutes
        let rise = smoothstep(hour, from: 7.0 - ramp / 2, to: 7.0 + ramp / 2)
        let set = smoothstep(hour, from: 19.0 - ramp / 2, to: 19.0 + ramp / 2)
        return rise * (1 - set)
    }

    nonisolated static func smoothstep(_ x: Double, from edge0: Double, to edge1: Double) -> Double {
        guard edge1 > edge0 else { return x < edge0 ? 0 : 1 }
        let t = min(1, max(0, (x - edge0) / (edge1 - edge0)))
        return t * t * (3 - 2 * t)
    }

    nonisolated static func fractionalHour(of date: Date) -> Double {
        let cal = Calendar.current
        return Double(cal.component(.hour, from: date))
            + Double(cal.component(.minute, from: date)) / 60.0
    }

    // MARK: - Warmth math

    /// −1 cool to +1 warm: 0 midway between the usual high and low, ±1 one full band out.
    nonisolated static func temperatureWarmth(temperatureF: Double, norm: TemperatureNorm) -> Double {
        let mid = (norm.typicalHighF + norm.typicalLowF) / 2
        let halfBand = max(5, (norm.typicalHighF - norm.typicalLowF) / 2)
        return min(1, max(-1, (temperatureF - mid) / (halfBand * 2)))
    }

    nonisolated static func warmthVector(for warmth: Double) -> SIMD3<Float> {
        let w = Float(min(1, max(-1, warmth)))
        guard w != 0 else { return .zero }
        return SIMD3<Float>(0.040 * w, 0.008 * w, -0.035 * w)
    }

    // MARK: - Cadence

    private func scheduleNextUpdate(solarElevation: Double?, at time: Date) {
        let interval: TimeInterval
        if tunnel.isMoving(at: time) {
            interval = Tuning.tunnelTick
        } else if greyPull.isMoving(at: time) || brightnessShift.isMoving(at: time)
                    || temperature?.isMoving(at: time) == true {
            interval = Tuning.weatherTick
        } else if holdingSince != nil {
            interval = Tuning.holdTick
        } else if isDynamicTheming, dynamicComponents.solarCycle, isTwilight(solarElevation) {
            interval = 10
        } else {
            interval = 300
        }

        if cancelUpdate != nil, scheduledInterval == interval { return }
        cancelUpdate?()
        scheduledInterval = interval
        scheduleCount += 1
        let turn = scheduleCount
        cancelUpdate = schedule(interval) { [weak self] in
            // A timer that fired just before it was cancelled still gets here.
            guard let self, self.scheduleCount == turn else { return }
            self.cancelUpdate = nil
            self.updateThemeState()
        }
    }

    /// Without a location the next fix may land in twilight, so keep looking.
    private func isTwilight(_ elevation: Double?) -> Bool {
        guard let elevation else { return true }
        return elevation > Tuning.nightElevation - 2 && elevation < Tuning.dayElevation + 2
    }

    private static let runLoopScheduler: Scheduler = { interval, action in
        let timer = Timer(timeInterval: interval, repeats: false) { _ in
            Task { @MainActor in action() }
        }
        timer.tolerance = interval * 0.1
        RunLoop.main.add(timer, forMode: .common)
        return { timer.invalidate() }
    }

    // MARK: - Bootstrap

    /// Colors for the first frame, before the engine exists.
    nonisolated private static func bootstrapState() -> ThemeState {
        let now = Date()
        return composeState(
            mode: ThemeModeEx.current(),
            components: DynamicThemeComponents.load(),
            solarElevation: SunPlace.load().map { computeSolarElevation(at: $0.coordinate, timestamp: now) },
            fallbackHour: fractionalHour(of: now)
        )
    }

    private enum Tuning {
        static let nightElevation: Double = -6
        static let dayElevation: Double = 4
        static let goldenUpperElevation: Double = 10
        static let goldenLowerElevation: Double = 8
        static let goldenHourWarmth: Double = 0.8
        static let temperatureWarmth: Double = 0.6
        static let tunnelEntrySeconds: TimeInterval = 1
        static let tunnelExitSeconds: TimeInterval = 5
        static let weatherSeconds: TimeInterval = 8
        static let firstWeatherSeconds: TimeInterval = 1.5
        static let temperatureSeconds: TimeInterval = 12
        static let tunnelTick: TimeInterval = 0.1
        static let weatherTick: TimeInterval = 0.2
        static let longestHold: TimeInterval = 180
        static let holdTick: TimeInterval = 1
    }
}

/// A value on its way to a target.
private struct Ramp {
    private var from: Double
    private var target: Double
    private var start = Date.distantPast
    private var duration: TimeInterval = 0

    init(at value: Double) {
        from = value
        target = value
    }

    mutating func move(to newTarget: Double, over seconds: TimeInterval, from time: Date) {
        guard newTarget != target else { return }
        from = value(at: time)
        target = newTarget
        start = time
        duration = seconds
    }

    func value(at time: Date) -> Double {
        guard isMoving(at: time) else { return target }
        return from + (target - from) * time.timeIntervalSince(start) / duration
    }

    /// A clock set back ends the move. Otherwise it would stand still until the old time comes round again.
    func isMoving(at time: Date) -> Bool {
        (0..<duration).contains(time.timeIntervalSince(start))
    }
}

// MARK: - Notifications

extension Notification.Name {
    /// Posted whenever any theme color changes.
    static let steddiDynamicThemeUpdated = Notification.Name("steddiDynamicThemeUpdated")
}

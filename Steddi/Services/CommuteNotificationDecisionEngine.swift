import Foundation

// MARK: - Weather Model (decoupled from WeatherKit)

/// A weather severity bucket the decision engine reasons over. Decoupled from
/// WeatherKit so the engine stays pure and testable — `CommuteWeatherService`
/// maps live WeatherKit data into this.
enum WeatherSeverity: Int, Comparable, Codable {
    case clear = 0       // nothing notable
    case minimal = 1     // light rain, breezy
    case moderate = 2    // steady rain, gusty wind, reduced visibility
    case harsh = 3       // heavy precip, snow, extreme temps, low visibility, high wind

    static func < (lhs: WeatherSeverity, rhs: WeatherSeverity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// A snapshot of weather conditions relevant to a commute. Produced by
/// `CommuteWeatherService` from WeatherKit and consumed by the decision engine.
struct WeatherCondition: Equatable {
    /// Overall severity bucket for the worst expected condition along the window.
    var severity: WeatherSeverity
    /// Short human phrase, e.g. "Snow expected" or "Heavy rain". Empty when clear.
    var summary: String
    /// Whether weather data was actually available. False means WeatherKit was
    /// unavailable / over budget / errored — the engine then ignores weather.
    var available: Bool

    static let unavailable = WeatherCondition(severity: .clear, summary: "", available: false)
    static let clear = WeatherCondition(severity: .clear, summary: "", available: true)
}

/// The user's chosen weather sensitivity (mirrors the Settings picker). The
/// engine notifies on weather only when the condition meets or exceeds this.
enum WeatherSensitivity: String, CaseIterable, Codable {
    case minimal
    case moderate
    case harsh

    var threshold: WeatherSeverity {
        switch self {
        case .minimal: return .minimal
        case .moderate: return .moderate
        case .harsh: return .harsh
        }
    }

    var displayName: String {
        switch self {
        case .minimal: return "Any rain or wind"
        case .moderate: return "Steady rain and up"
        case .harsh: return "Severe weather only"
        }
    }
}

// MARK: - Decision Types

/// When the driver is expected to set off. Learned times are exact; a schedule
/// rule covers its whole range, because any time inside it is a normal departure.
struct DepartureWindow: Equatable, Sendable {
    let opens: Date
    let closes: Date

    var isExact: Bool { opens == closes }

    static func exactly(_ date: Date) -> DepartureWindow {
        DepartureWindow(opens: date, closes: date)
    }
}

/// What kind of notification we'd send — drives copy.
enum NotificationActionType: Equatable {
    case leaveEarly
    case harshWeather
    case combinedDelay
}

/// The decision engine's verdict for a single commute evaluation.
enum NotificationDecision: Equatable {
    case skip(reason: String)
    /// `minutesEarly` is how much earlier to leave, or nil for a weather-only heads up.
    case notify(message: String, actionType: NotificationActionType, minutesEarly: Int?)
}

// MARK: - Decision Engine

/// Pure logic for deciding whether to alert the driver to leave early. Every input is passed in.
struct CommuteNotificationDecisionEngine {

    // MARK: Tuning Constants

    static let trafficDelayThreshold: Double = 0.20

    static let trafficDelayHardFloorMinutes: Int = 6

    // Lower than the traffic-only threshold because harsh weather is itself a signal.
    static let weatherDelayThreshold: Double = 0.15

    // iOS picks the real wake time, so checks start this much before the lead time.
    static let departureWindowMinutes: Int = 30

    static let cooldownSeconds: TimeInterval = 2 * 60 * 60

    // MARK: Inputs

    struct Input {
        var notificationsEnabled: Bool
        var globallyEnabled: Bool
        /// How long before departure alerts may start. It never changes how early we say to leave.
        var leadMinutes: Int
        var quietHoursStart: Int?
        var quietHoursEnd: Int?
        /// Empty when there is no learned pattern and no schedule.
        var departures: [DepartureWindow]
        var currentETA: TimeInterval?
        var typicalDuration: TimeInterval?
        var weather: WeatherCondition
        var weatherSensitivity: WeatherSensitivity
        var lastNotificationTime: Date?
        var now: Date
        var destinationName: String
    }

    // MARK: Evaluate

    static func evaluate(_ input: Input) -> NotificationDecision {
        guard input.globallyEnabled else { return .skip(reason: "notifications disabled globally") }
        guard input.notificationsEnabled else { return .skip(reason: "notifications disabled for this commute") }

        let cal = Calendar.current
        let hour = cal.component(.hour, from: input.now)

        if isWithinQuietHours(hour: hour, start: input.quietHoursStart, end: input.quietHoursEnd) {
            return .skip(reason: "within quiet hours")
        }

        // Resets at midnight so a late alert never mutes the next morning.
        if let last = input.lastNotificationTime,
           cal.isDate(last, inSameDayAs: input.now),
           input.now.timeIntervalSince(last) < cooldownSeconds {
            return .skip(reason: "within cooldown window")
        }

        guard !input.departures.isEmpty else {
            return .skip(reason: "no learned pattern or schedule for today")
        }

        guard let departure = approachingDeparture(
            now: input.now, departures: input.departures, leadMinutes: input.leadMinutes
        ) else {
            return .skip(reason: "not approaching an expected departure")
        }

        let delayFraction = Self.delayFraction(eta: input.currentETA, typical: input.typicalDuration)
        let delayMinutes = Self.delayMinutes(eta: input.currentETA, typical: input.typicalDuration) ?? 0

        let trafficTriggered = (delayFraction ?? 0) >= trafficDelayThreshold
            && delayMinutes >= trafficDelayHardFloorMinutes

        // With no ETA to check against, harsh weather stands alone.
        let weatherTriggered = input.weather.available
            && input.weather.severity >= input.weatherSensitivity.threshold
            && (delayFraction ?? weatherDelayThreshold) >= weatherDelayThreshold

        let minutesEarly = roundedUpToFive(delayMinutes)
        let delayText = NavigationAttributes.ContentState.duration(minutes: delayMinutes)
        let advice = leaveAdvice(minutesEarly: minutesEarly, departure: departure, now: input.now)

        switch (trafficTriggered, weatherTriggered) {
        case (true, true):
            let phrase = input.weather.summary.isEmpty
                ? "Rough weather" : input.weather.summary.replacingOccurrences(of: " expected", with: "")
            return .notify(
                message: "\(phrase) and about \(delayText) slower than usual to \(input.destinationName).\(advice)",
                actionType: .combinedDelay,
                minutesEarly: minutesEarly
            )
        case (true, false):
            return .notify(
                message: "About \(delayText) slower than usual to \(input.destinationName).\(advice)",
                actionType: .leaveEarly,
                minutesEarly: minutesEarly
            )
        case (false, true):
            let phrase = input.weather.summary.isEmpty ? "Rough weather expected" : input.weather.summary
            return .notify(
                message: "\(phrase) on your way to \(input.destinationName).",
                actionType: .harshWeather,
                minutesEarly: nil
            )
        case (false, false):
            return .skip(reason: "no traffic delay or harsh weather")
        }
    }

    // MARK: - Helpers (internal for testing)

    /// Inclusive of start, exclusive of end. Handles bands that cross midnight.
    static func isWithinQuietHours(hour: Int, start: Int?, end: Int?) -> Bool {
        guard let start, let end else { return false }
        if start == end { return false }
        if start < end { return hour >= start && hour < end }
        return hour >= start || hour < end
    }

    /// When checks for a departure may begin.
    static func checksBegin(for departure: DepartureWindow, leadMinutes: Int) -> Date {
        departure.opens.addingTimeInterval(TimeInterval(-(leadMinutes + departureWindowMinutes) * 60))
    }

    /// The departure `now` is close enough to for an alert to be useful, if any.
    static func approachingDeparture(
        now: Date,
        departures: [DepartureWindow],
        leadMinutes: Int
    ) -> DepartureWindow? {
        departures
            .filter { now >= checksBegin(for: $0, leadMinutes: leadMinutes) && now <= $0.closes }
            .min { $0.closes < $1.closes }
    }

    static func delayFraction(eta: TimeInterval?, typical: TimeInterval?) -> Double? {
        guard let eta, let typical, typical > 0 else { return nil }
        return (eta - typical) / typical
    }

    static func delayMinutes(eta: TimeInterval?, typical: TimeInterval?) -> Int? {
        guard let eta, let typical, typical > 0 else { return nil }
        return Int((eta - typical) / 60.0)
    }

    static func roundedUpToFive(_ minutes: Int) -> Int {
        max(0, (minutes + 4) / 5 * 5)
    }

    private static func leaveAdvice(minutesEarly: Int, departure: DepartureWindow, now: Date) -> String {
        guard departure.isExact else { return "" }
        let leaveBy = departure.opens.addingTimeInterval(TimeInterval(-minutesEarly * 60))
        guard leaveBy > now else { return " Leave now to arrive close to your usual time." }
        return " Leave by \(leaveBy.formatted(date: .omitted, time: .shortened)) to arrive at your usual time."
    }
}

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
enum NotificationActionType: Equatable, Sendable {
    case leaveEarly
    case harshWeather
    case combinedDelay
}

/// What today's drive time is held against.
enum DelayBasis: Equatable {
    /// Traffic on earlier days at this time.
    case usual
    /// The saved route's own time, which may have no traffic in it.
    case saved
}

struct CommuteAdvice: Equatable, Sendable {
    let words: LeaveWords
    let actionType: NotificationActionType
    let delayMinutes: Int
    /// How much earlier to leave, or nil for a weather-only heads up.
    let minutesEarly: Int?
}

/// What an alert that is already out was about.
enum EarlierNews: Equatable {
    case traffic
    case weather
}

/// The decision engine's verdict for a single commute evaluation.
enum NotificationDecision: Equatable {
    case skip(reason: String)
    /// What the driver was told before no longer holds.
    case eased
    case notify(CommuteAdvice)
}

// MARK: - Decision Engine

/// Pure logic for deciding whether to alert the driver to leave early. Every input is passed in.
struct CommuteNotificationDecisionEngine {

    // MARK: Tuning Constants

    static let trafficDelayThreshold: Double = 0.20

    static let trafficDelayHardFloorMinutes: Int = 6

    // A saved time may come from an empty road, so it takes much more to call traffic heavy.
    static let savedTimeDelayThreshold: Double = 0.50
    static let savedTimeDelayFloorMinutes: Int = 15

    // An alert that is already out stays until the delay is smaller than either of these.
    static let easedDelayThreshold: Double = 0.10
    static let easedDelayFloorMinutes: Int = 3

    // Lower than the traffic-only threshold because harsh weather is itself a signal.
    static let weatherDelayThreshold: Double = 0.15

    // iOS picks the real wake time, so checks start this much before the lead time.
    static let departureWindowMinutes: Int = 30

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
        var basis = DelayBasis.usual
        var weather: WeatherCondition
        var weatherSensitivity: WeatherSensitivity
        var earlier: EarlierNews?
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

        let neededShare: Double
        let neededMinutes: Int
        switch (input.basis, input.earlier) {
        case (.saved, _):
            neededShare = savedTimeDelayThreshold
            neededMinutes = savedTimeDelayFloorMinutes
        case (.usual, .traffic):
            neededShare = easedDelayThreshold
            neededMinutes = easedDelayFloorMinutes
        case (.usual, _):
            neededShare = trafficDelayThreshold
            neededMinutes = trafficDelayHardFloorMinutes
        }
        let trafficTriggered = (delayFraction ?? 0) >= neededShare && delayMinutes >= neededMinutes

        // With no ETA to check against, harsh weather stands alone.
        let weatherTriggered = input.weather.available
            && input.weather.severity >= input.weatherSensitivity.threshold
            && (delayFraction ?? weatherDelayThreshold) >= weatherDelayThreshold

        guard trafficTriggered || weatherTriggered else {
            let isKnown = delayFraction != nil || (input.earlier == .weather && input.weather.available)
            return input.earlier != nil && isKnown
                ? .eased
                : .skip(reason: "no traffic delay or harsh weather")
        }
        return .notify(advice(
            input, departure: departure, delayMinutes: delayMinutes,
            hasTraffic: trafficTriggered, hasWeather: weatherTriggered
        ))
    }

    private static func advice(
        _ input: Input, departure: DepartureWindow, delayMinutes: Int, hasTraffic: Bool, hasWeather: Bool
    ) -> CommuteAdvice {
        let place = input.destinationName
        var lines: [String] = []
        if let eta = input.currentETA {
            if input.basis == .usual, delayMinutes > 0 {
                lines.append("About \(NavigationAttributes.ContentState.duration(minutes: delayMinutes)) slower than usual.")
            } else if hasTraffic {
                let minutes = NavigationAttributes.ContentState.minutes(seconds: eta)
                lines.append("About \(NavigationAttributes.ContentState.duration(minutes: minutes)) right now.")
            }
        }
        let weather = hasWeather
            ? ["\(input.weather.summary.isEmpty ? "Rough weather" : input.weather.summary) at \(place)."]
            : []

        guard hasTraffic else {
            return CommuteAdvice(
                words: LeaveWords(
                    title: "Heads up before you head out", detail: (weather + lines).joined(separator: " "),
                    destinationName: place
                ),
                actionType: .harshWeather, delayMinutes: max(0, delayMinutes), minutesEarly: nil
            )
        }

        let minutesEarly = roundedUpToFive(delayMinutes)
        let title: String
        var leaveBy: Date?
        if input.basis == .saved {
            title = "Heavy traffic to \(place)"
        } else {
            title = "\(NavigationAttributes.ContentState.duration(minutes: delayMinutes)) slower to \(place) right now"
            if departure.isExact {
                leaveBy = departure.opens.addingTimeInterval(TimeInterval(-minutesEarly * 60))
            } else {
                let minutes = NavigationAttributes.ContentState.minutes(seconds: input.currentETA ?? 0)
                lines = ["The drive takes about \(NavigationAttributes.ContentState.duration(minutes: minutes))."]
            }
        }
        return CommuteAdvice(
            words: LeaveWords(
                title: title, detail: (lines + weather).joined(separator: " "), leaveBy: leaveBy,
                driveSeconds: input.currentETA, destinationName: place
            ),
            actionType: hasWeather ? .combinedDelay : .leaveEarly, delayMinutes: delayMinutes,
            minutesEarly: minutesEarly
        )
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
}

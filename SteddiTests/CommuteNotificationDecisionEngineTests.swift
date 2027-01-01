import Testing
import Foundation
@testable import Steddi

// MARK: - Helpers

/// June 8, 2026 is a Monday. Build a date at a given hour/minute.
private func at(day: Int = 8, hour: Int, minute: Int = 0) throws -> Date {
    let comps = DateComponents(year: 2026, month: 6, day: day, hour: hour, minute: minute)
    return try #require(Calendar.current.date(from: comps))
}

/// A baseline input: notifications on, 15 min lead, no quiet hours, a learned
/// 7am departure, 20 min usual drive, clear weather, nothing said yet, "now"
/// inside the departure window (6:50am). Override fields per test.
private func baseInput(
    notificationsEnabled: Bool = true,
    globallyEnabled: Bool = true,
    leadMinutes: Int = 15,
    quietHoursStart: Int? = nil,
    quietHoursEnd: Int? = nil,
    expectedDepartureHours: [Int] = [7],
    currentETA: TimeInterval? = nil,
    typicalDuration: TimeInterval? = 20 * 60,
    weather: WeatherCondition = .clear,
    weatherSensitivity: WeatherSensitivity = .harsh,
    basis: DelayBasis = .usual,
    earlier: EarlierNews? = nil,
    now: Date,
    destinationName: String = "Work"
) -> CommuteNotificationDecisionEngine.Input {
    let departures = expectedDepartureHours
        .compactMap { Calendar.current.date(bySettingHour: $0, minute: 0, second: 0, of: now) }
        .map(DepartureWindow.exactly)
    return CommuteNotificationDecisionEngine.Input(
        notificationsEnabled: notificationsEnabled,
        globallyEnabled: globallyEnabled,
        leadMinutes: leadMinutes,
        quietHoursStart: quietHoursStart,
        quietHoursEnd: quietHoursEnd,
        departures: departures,
        currentETA: currentETA,
        typicalDuration: typicalDuration,
        basis: basis,
        weather: weather,
        weatherSensitivity: weatherSensitivity,
        earlier: earlier,
        now: now,
        destinationName: destinationName
    )
}

private func evaluated(_ input: CommuteNotificationDecisionEngine.Input) -> CommuteAdvice? {
    guard case .notify(let advice) = CommuteNotificationDecisionEngine.evaluate(input) else { return nil }
    return advice
}

// MARK: - Master Switches

@Suite("DecisionEngine master switches")
struct DecisionEngineSwitchTests {

    @Test("Globally disabled skips")
    func globallyDisabled() throws {
        let input = baseInput(globallyEnabled: false, currentETA: 40 * 60, now: try at(hour: 6, minute: 50))
        guard case .skip = CommuteNotificationDecisionEngine.evaluate(input) else {
            Issue.record("expected skip"); return
        }
    }

    @Test("Per-commute disabled skips")
    func commuteDisabled() throws {
        let input = baseInput(notificationsEnabled: false, currentETA: 40 * 60, now: try at(hour: 6, minute: 50))
        guard case .skip = CommuteNotificationDecisionEngine.evaluate(input) else {
            Issue.record("expected skip"); return
        }
    }
}

// MARK: - Quiet Hours

@Suite("DecisionEngine quiet hours")
struct DecisionEngineQuietHoursTests {

    @Test("Same-day quiet band suppresses")
    func sameDayBand() {
        #expect(CommuteNotificationDecisionEngine.isWithinQuietHours(hour: 3, start: 1, end: 5))
        #expect(!CommuteNotificationDecisionEngine.isWithinQuietHours(hour: 6, start: 1, end: 5))
    }

    @Test("Wraparound band spans midnight")
    func wraparoundBand() {
        // 22..7 covers 23 and 2, not 9
        #expect(CommuteNotificationDecisionEngine.isWithinQuietHours(hour: 23, start: 22, end: 7))
        #expect(CommuteNotificationDecisionEngine.isWithinQuietHours(hour: 2, start: 22, end: 7))
        #expect(!CommuteNotificationDecisionEngine.isWithinQuietHours(hour: 9, start: 22, end: 7))
    }

    @Test("Start equal to end is an empty band")
    func emptyBand() {
        #expect(!CommuteNotificationDecisionEngine.isWithinQuietHours(hour: 5, start: 5, end: 5))
    }

    @Test("nil bounds never quiet")
    func nilBounds() {
        #expect(!CommuteNotificationDecisionEngine.isWithinQuietHours(hour: 3, start: nil, end: nil))
        #expect(!CommuteNotificationDecisionEngine.isWithinQuietHours(hour: 3, start: 1, end: nil))
    }

    @Test("Departure inside quiet hours skips even with heavy traffic")
    func departureInQuietHours() throws {
        // 7am departure, quiet hours 6..8, heavy traffic — still skip.
        let input = baseInput(
            quietHoursStart: 6, quietHoursEnd: 8,
            currentETA: 40 * 60, now: try at(hour: 6, minute: 50)
        )
        guard case .skip(let reason) = CommuteNotificationDecisionEngine.evaluate(input) else {
            Issue.record("expected skip"); return
        }
        #expect(reason.contains("quiet"))
    }
}

// MARK: - After an alert went out

@Suite("DecisionEngine follow-ups")
struct DecisionEngineFollowUpTests {

    @Test("An alert stays while there is still a delay, and goes when the traffic clears")
    func staysThenGoes() throws {
        let now = try at(hour: 6, minute: 50)
        let shrunk = baseInput(currentETA: 24 * 60, earlier: .traffic, now: now)
        #expect(evaluated(shrunk)?.delayMinutes == 4)
        let cleared = baseInput(currentETA: 22 * 60, earlier: .traffic, now: now)
        #expect(CommuteNotificationDecisionEngine.evaluate(cleared) == .eased)
        let unknown = baseInput(currentETA: nil, earlier: .traffic, now: now)
        #expect(CommuteNotificationDecisionEngine.evaluate(unknown) != .eased)
    }

    @Test("A weather alert goes when the forecast clears")
    func weatherClears() throws {
        let input = baseInput(currentETA: nil, earlier: .weather, now: try at(hour: 6, minute: 50))
        #expect(CommuteNotificationDecisionEngine.evaluate(input) == .eased)
    }
}

// MARK: - Before the usual time is known

@Suite("DecisionEngine saved time")
struct DecisionEngineSavedTimeTests {

    @Test("A rush hour that is 40% over the route's saved time is no news")
    func ordinaryRushHour() throws {
        let input = baseInput(
            currentETA: 42 * 60, typicalDuration: 30 * 60, basis: .saved, now: try at(hour: 6, minute: 50)
        )
        #expect(evaluated(input) == nil)
    }

    @Test("Traffic far over the saved time is told with the plain time and no \"usual\"")
    func heavyTraffic() throws {
        let now = try at(hour: 6, minute: 50)
        let input = baseInput(currentETA: 41 * 60, typicalDuration: 24 * 60, basis: .saved, now: now)
        let text = try #require(evaluated(input)).words.text(at: now)
        #expect(text.title == "Heavy traffic to Work")
        #expect(text.body == "About 41 min right now.")
    }
}

// MARK: - Zero History / Departure Window

@Suite("DecisionEngine departure window & zero history")
struct DecisionEngineDepartureTests {

    @Test("No pattern and no schedule skips")
    func zeroHistory() throws {
        let input = baseInput(expectedDepartureHours: [], currentETA: 40 * 60, now: try at(hour: 6, minute: 50))
        guard case .skip(let reason) = CommuteNotificationDecisionEngine.evaluate(input) else {
            Issue.record("expected skip"); return
        }
        #expect(reason.contains("no learned pattern"))
    }

    @Test("Schedule-only fallback still evaluates when in window")
    func scheduleFallback() throws {
        let input = baseInput(
            expectedDepartureHours: [7],
            currentETA: 40 * 60, now: try at(hour: 6, minute: 50)
        )
        guard case .notify = CommuteNotificationDecisionEngine.evaluate(input) else {
            Issue.record("expected notify on schedule fallback"); return
        }
    }

    @Test("Too early for departure skips")
    func tooEarly() throws {
        // 7am departure, 15 lead + 30 slack => window opens 6:15. 5:00 is too early.
        let input = baseInput(currentETA: 40 * 60, now: try at(hour: 5, minute: 0))
        guard case .skip(let reason) = CommuteNotificationDecisionEngine.evaluate(input) else {
            Issue.record("expected skip"); return
        }
        #expect(reason.contains("approaching"))
    }

    @Test("After departure skips")
    func afterDeparture() throws {
        let input = baseInput(currentETA: 40 * 60, now: try at(hour: 7, minute: 30))
        guard case .skip = CommuteNotificationDecisionEngine.evaluate(input) else {
            Issue.record("expected skip"); return
        }
    }

    @Test("Checks open 45 minutes before departure with a 15 minute lead")
    func approachingWindow() throws {
        let departure = DepartureWindow.exactly(try at(hour: 7))
        let approaching = { (now: Date) in
            CommuteNotificationDecisionEngine.approachingDeparture(now: now, departures: [departure], leadMinutes: 15)
        }
        let at6_20 = try at(hour: 6, minute: 20)
        #expect(approaching(at6_20) == departure)
        let at6_0 = try at(hour: 6, minute: 0)
        #expect(approaching(at6_0) == nil)
        let at7_0 = try at(hour: 7, minute: 0)
        #expect(approaching(at7_0) == departure)
        let at7_1 = try at(hour: 7, minute: 1)
        #expect(approaching(at7_1) == nil)
    }

    @Test("A schedule range stays open until it ends")
    func rangeStaysOpen() throws {
        let range = DepartureWindow(opens: try at(hour: 6), closes: try at(hour: 10))
        let now = try at(hour: 9, minute: 30)
        let approaching = CommuteNotificationDecisionEngine.approachingDeparture(
            now: now, departures: [range], leadMinutes: 15)
        #expect(approaching == range)
    }
}

// MARK: - Traffic Trigger

@Suite("DecisionEngine traffic trigger")
struct DecisionEngineTrafficTests {

    @Test("Delay over threshold and floor notifies leaveEarly")
    func heavyTrafficNotifies() throws {
        // 20 min typical, 40 min ETA => 100% delay, 20 min over floor.
        let input = baseInput(currentETA: 40 * 60, now: try at(hour: 6, minute: 50))
        let advice = try #require(evaluated(input))
        #expect(advice.actionType == .leaveEarly)
        #expect(advice.minutesEarly == 20)
    }

    @Test("The alert says what time to leave by, and when that has passed, when the driver would get there")
    func leaveBy() throws {
        func text(now: Date) throws -> (title: String, body: String) {
            try #require(evaluated(baseInput(currentETA: 31 * 60, now: now))).words.text(at: now)
        }
        let early = try text(now: try at(hour: 6, minute: 20))
        let leaveBy = try at(hour: 6, minute: 45).formatted(date: .omitted, time: .shortened)
        #expect(early.title == "Leave by \(leaveBy) for Work")
        #expect(early.body == "About 11 min slower than usual.")

        let late = try text(now: try at(hour: 6, minute: 50))
        let arrival = try at(hour: 7, minute: 21).formatted(date: .omitted, time: .shortened)
        #expect(late.title == "Leave now for Work")
        #expect(late.body == "About 11 min slower than usual. You would arrive around \(arrival).")
    }

    @Test("With set hours and no exact time, the alert gives the delay and not a time to leave")
    func setHours() throws {
        let now = try at(hour: 7)
        var input = baseInput(currentETA: 31 * 60, now: now)
        input.departures = [DepartureWindow(opens: try at(hour: 6), closes: try at(hour: 10))]
        let words = try #require(evaluated(input)).words
        #expect(words.leaveBy == nil)
        #expect(words.text(at: now).title == "11 min slower to Work right now")
        #expect(words.text(at: now).body == "The drive takes about 31 min.")
    }

    @Test("A delay over an hour reads in hours and minutes")
    func longDelay() throws {
        let input = baseInput(currentETA: 95 * 60, now: try at(hour: 6, minute: 50))
        #expect(evaluated(input)?.words.detail == "About 1 hr 15 min slower than usual.")
    }

    @Test("An 8 minute delay says 10 minutes early even with a 60 minute lead")
    func leadIsNotTheAdvice() throws {
        let input = baseInput(leadMinutes: 60, currentETA: 38 * 60, typicalDuration: 30 * 60, now: try at(hour: 6))
        let advice = try #require(evaluated(input))
        #expect(advice.minutesEarly == 10)
        let leaveBy = try at(hour: 6, minute: 50)
        #expect(advice.words.leaveBy == leaveBy)
    }

    @Test("Delay below percentage threshold skips")
    func belowPercentSkips() throws {
        // 20 min typical, 22 min ETA => 10% delay (< 20%).
        let input = baseInput(currentETA: 22 * 60, now: try at(hour: 6, minute: 50))
        guard case .skip(let reason) = CommuteNotificationDecisionEngine.evaluate(input) else {
            Issue.record("expected skip"); return
        }
        #expect(reason.contains("no traffic delay"))
    }

    @Test("Big percentage but below minute floor skips")
    func belowFloorSkips() throws {
        // 5 min typical, 7 min ETA => 40% delay but only 2 min over (< 6 floor).
        let input = baseInput(currentETA: 7 * 60, typicalDuration: 5 * 60, now: try at(hour: 6, minute: 50))
        guard case .skip = CommuteNotificationDecisionEngine.evaluate(input) else {
            Issue.record("expected skip"); return
        }
    }

    @Test("No ETA and clear weather skips (nothing to act on)")
    func noETANoWeather() throws {
        let input = baseInput(currentETA: nil, now: try at(hour: 6, minute: 50))
        guard case .skip = CommuteNotificationDecisionEngine.evaluate(input) else {
            Issue.record("expected skip"); return
        }
    }
}

// MARK: - Weather Trigger & Gating

@Suite("DecisionEngine weather gating")
struct DecisionEngineWeatherTests {

    @Test("Harsh weather, no ETA — weather stands alone and notifies")
    func harshWeatherNoETA() throws {
        let weather = WeatherCondition(severity: .harsh, summary: "Snow expected", available: true)
        let input = baseInput(currentETA: nil, weather: weather, now: try at(hour: 6, minute: 50))
        let advice = try #require(evaluated(input))
        #expect(advice.actionType == .harshWeather)
        #expect(advice.words.title == "Heads up before you head out")
        #expect(advice.words.detail == "Snow expected at Work.")
    }

    @Test("A weather alert also gives a delay too small for an alert of its own")
    func weatherWithSmallDelay() throws {
        let weather = WeatherCondition(severity: .harsh, summary: "Heavy rain", available: true)
        let input = baseInput(currentETA: 24 * 60, weather: weather, now: try at(hour: 6, minute: 50))
        #expect(evaluated(input)?.words.detail == "Heavy rain at Work. About 4 min slower than usual.")
    }

    @Test("Harsh weather but ETA shows no slowdown skips")
    func harshWeatherETAClears() throws {
        // Harsh weather but ETA == typical => weatherETAConfirms false.
        let weather = WeatherCondition(severity: .harsh, summary: "Snow expected", available: true)
        let input = baseInput(currentETA: 20 * 60, weather: weather, now: try at(hour: 6, minute: 50))
        guard case .skip = CommuteNotificationDecisionEngine.evaluate(input) else {
            Issue.record("expected skip when ETA unaffected"); return
        }
    }

    @Test("Moderate weather below harsh sensitivity skips")
    func belowSensitivitySkips() throws {
        let weather = WeatherCondition(severity: .moderate, summary: "Rain", available: true)
        let input = baseInput(
            currentETA: nil, weather: weather, weatherSensitivity: .harsh,
            now: try at(hour: 6, minute: 50)
        )
        guard case .skip = CommuteNotificationDecisionEngine.evaluate(input) else {
            Issue.record("expected skip below sensitivity"); return
        }
    }

    @Test("Moderate weather meets moderate sensitivity, notifies")
    func meetsSensitivity() throws {
        let weather = WeatherCondition(severity: .moderate, summary: "Rain", available: true)
        let input = baseInput(
            currentETA: nil, weather: weather, weatherSensitivity: .moderate,
            now: try at(hour: 6, minute: 50)
        )
        #expect(evaluated(input)?.actionType == .harshWeather)
    }

    @Test("Unavailable weather ignored — no traffic means skip")
    func unavailableWeatherIgnored() throws {
        let input = baseInput(currentETA: nil, weather: .unavailable, now: try at(hour: 6, minute: 50))
        guard case .skip = CommuteNotificationDecisionEngine.evaluate(input) else {
            Issue.record("expected skip"); return
        }
    }

    @Test("Unavailable weather still allows traffic-only notify")
    func unavailableWeatherTrafficStillWorks() throws {
        let input = baseInput(currentETA: 40 * 60, weather: .unavailable, now: try at(hour: 6, minute: 50))
        #expect(evaluated(input)?.actionType == .leaveEarly)
    }
}

// MARK: - Combined Trigger

@Suite("DecisionEngine combined trigger")
struct DecisionEngineCombinedTests {

    @Test("Traffic + harsh weather leaves early by the delay")
    func combined() throws {
        let weather = WeatherCondition(severity: .harsh, summary: "Heavy snow", available: true)
        let input = baseInput(leadMinutes: 20, currentETA: 40 * 60, weather: weather, now: try at(hour: 6, minute: 40))
        let advice = try #require(evaluated(input))
        #expect(advice.actionType == .combinedDelay)
        #expect(advice.minutesEarly == 20)
        #expect(advice.words.detail.contains("Heavy snow"))
    }

    @Test("A long lead still gives advice sized to the delay")
    func combinedLongLead() throws {
        let weather = WeatherCondition(severity: .harsh, summary: "Snow expected", available: true)
        let input = baseInput(leadMinutes: 120, currentETA: 60 * 60, weather: weather, now: try at(hour: 4, minute: 30))
        #expect(evaluated(input)?.minutesEarly == 40)
    }
}

// MARK: - Delay Math

@Suite("DecisionEngine delay math")
struct DecisionEngineDelayMathTests {
    @Test("delayFraction nil when inputs missing or typical zero")
    func fractionNil() {
        #expect(CommuteNotificationDecisionEngine.delayFraction(eta: nil, typical: 100) == nil)
        #expect(CommuteNotificationDecisionEngine.delayFraction(eta: 100, typical: nil) == nil)
        #expect(CommuteNotificationDecisionEngine.delayFraction(eta: 100, typical: 0) == nil)
    }

    @Test("delayFraction computes correctly")
    func fractionValue() throws {
        let frac = try #require(CommuteNotificationDecisionEngine.delayFraction(eta: 1200, typical: 1000))
        #expect(abs(frac - 0.2) < 0.0001)
    }

    @Test("delayMinutes truncates to whole minutes")
    func minutesValue() {
        #expect(CommuteNotificationDecisionEngine.delayMinutes(eta: 1200, typical: 600) == 10)
    }

    @Test("Negative delay (faster than typical) yields negative fraction and minutes")
    func fasterThanTypical() throws {
        // ETA 8 min vs 10 min typical => -20% / -2 min. Used to prove a faster
        // trip can never satisfy the >=20% traffic threshold.
        let frac = try #require(CommuteNotificationDecisionEngine.delayFraction(eta: 480, typical: 600))
        #expect(abs(frac - (-0.2)) < 0.0001)
        #expect(CommuteNotificationDecisionEngine.delayMinutes(eta: 480, typical: 600) == -2)
    }
}

// MARK: - Adversarial Edge Cases

@Suite("DecisionEngine adversarial edges")
struct DecisionEngineAdversarialTests {

    @Test("ETA faster than typical never triggers traffic — skips")
    func fasterTripSkips() throws {
        // 20 min typical, 12 min ETA (-40%). No weather. Must skip, never notify
        // and certainly never produce a negative-minute message.
        let input = baseInput(currentETA: 12 * 60, now: try at(hour: 6, minute: 50))
        guard case .skip(let reason) = CommuteNotificationDecisionEngine.evaluate(input) else {
            Issue.record("expected skip on a faster-than-typical trip"); return
        }
        #expect(reason.contains("no traffic delay"))
    }

    @Test("Harsh weather but faster trip suppresses weather (ETA fails 15% gate)")
    func harshWeatherFasterTripSkips() throws {
        // Snow but the ETA shows a -40% (faster) trip => weatherETAConfirms false.
        let weather = WeatherCondition(severity: .harsh, summary: "Snow expected", available: true)
        let input = baseInput(currentETA: 12 * 60, weather: weather, now: try at(hour: 6, minute: 50))
        guard case .skip = CommuteNotificationDecisionEngine.evaluate(input) else {
            Issue.record("expected skip — faster ETA should gate harsh weather"); return
        }
    }

    @Test("Second of multiple departure hours can put us in window")
    func multipleDepartureHoursSecondMatches() throws {
        // Departures at 7 and 17. now 16:40 is in the 17:00 window (15 lead + 30 slack opens 16:15).
        let input = baseInput(
            expectedDepartureHours: [7, 17], currentETA: 40 * 60, now: try at(hour: 16, minute: 40))
        guard case .notify = CommuteNotificationDecisionEngine.evaluate(input) else {
            Issue.record("expected notify inside the second departure window"); return
        }
    }

    @Test("None of multiple departure hours in window skips")
    func multipleDepartureHoursNoneMatch() throws {
        // Departures at 7 and 17; now 12:00 is in neither window.
        let input = baseInput(
            expectedDepartureHours: [7, 17], currentETA: 40 * 60, now: try at(hour: 12, minute: 0))
        guard case .skip(let reason) = CommuteNotificationDecisionEngine.evaluate(input) else {
            Issue.record("expected skip outside all departure windows"); return
        }
        #expect(reason.contains("approaching"))
    }

    @Test("Combined message carries both the delay minutes and destination")
    func combinedMessageContents() throws {
        let weather = WeatherCondition(severity: .harsh, summary: "Heavy snow", available: true)
        // 20 min typical, 38 min ETA => 18 min over.
        let input = baseInput(
            leadMinutes: 20, currentETA: 38 * 60, weather: weather,
            now: try at(hour: 6, minute: 40), destinationName: "Downtown")
        let advice = try #require(evaluated(input))
        #expect(advice.actionType == .combinedDelay)
        #expect(advice.words.detail == "About 18 min slower than usual. Heavy snow at Downtown.")
    }

    @Test("Combined with empty weather summary falls back to 'rough weather'")
    func combinedEmptySummaryFallback() throws {
        // Harsh severity but blank summary (defensive: shouldn't happen, but copy must not break).
        let weather = WeatherCondition(severity: .harsh, summary: "", available: true)
        let input = baseInput(leadMinutes: 15, currentETA: 40 * 60, weather: weather, now: try at(hour: 6, minute: 50))
        let advice = try #require(evaluated(input))
        #expect(advice.actionType == .combinedDelay)
        #expect(advice.words.detail.contains("Rough weather at Work."))
    }

    @Test("Traffic exactly at the 20% threshold and 6-min floor notifies")
    func trafficExactlyAtThreshold() throws {
        // 30 min typical, 36 min ETA => exactly 20% and exactly 6 min over.
        let input = baseInput(currentETA: 36 * 60, typicalDuration: 30 * 60, now: try at(hour: 6, minute: 50))
        #expect(evaluated(input)?.actionType == .leaveEarly)
    }

    @Test("Traffic at 20% but exactly one minute under the floor skips")
    func trafficAtPercentButUnderFloor() throws {
        // 25 min typical, 30 min ETA => 20% but only 5 min over (< 6 floor).
        let input = baseInput(currentETA: 30 * 60, typicalDuration: 25 * 60, now: try at(hour: 6, minute: 50))
        guard case .skip = CommuteNotificationDecisionEngine.evaluate(input) else {
            Issue.record("expected skip — 5 min is under the 6-min floor"); return
        }
    }

    @Test("Quiet hours hour equal to start is suppressed (inclusive start)")
    func quietHoursInclusiveStart() {
        #expect(CommuteNotificationDecisionEngine.isWithinQuietHours(hour: 22, start: 22, end: 7))
    }

    @Test("Quiet hours hour equal to end is allowed (exclusive end)")
    func quietHoursExclusiveEnd() {
        #expect(!CommuteNotificationDecisionEngine.isWithinQuietHours(hour: 7, start: 22, end: 7))
    }

    @Test("A weather heads up doesn't invent minutes")
    func weatherHasNoMinutes() throws {
        let weather = WeatherCondition(severity: .harsh, summary: "Snow expected", available: true)
        let input = baseInput(leadMinutes: 5, currentETA: nil, weather: weather, now: try at(hour: 6, minute: 50))
        let advice = try #require(evaluated(input))
        #expect(advice.minutesEarly == nil)
        #expect(!advice.words.detail.contains("min"))
    }
}

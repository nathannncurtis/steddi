import Testing
import Foundation
import UserNotifications
@testable import Steddi

private func freshDefaults() -> UserDefaults {
    let name = "notifcentertest.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
}

@Suite("CommuteNotificationCenter identifiers & deep link")
struct NotificationIdentifierTests {

    @Test("Identifier is stable per commute+direction")
    func stableIdentifier() {
        let id = UUID()
        let a = CommuteNotificationCenter.identifier(commuteId: id, direction: .originToDestination)
        let b = CommuteNotificationCenter.identifier(commuteId: id, direction: .originToDestination)
        #expect(a == b)
        #expect(a.hasPrefix(CommuteNotificationCenter.identifierPrefix))
    }

    @Test("Different directions get distinct identifiers")
    func directionDistinct() {
        let id = UUID()
        let toDest = CommuteNotificationCenter.identifier(commuteId: id, direction: .originToDestination)
        let toOrigin = CommuteNotificationCenter.identifier(commuteId: id, direction: .destinationToOrigin)
        #expect(toDest != toOrigin)
    }
}

/// June 8, 2026 is a Monday.
private func at(day: Int = 8, hour: Int, minute: Int = 0) throws -> Date {
    try #require(Calendar.current.date(
        from: DateComponents(year: 2026, month: 6, day: day, hour: hour, minute: minute)
    ))
}

private func told(
    delay: Int = 15, loud: Int? = nil, sounds: Int = 1, isDismissed: Bool = false, leaveBy: Date? = nil,
    departure: Date
) -> CommuteAlertHistory.Told {
    CommuteAlertHistory.Told(
        departure: departure, departsBy: departure,
        words: LeaveWords(
            title: "11 min slower to Work right now", detail: "About 11 min slower than usual.",
            leaveBy: leaveBy, driveSeconds: 31 * 60, destinationName: "Work"
        ),
        checkedAt: departure.addingTimeInterval(-3600), isAboutTraffic: true, delayMinutes: delay,
        loudDelayMinutes: loud ?? delay, sounds: sounds, isDismissed: isDismissed
    )
}

@Suite("What was already said about a departure")
struct CommuteAlertHistoryTests {

    @Test("The same news is not told twice; much worse news is, once")
    func repeats() throws {
        let seven = try at(hour: 7)
        func delivery(_ delay: Int, _ told: CommuteAlertHistory.Told?) -> CommuteAlertHistory.Delivery? {
            CommuteAlertHistory.delivery(delayMinutes: delay, after: told)
        }
        #expect(delivery(15, nil) == .sound)
        #expect(delivery(24, told(departure: seven)) == .quiet)
        #expect(delivery(25, told(departure: seven)) == .sound)
        #expect(delivery(25, told(delay: 24, loud: 15, departure: seven)) == .sound)
        #expect(delivery(60, told(delay: 25, sounds: 2, departure: seven)) == .quiet)
    }

    @Test("Dismiss ends it unless the delay grows by 15 minutes")
    func dismissed() throws {
        let seven = try at(hour: 7)
        let once = told(isDismissed: true, departure: seven)
        #expect(CommuteAlertHistory.delivery(delayMinutes: 29, after: once) == nil)
        #expect(CommuteAlertHistory.delivery(delayMinutes: 30, after: once) == .sound)
        let twice = told(delay: 30, sounds: 2, isDismissed: true, departure: seven)
        #expect(CommuteAlertHistory.delivery(delayMinutes: 90, after: twice) == nil)
    }

    @Test("What was said this morning has nothing to do with tomorrow, or with a second shift today")
    func perDeparture() throws {
        let history = CommuteAlertHistory(defaults: freshDefaults())
        let id = UUID()
        history.save(told(departure: try at(hour: 7)), commuteId: id, direction: .originToDestination)
        func knows(day: Int = 8, hour: Int, _ direction: CommuteDirection = .originToDestination) throws -> Bool {
            history.told(
                commuteId: id, direction: direction, departure: .exactly(try at(day: day, hour: hour))
            ) != nil
        }
        #expect(try knows(hour: 7))
        #expect(try !knows(day: 9, hour: 7))
        #expect(try !knows(hour: 14))
        #expect(try !knows(hour: 7, .destinationToOrigin))
        history.dismissed(commuteId: id, direction: .originToDestination)
        #expect(history.latest(commuteId: id, direction: .originToDestination)?.isDismissed == true)
        history.forget(commuteId: id)
        #expect(try !knows(hour: 7))
    }

    @Test("Having driven to work ends that morning's hours, and only those")
    func finishedDeparture() throws {
        let log = DepartureLog(defaults: freshDefaults())
        let id = UUID()
        let hours = DepartureWindow(opens: try at(hour: 6), closes: try at(hour: 10))
        let tomorrow = DepartureWindow(opens: try at(day: 9, hour: 6), closes: try at(day: 9, hour: 10))
        #expect(!log.isFinished(hours, commuteId: id, direction: .originToDestination))
        log.departed(commuteId: id, direction: .originToDestination, at: try at(hour: 5, minute: 45))
        #expect(log.isFinished(hours, commuteId: id, direction: .originToDestination))
        #expect(!log.isFinished(tomorrow, commuteId: id, direction: .originToDestination))
        #expect(!log.isFinished(hours, commuteId: id, direction: .destinationToOrigin))
    }
}

@Suite("Remind Me Later")
struct RemindMeLaterTests {

    @Test("It comes back five minutes before it is time to leave, and never after the driver usually leaves")
    func reminderTime() throws {
        let now = try at(hour: 7)
        func minutes(leaveIn: Int?, usuallyIn: Int = 90) -> Int? {
            CommuteNotificationCenter.reminderDate(
                leaveBy: leaveIn.map { now.addingTimeInterval(Double($0) * 60) },
                departsBy: now.addingTimeInterval(Double(usuallyIn) * 60), now: now
            ).map { Int($0.timeIntervalSince(now) / 60) }
        }
        #expect(minutes(leaveIn: 60) == 15)
        #expect(minutes(leaveIn: 18) == 13)
        #expect(minutes(leaveIn: 8) == 5)
        #expect(minutes(leaveIn: -3) == 5)
        #expect(minutes(leaveIn: nil) == 15)
        #expect(minutes(leaveIn: nil, usuallyIn: 10) == nil)
    }

    @Test("It comes back with words that are true by then")
    func freshWords() throws {
        let leaveBy = try at(hour: 7, minute: 35)
        let alert = told(leaveBy: leaveBy, departure: try at(hour: 7, minute: 50))
        let before = CommuteNotificationCenter.updatedText(of: alert, at: try at(hour: 7, minute: 30))
        #expect(before.title == "Leave by \(leaveBy.formatted(date: .omitted, time: .shortened)) for Work")
        let after = CommuteNotificationCenter.updatedText(of: alert, at: try at(hour: 7, minute: 40))
        #expect(after.title == "Leave now for Work")
        let arrival = try at(hour: 8, minute: 11).formatted(date: .omitted, time: .shortened)
        let checked = try at(hour: 6, minute: 50).formatted(date: .omitted, time: .shortened)
        #expect(after.body == "About 11 min slower than usual. You would arrive around \(arrival). Checked at \(checked).")
    }
}

@Suite("Answering a leave alert")
@MainActor
struct CommuteAlertAnswerTests {

    private let id = UUID()

    private func answer(_ action: String, _ starts: PendingCommuteStartStore, _ alerts: CommuteNotificationCenter) async {
        await NotificationDelegate.answerCommuteAlert(
            action: action,
            info: ["commuteId": id.uuidString, "direction": CommuteDirection.originToDestination.rawValue],
            starts: starts, alerts: alerts
        )
    }

    @Test("Tapping the alert to read it does not start the drive; the button does")
    func onlyTheButtonStarts() async {
        let starts = PendingCommuteStartStore()
        let alerts = CommuteNotificationCenter(defaults: freshDefaults())
        await answer(UNNotificationDefaultActionIdentifier, starts, alerts)
        #expect(starts.pending == nil)
        await answer(CommuteNotificationCenter.startActionIdentifier, starts, alerts)
        #expect(starts.pending != nil)
    }

    @Test("Dismiss is remembered")
    func dismiss() async throws {
        let alerts = CommuteNotificationCenter(defaults: freshDefaults())
        alerts.history.save(
            told(departure: try at(hour: 7)), commuteId: id, direction: .originToDestination
        )
        await answer(CommuteNotificationCenter.dismissActionIdentifier, PendingCommuteStartStore(), alerts)
        #expect(alerts.history.latest(commuteId: id, direction: .originToDestination)?.isDismissed == true)
    }

    @Test("A leave alert that comes in during a drive stays out of sight and silent")
    func duringADrive() {
        let alert = CommuteNotificationCenter.identifier(commuteId: id, direction: .originToDestination)
        #expect(NotificationDelegate.presentation(identifier: alert, isDriving: true, isQuiet: false) == [])
        #expect(NotificationDelegate.presentation(identifier: alert, isDriving: false, isQuiet: false)
            == [.banner, .sound])
        #expect(NotificationDelegate.presentation(identifier: alert, isDriving: false, isQuiet: true) == [.list])
        #expect(NotificationDelegate.presentation(
            identifier: ArrivalNotificationService.notificationIdentifier, isDriving: true, isQuiet: false
        ) == [.banner, .sound])
    }
}

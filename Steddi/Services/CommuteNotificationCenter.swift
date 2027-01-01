import Foundation
import UserNotifications
import os

private let notifLog = Logger(subsystem: "to.nathancurtis.steddi", category: "CommuteNotificationCenter")

/// Thin wrapper over `UNUserNotificationCenter` for the smart-commute alerts.
/// Owns: the COMMUTE_ALERT category + actions, per-commute notification IDs,
/// replacing an alert that is already out, and "Remind Me Later".
///
/// Deliberately separate from `ArrivalNotificationService` (which owns the
/// SAVE_ROUTE category) so the two don't fight over the singleton delegate.
final class CommuteNotificationCenter {

    static let shared = CommuteNotificationCenter()

    static let categoryIdentifier = "COMMUTE_ALERT"
    static let startActionIdentifier = "START_COMMUTE"
    static let snoozeActionIdentifier = "REMIND_LATER"
    static let dismissActionIdentifier = "DISMISS_COMMUTE"

    /// Notification identifier prefix — one stable id per commute+direction so a
    /// window never spawns duplicates and we can target removal.
    static let identifierPrefix = "steddi.commute-alert."

    /// "Remind Me Later" comes back after this, or this long before the driver has to leave.
    static let snoozeSeconds: TimeInterval = 15 * 60
    static let remindBeforeSeconds: TimeInterval = 5 * 60

    private let center: UNUserNotificationCenter
    private let defaults: UserDefaults
    let history: CommuteAlertHistory

    init(
        center: UNUserNotificationCenter = .current(),
        defaults: UserDefaults = .standard
    ) {
        self.center = center
        self.defaults = defaults
        history = CommuteAlertHistory(defaults: defaults)
    }

    // MARK: - Identifiers

    /// Stable notification id for a commute+direction.
    static func identifier(commuteId: UUID, direction: CommuteDirection) -> String {
        "\(identifierPrefix)\(commuteId.uuidString).\(direction.rawValue)"
    }

    // MARK: - Category Registration

    /// Register every notification category the app uses (SAVE_ROUTE +
    /// COMMUTE_ALERT) in a SINGLE `setNotificationCategories` call.
    ///
    /// `setNotificationCategories` REPLACES the entire global category set, so a
    /// per-service read-current → union-mine → set is a lost-update race: two
    /// registrants whose reads interleave each observe the pre-other set and the
    /// last writer wins, silently dropping the other category for the whole
    /// session (a tapped commute alert with no action buttons, or a save prompt
    /// missing its Save button). Writing the full set in one authoritative call
    /// removes the read-modify-write entirely, so both categories always survive.
    ///
    /// This is the single owner; every site that (re)registers categories — launch
    /// and post-authorization — routes through here.
    static func registerAllCategories() {
        let categories: Set<UNNotificationCategory> = [
            ArrivalNotificationService.shared.category,
            CommuteNotificationCenter.shared.category
        ]
        UNUserNotificationCenter.current().setNotificationCategories(categories)
    }

    /// Re-register the full category set (defensive call after the user grants
    /// authorization). Kept as an instance method so existing call sites are
    /// unchanged; it writes the whole set, never just COMMUTE_ALERT, so it can
    /// never clobber SAVE_ROUTE.
    func registerCategory() async {
        Self.registerAllCategories()
    }

    /// The COMMUTE_ALERT category definition (smart-commute departure alert).
    /// Exposed so `registerAllCategories()` can register it together with the
    /// SAVE_ROUTE category in a single `setNotificationCategories` call — see
    /// that method for why a per-service read-modify-write is unsafe.
    var category: UNNotificationCategory {
        let start = UNNotificationAction(
            identifier: Self.startActionIdentifier,
            title: "Start Commute",
            options: [.foreground]
        )
        let snooze = UNNotificationAction(
            identifier: Self.snoozeActionIdentifier,
            title: "Remind Me Later",
            options: []
        )
        let dismiss = UNNotificationAction(
            identifier: Self.dismissActionIdentifier,
            title: "Dismiss",
            options: []
        )
        return UNNotificationCategory(
            identifier: Self.categoryIdentifier,
            actions: [start, snooze, dismiss],
            intentIdentifiers: [],
            options: []
        )
    }

    // MARK: - Sending

    /// Sends, quietly replaces or removes the alert for one departure. False when nothing was done:
    /// an alert the driver cleared is not put back without news.
    @discardableResult
    func deliver(_ alert: CommuteNotificationService.CommuteAlert, now: Date = Date()) async -> Bool {
        let identifier = Self.identifier(commuteId: alert.commuteId, direction: alert.direction)
        var remindAt: Date?
        switch alert.delivery {
        case .remove:
            clear([identifier])
            // A delay that comes back later is news again, measured from nothing.
            var eased = alert.told
            eased.isAboutTraffic = false
            eased.delayMinutes = 0
            eased.loudDelayMinutes = 0
            eased.remindAt = nil
            history.save(eased, commuteId: alert.commuteId, direction: alert.direction)
            return true
        case .quiet:
            let isWaiting = await center.pendingNotificationRequests().contains { $0.identifier == identifier }
            if isWaiting {
                remindAt = alert.told.remindAt
            } else {
                let isShown = await center.deliveredNotifications().contains { $0.request.identifier == identifier }
                guard isShown else { return false }
            }
        case .sound:
            break
        }
        var told = alert.told
        told.remindAt = remindAt
        let isFirst = alert.delivery == .sound && told.sounds == 1
        let text = isFirst ? told.words.text(at: now) : Self.updatedText(of: told, at: remindAt ?? now)
        clear([identifier])
        let isSent = await add(
            identifier, commuteId: alert.commuteId, direction: alert.direction, title: text.title, body: text.body,
            isQuiet: alert.delivery == .quiet && remindAt == nil, after: remindAt.map { $0.timeIntervalSince(now) }
        )
        if isSent { history.save(told, commuteId: alert.commuteId, direction: alert.direction) }
        return isSent
    }

    /// Brings the alert back in time to leave, in the words that will be true then.
    func remindLater(commuteId: UUID, direction: CommuteDirection, now: Date = Date()) async {
        guard var told = history.latest(commuteId: commuteId, direction: direction),
              let remindAt = Self.reminderDate(
                  leaveBy: told.words.leaveBy, departsBy: told.departsBy, now: now
              ) else { return }
        told.remindAt = remindAt
        let text = Self.updatedText(of: told, at: remindAt)
        let identifier = Self.identifier(commuteId: commuteId, direction: direction)
        clear([identifier])
        let isSent = await add(
            identifier, commuteId: commuteId, direction: direction,
            title: text.title, body: text.body, isQuiet: false, after: remindAt.timeIntervalSince(now)
        )
        if isSent { history.save(told, commuteId: commuteId, direction: direction) }
    }

    /// Nil when it would come after the driver has usually left.
    static func reminderDate(leaveBy: Date?, departsBy: Date, now: Date) -> Date? {
        var wait = snoozeSeconds
        if let left = leaveBy?.timeIntervalSince(now) {
            wait = left > 2 * remindBeforeSeconds ? min(snoozeSeconds, left - remindBeforeSeconds) : remindBeforeSeconds
        }
        let date = now.addingTimeInterval(wait)
        return date <= departsBy ? date : nil
    }

    /// An alert that is not the first says how old its numbers are.
    static func updatedText(of told: CommuteAlertHistory.Told, at date: Date) -> (title: String, body: String) {
        let text = told.words.text(at: date)
        let checked = told.checkedAt.formatted(date: .omitted, time: .shortened)
        return (text.title, "\(text.body) Checked at \(checked).")
    }

    private func add(
        _ identifier: String, commuteId: UUID, direction: CommuteDirection,
        title: String, body: String, isQuiet: Bool, after seconds: TimeInterval?
    ) async -> Bool {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = isQuiet ? nil : .default
        content.interruptionLevel = isQuiet ? .passive : .active
        content.categoryIdentifier = Self.categoryIdentifier
        content.userInfo = [
            "commuteId": commuteId.uuidString,
            "direction": direction.rawValue
        ]
        let trigger = seconds.map { UNTimeIntervalNotificationTrigger(timeInterval: max(1, $0), repeats: false) }
        do {
            try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: trigger))
            return true
        } catch {
            notifLog.error("failed to send commute alert: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func clear(_ identifiers: [String]) {
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    /// The driver is on the way, so nothing about leaving is waiting or showing any more.
    func clearAlerts(commuteId: UUID) {
        clear([CommuteDirection.originToDestination, .destinationToOrigin].map {
            Self.identifier(commuteId: commuteId, direction: $0)
        })
    }

    /// Cancel waiting commute alerts and clear the ones already on the lock screen.
    func cancelAllCommuteAlerts() async {
        let isCommuteAlert = { (id: String) in id.hasPrefix(Self.identifierPrefix) }
        center.removePendingNotificationRequests(
            withIdentifiers: await center.pendingNotificationRequests().map(\.identifier).filter(isCommuteAlert)
        )
        center.removeDeliveredNotifications(
            withIdentifiers: await center.deliveredNotifications().map(\.request.identifier).filter(isCommuteAlert)
        )
    }

    /// Drop everything kept outside the store for a commute that is being deleted.
    func forget(commuteId: UUID) {
        clearAlerts(commuteId: commuteId)
        history.forget(commuteId: commuteId)
        DepartureLog(defaults: defaults).forget(commuteId: commuteId)
        UnfinishedDrive.forget(commuteId, in: defaults)
        CommuteETABaseline(defaults: defaults).forget(commuteId: commuteId)
    }
}

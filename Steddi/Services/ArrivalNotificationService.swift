import Foundation
import Observation
import UserNotifications

/// The "Save Route" tap, kept on disk until the home screen takes it. The tap can launch the app,
/// and the app can be killed again before the sheet opens.
@Observable
@MainActor
final class PendingRouteSaveStore {
    static let shared = PendingRouteSaveStore()

    static let key = "steddi.pendingRouteSaveDriveID"

    private(set) var driveRecordID: UUID?
    private(set) var version = 0
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        driveRecordID = defaults.string(forKey: Self.key).flatMap(UUID.init(uuidString:))
    }

    func request(driveRecordID: UUID) {
        self.driveRecordID = driveRecordID
        defaults.set(driveRecordID.uuidString, forKey: Self.key)
        version &+= 1
    }

    func consume() -> UUID? {
        defer {
            driveRecordID = nil
            defaults.removeObject(forKey: Self.key)
        }
        return driveRecordID
    }
}

protocol NotificationRemoving {
    func removePendingNotificationRequests(withIdentifiers identifiers: [String])
    func removeDeliveredNotifications(withIdentifiers identifiers: [String])
}

extension UNUserNotificationCenter: NotificationRemoving {}

/// Schedules a local notification after arrival to offer saving a recorded route.
/// Only fires if the commute doesn't already have a preferred route for that direction.
final class ArrivalNotificationService {
    static let shared = ArrivalNotificationService()
    static let notificationIdentifier = "steddi.save-route"
    static let categoryIdentifier = "SAVE_ROUTE"
    static let driveRecordIDKey = "driveRecordID"

    private init() {}

    /// Arriving never brings up iOS's question, because the driver may still be looking for a spot.
    /// It comes with the first commute.
    static func mayPost(_ status: UNAuthorizationStatus) -> Bool {
        switch status {
        case .authorized, .provisional, .ephemeral: return true
        default: return false
        }
    }

    /// The SAVE_ROUTE category definition (post-arrival "save this route?" prompt).
    /// Exposed so `CommuteNotificationCenter.registerAllCategories()` can register
    /// it together with the COMMUTE_ALERT category in a single
    /// `setNotificationCategories` call — see that method for why a per-service
    /// read-modify-write is unsafe.
    var category: UNNotificationCategory {
        let saveAction = UNNotificationAction(identifier: "SAVE", title: "Save Route", options: .foreground)
        let dismissAction = UNNotificationAction(identifier: "DISMISS", title: "Not Now", options: [])
        return UNNotificationCategory(
            identifier: Self.categoryIdentifier,
            actions: [saveAction, dismissAction],
            intentIdentifiers: []
        )
    }

    /// Offer to save the route two minutes after arrival.
    func scheduleRoutePrompt(destinationName: String, driveRecordID: UUID, zoneNames: String? = nil) {
        let content = Self.promptContent(
            destinationName: destinationName, driveRecordID: driveRecordID, zoneNames: zoneNames
        )
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard Self.mayPost(settings.authorizationStatus) else { return }
            center.add(UNNotificationRequest(
                identifier: Self.notificationIdentifier,
                content: content,
                trigger: UNTimeIntervalNotificationTrigger(timeInterval: 120, repeats: false)
            ))
        }
    }

    static func promptContent(
        destinationName: String, driveRecordID: UUID?, zoneNames: String? = nil
    ) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = zoneNames.map { zoneQuestion(around: $0, to: destinationName) } ?? "Save the route you just drove?"
        content.body = "Steddi can guide you the same way to \(destinationName) next time."
        content.sound = .default
        content.categoryIdentifier = categoryIdentifier
        if let driveRecordID {
            content.userInfo = [driveRecordIDKey: driveRecordID.uuidString]
        }
        return content
    }

    static func zoneQuestion(around zones: String, to destination: String) -> String {
        "Make the way around \(zones) your usual route to \(destination)?"
    }

    static func driveRecordID(from userInfo: [AnyHashable: Any]) -> UUID? {
        (userInfo[driveRecordIDKey] as? String).flatMap(UUID.init(uuidString:))
    }

    /// The offer was made in the app, so the prompt goes, also when it is already on the Lock Screen.
    func cancelPending(in center: any NotificationRemoving = UNUserNotificationCenter.current()) {
        center.removePendingNotificationRequests(withIdentifiers: [Self.notificationIdentifier])
        center.removeDeliveredNotifications(withIdentifiers: [Self.notificationIdentifier])
    }

    /// Set up as the notification delegate to handle user tapping the notification.
    func setupDelegate() {
        UNUserNotificationCenter.current().delegate = NotificationDelegate.shared
    }
}

/// Handles notification responses — when user taps "Save Route"
class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationDelegate()

    // The async forms of these two answer iOS off the main thread, which crashes the app on a tap.

    // Show notification even when app is in foreground
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let identifier = notification.request.identifier
        let isQuiet = notification.request.content.sound == nil
        Task { @MainActor in
            completionHandler(Self.presentation(
                identifier: identifier, isDriving: NavigationStateManager.shared.isNavigating, isQuiet: isQuiet
            ))
        }
    }

    /// Advice about leaving is no use to someone who has left.
    static func presentation(
        identifier: String, isDriving: Bool, isQuiet: Bool
    ) -> UNNotificationPresentationOptions {
        if isDriving, identifier.hasPrefix(CommuteNotificationCenter.identifierPrefix) { return [] }
        return isQuiet ? [.list] : [.banner, .sound]
    }

    // Handle notification tap
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let identifier = response.notification.request.identifier
        let action = response.actionIdentifier
        let info = response.notification.request.content.userInfo
        Task { @MainActor in
            await Self.answer(identifier: identifier, action: action, info: info)
            completionHandler()
        }
    }

    @MainActor
    private static func answer(identifier: String, action: String, info: [AnyHashable: Any]) async {
        // SAVE_ROUTE — post-arrival "save this route?" prompt.
        if identifier == ArrivalNotificationService.notificationIdentifier {
            guard let recordID = ArrivalNotificationService.driveRecordID(from: info) else { return }
            if action == "DISMISS" {
                RouteSaveAnswers.shared.declined(driveID: recordID)
            } else if action == "SAVE" || action == UNNotificationDefaultActionIdentifier {
                PendingRouteSaveStore.shared.request(driveRecordID: recordID)
            }
            return
        }

        // COMMUTE_ALERT — smart-commute departure alert.
        if identifier.hasPrefix(CommuteNotificationCenter.identifierPrefix) {
            await answerCommuteAlert(action: action, info: info, starts: .shared, alerts: .shared)
        }
    }

    /// Only the button starts the drive. A tap on the alert itself opens the app, as it does for any alert.
    static func answerCommuteAlert(
        action: String, info: [AnyHashable: Any], starts: PendingCommuteStartStore, alerts: CommuteNotificationCenter
    ) async {
        guard let commuteId = (info["commuteId"] as? String).flatMap(UUID.init(uuidString:)) else { return }
        let direction = (info["direction"] as? String).flatMap(CommuteDirection.init(rawValue:))
        switch action {
        case CommuteNotificationCenter.startActionIdentifier:
            // Kept in the store so the request survives a cold launch.
            await MainActor.run { starts.request(.specific(commuteId: commuteId, direction: direction)) }
        case CommuteNotificationCenter.snoozeActionIdentifier:
            if let direction { await alerts.remindLater(commuteId: commuteId, direction: direction) }
        case CommuteNotificationCenter.dismissActionIdentifier:
            if let direction { alerts.history.dismissed(commuteId: commuteId, direction: direction) }
        default:
            break
        }
    }
}

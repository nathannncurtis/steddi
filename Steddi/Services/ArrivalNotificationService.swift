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

    /// Request notification permission if not already determined, then run
    /// `completion` with the resulting authorization (true = may post). This is
    /// called in-context (post-arrival, when we're about to schedule the
    /// SAVE_ROUTE prompt) — never at first launch, per the onboarding spec.
    func requestPermissionIfNeeded(completion: @escaping (Bool) -> Void = { _ in }) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    completion(granted)
                }
            case .authorized, .provisional, .ephemeral:
                completion(true)
            default:
                completion(false)
            }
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

    /// Offer to save the route two minutes after arrival. This is when notification permission is
    /// first asked for, with a drive worth saving just finished.
    func scheduleRoutePrompt(commuteName: String, destinationName: String, driveRecordID: UUID) {
        let content = Self.promptContent(
            commuteName: commuteName, destinationName: destinationName, driveRecordID: driveRecordID
        )
        requestPermissionIfNeeded { granted in
            guard granted else { return }
            UNUserNotificationCenter.current().add(UNNotificationRequest(
                identifier: Self.notificationIdentifier,
                content: content,
                trigger: UNTimeIntervalNotificationTrigger(timeInterval: 120, repeats: false)
            ))
        }
    }

    static func promptContent(
        commuteName: String, destinationName: String, driveRecordID: UUID?
    ) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = "Save the route you just drove?"
        content.body = "Steddi can guide you the same way to \(destinationName) next time (\(commuteName))."
        content.sound = .default
        content.categoryIdentifier = categoryIdentifier
        if let driveRecordID {
            content.userInfo = [driveRecordIDKey: driveRecordID.uuidString]
        }
        return content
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

    // Show notification even when app is in foreground
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let isDriving = await MainActor.run { NavigationStateManager.shared.isNavigating }
        return Self.presentation(
            identifier: notification.request.identifier, isDriving: isDriving,
            isQuiet: notification.request.content.sound == nil
        )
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
        didReceive response: UNNotificationResponse
    ) async {
        let request = response.notification.request

        // SAVE_ROUTE — post-arrival "save this route?" prompt.
        if request.identifier == ArrivalNotificationService.notificationIdentifier {
            if response.actionIdentifier == "SAVE" || response.actionIdentifier == UNNotificationDefaultActionIdentifier {
                guard let recordID = ArrivalNotificationService.driveRecordID(from: request.content.userInfo) else { return }
                await MainActor.run { PendingRouteSaveStore.shared.request(driveRecordID: recordID) }
            }
            return
        }

        // COMMUTE_ALERT — smart-commute departure alert.
        if request.identifier.hasPrefix(CommuteNotificationCenter.identifierPrefix) {
            await handleCommuteAlert(response: response)
        }
    }

    /// Only the button starts the drive. A tap on the alert itself opens the app, as it does for any alert.
    private func handleCommuteAlert(response: UNNotificationResponse) async {
        await Self.answerCommuteAlert(
            action: response.actionIdentifier, info: response.notification.request.content.userInfo,
            starts: .shared, alerts: .shared
        )
    }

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

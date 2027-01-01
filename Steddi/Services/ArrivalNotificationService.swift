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
    func scheduleRoutePrompt(
        commuteName: String, destinationName: String, driveRecordID: UUID, zoneNames: String? = nil
    ) {
        let content = Self.promptContent(
            commuteName: commuteName, destinationName: destinationName, driveRecordID: driveRecordID,
            zoneNames: zoneNames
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
        commuteName: String, destinationName: String, driveRecordID: UUID?, zoneNames: String? = nil
    ) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = zoneNames.map { zoneQuestion(around: $0, to: destinationName) } ?? "Save the route you just drove?"
        content.body = "Steddi can guide you the same way to \(destinationName) next time (\(commuteName))."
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

    // Show notification even when app is in foreground
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    // Handle notification tap
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let request = response.notification.request

        // SAVE_ROUTE — post-arrival "save this route?" prompt.
        if request.identifier == ArrivalNotificationService.notificationIdentifier {
            if response.actionIdentifier == "DISMISS" {
                guard let recordID = ArrivalNotificationService.driveRecordID(from: request.content.userInfo) else { return }
                await MainActor.run { RouteSaveAnswers.shared.declined(driveID: recordID) }
            } else if response.actionIdentifier == "SAVE" || response.actionIdentifier == UNNotificationDefaultActionIdentifier {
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

    /// Route a COMMUTE_ALERT response: "Start Commute" (or tapping the body)
    /// kicks off navigation via the shared start mechanism; "Remind Me Later"
    /// reschedules the same alert; "Dismiss" does nothing.
    private func handleCommuteAlert(response: UNNotificationResponse) async {
        let content = response.notification.request.content
        let info = content.userInfo

        switch response.actionIdentifier {
        case CommuteNotificationCenter.startActionIdentifier,
             UNNotificationDefaultActionIdentifier:
            await startCommute(from: info)

        case CommuteNotificationCenter.snoozeActionIdentifier:
            await rescheduleCommuteAlert(content: content, info: info)

        default:
            // DISMISS / dismiss-from-banner — nothing to do.
            break
        }
    }

    /// Hand off to the durable start store so the request survives a cold launch
    /// (the .foreground action may relaunch the app before HomeView attaches).
    private func startCommute(from info: [AnyHashable: Any]) async {
        guard let commuteIdStr = info["commuteId"] as? String,
              let commuteId = UUID(uuidString: commuteIdStr) else { return }
        let direction = (info["direction"] as? String).flatMap(CommuteDirection.init(rawValue:))
        await MainActor.run {
            PendingCommuteStartStore.shared.request(
                .specific(commuteId: commuteId, direction: direction)
            )
        }
    }

    /// Re-arm the commute alert ~15 minutes out, preserving its content and
    /// deep link. Cancels the spent request first so the stable per-commute id
    /// can be reused (and so the dedupe check sees a clear slot).
    private func rescheduleCommuteAlert(content: UNNotificationContent, info: [AnyHashable: Any]) async {
        guard let commuteIdStr = info["commuteId"] as? String,
              let commuteId = UUID(uuidString: commuteIdStr),
              let directionStr = info["direction"] as? String,
              let direction = CommuteDirection(rawValue: directionStr),
              let deepLinkStr = info["deepLink"] as? String,
              let deepLink = URL(string: deepLinkStr) else { return }

        let center = CommuteNotificationCenter.shared
        center.cancelAlert(commuteId: commuteId, direction: direction)
        await center.scheduleAlert(
            commuteId: commuteId,
            direction: direction,
            title: content.title,
            body: content.body,
            deepLink: deepLink,
            fireAfter: CommuteNotificationCenter.snoozeSeconds
        )
    }
}

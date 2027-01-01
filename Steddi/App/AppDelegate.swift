import UIKit
import CarPlay
import SwiftData
import os

private let appLog = Logger(subsystem: "to.nathancurtis.steddi", category: "App")

@main
class AppDelegate: UIResponder, UIApplicationDelegate {

    private var storeIsTemporary = false

    /// True when the saved data could not be opened at launch and an empty store stands in for it.
    var savedDataIsClosed: Bool {
        _ = modelContainer
        return storeIsTemporary
    }

    lazy var modelContainer: ModelContainer = {
        let result = ModelStoreLocator.makeAppContainer()
        if result.isTemporary { appLog.fault("Running on in-memory store") }
        storeIsTemporary = result.isTemporary
        return result.container
    }()

    let locationService = LocationService()
    let offlineCacheService = OfflineCacheService()

    /// Smart-commute notification orchestrator. Lazily built so it shares the
    /// app's ModelContainer and reads the live location fix.
    lazy var commuteNotificationService: CommuteNotificationService = {
        CommuteNotificationService(
            modelContainer: modelContainer,
            // Read off the main actor, so not `locationService.currentLocation`.
            locationProvider: { LocationService.recentCoordinate() }
        )
    }()

    /// The one drive session. It outlives every scene, so a locked phone,
    /// CarPlay alone or a rebuilt view never stops a drive.
    lazy var driveSession: DriveSession = DriveSession.live(
        container: modelContainer, storeIsTemporary: savedDataIsClosed,
        location: locationService, offline: offlineCacheService
    )

    lazy var tripRoads = TripRoadKeeper.live(container: modelContainer, session: driveSession)

    private static let lastWindowKey = "lastPhoneWindow"
    private lazy var phoneWindows = PhoneWindows(
        lastLaunch: UserDefaults.standard.string(forKey: AppDelegate.lastWindowKey)
    )

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Catch uncaught exceptions so we can see what's crashing
        NSSetUncaughtExceptionHandler { exception in
            appLog.fault("UNCAUGHT EXCEPTION: \(exception.name.rawValue): \(exception.reason ?? "no reason")\n\(exception.callStackSymbols.joined(separator: "\n"))")
        }

        // Register BOTH notification categories (SAVE_ROUTE + COMMUTE_ALERT) in a
        // single setNotificationCategories call and become the notification
        // delegate at launch (neither prompts the user). One combined call owns
        // the full set, so the two registrants can never clobber each other via
        // interleaved read-modify-writes against the shared global set. We
        // deliberately do NOT request notification permission here — per the
        // onboarding spec it is never asked at first launch, but with the
        // first commute.
        CommuteNotificationCenter.registerAllCategories()
        ArrivalNotificationService.shared.setupDelegate()

        // Finish any out-of-band tip (consumable) transactions so they don't sit
        // in the StoreKit queue and re-deliver on every launch.
        TipTransactionObserver.start()

        // Migrate the legacy "themeMode" key before the engine reads settings,
        // then spin the engine up so the first frame paints the right palette.
        ThemeModeEx.migrateLegacyIfNeeded()
        _ = ThemeEngine.shared

        MainActor.assumeIsolated {
            let context = modelContainer.mainContext
            MeasurementUnit.chooseAtLaunch {
                // A store that cannot be read may hold commutes, so it counts as history.
                let commutes = (try? context.fetchCount(FetchDescriptor<Commute>())) ?? 1
                let drives = (try? context.fetchCount(FetchDescriptor<DriveRecord>())) ?? 1
                return commutes + drives > 0
            }
        }

        // Register media remote commands (play/pause/skip/seek) so phone nav and
        // CarPlay both route steering-wheel + Control Center input to the active
        // audio app (music-ducking spec).
        MainActor.assumeIsolated { NowPlayingService.shared.registerCommands() }

        // Register the commute-check background task BEFORE launch finishes —
        // BGTaskScheduler requires handlers be registered during launch. We do
        // NOT request notification permission here (spec: never at first launch);
        // that happens from Settings or the first scheduled commute.
        commuteNotificationService.registerBackgroundTask()
        Task {
            // Categories are already registered synchronously above via
            // CommuteNotificationCenter.registerAllCategories(); here we only arm
            // the first refresh if the user granted permission in a prior session.
            await commuteNotificationService.refreshAuthorizationStatus()
            if commuteNotificationService.authorizationStatus == .authorized {
                commuteNotificationService.scheduleBackgroundRefresh()
            }
        }

        _ = NavigationStateManager.shared
        NotificationCenter.default.addObserver(
            self, selector: #selector(sceneWillConnect(_:)), name: UIScene.willConnectNotification, object: nil
        )

        // Wire the road-condition memory service to the shared store and run the
        // 90-day decay sweep on launch so aged-out conditions never accumulate.
        MainActor.assumeIsolated {
            RoadConditionService.shared.configure(container: modelContainer)
            RoadConditionService.shared.sweepExpiredConditions()
            // Wire the speed-camera service to the shared store and sweep aged-out
            // reports (mobile traps after 6h, fixed cameras after a year).
            SpeedCameraService.shared.configure(container: modelContainer)
            SpeedCameraService.shared.sweepExpiredReports()

            // Same backstop for the home-screen widget: an OOM/watchdog kill
            // mid-drive leaves the App Group's kIsNavigating stuck true, so the
            // widget shows a phantom live nav. At launch we're not in a live
            // session, so clear a crash-orphaned "navigating" flag + its stale
            // ETA. No-op when actually navigating.
            NavigationStateManager.shared.reconcileWidgetSessionAtLaunch()

            driveSession.attach()
            // iOS may have brought the app back by itself after closing it mid-drive, with no screen
            // to follow. The drive goes on with the Lock Screen card it had; any other card left is old.
            LiveActivityService.shared.adoptLeftover()
            if !driveSession.resumeAtLaunch() { LiveActivityService.shared.cleanupOrphanedActivities() }
            var moment = CalmMoment()
            ThemeEngine.shared.isCalm = { [driveSession] in
                guard let engine = driveSession.drive?.engine, engine.isNavigating else { return nil }
                return moment.isCalm(
                    turn: engine.currentStepIndex, metersToTurn: engine.stepDistanceRaw,
                    speedMPS: engine.currentSpeedMph / 2.23694, at: Date()
                )
            }
            tripRoads.registerBackgroundTask()
        }

        return true
    }

    /// Called by the phone scene: UIKit does not call `applicationDidBecomeActive` in a scene-based app.
    func phoneSceneDidBecomeActive() {
        LiveActivityService.shared.restoreIfNeeded()
        VoiceGuidanceService.shared.returnedToScreen()
        tripRoads.wake()
        Task {
            await commuteNotificationService.refreshIdleCommuteETA()
        }
    }

    @objc private func sceneWillConnect(_ notification: Notification) {
        guard let session = (notification.object as? UIScene)?.session, session.role == .windowApplication else { return }
        phoneWindows.connected(session.persistentIdentifier)
        UserDefaults.standard.set(session.persistentIdentifier, forKey: Self.lastWindowKey)
    }

    /// iOS calls this for a swipe in the app switcher and not when it closes the app itself, which
    /// `applicationWillTerminate` cannot tell apart.
    func application(_ application: UIApplication, didDiscardSceneSessions sceneSessions: Set<UISceneSession>) {
        let windows = sceneSessions.filter { $0.role == .windowApplication }.map(\.persistentIdentifier)
        guard let close = phoneWindows.closed(Set(windows)) else { return }
        driveSession.appWasClosed(close)
    }

    func applicationWillTerminate(_ application: UIApplication) {
        LiveActivityService.shared.endActivityImmediately()
        NavigationStateManager.shared.clearLiveWidget()
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        if connectingSceneSession.role == .carTemplateApplication {
            let config = UISceneConfiguration(name: "CarPlay", sessionRole: connectingSceneSession.role)
            config.delegateClass = CarPlaySceneDelegate.self
            return config
        }

        if connectingSceneSession.role.rawValue == "CPTemplateApplicationDashboardSceneSessionRoleApplication" {
            let config = UISceneConfiguration(name: "CarPlay Dashboard", sessionRole: connectingSceneSession.role)
            config.delegateClass = CarPlayDashboardDelegate.self
            return config
        }

        let config = UISceneConfiguration(name: "Default", sessionRole: connectingSceneSession.role)
        config.delegateClass = PhoneSceneDelegate.self
        return config
    }
}

/// Which phone windows are open, to tell when the driver has closed the last one.
struct PhoneWindows {
    private var open: Set<String> = []
    private let lastLaunch: String?

    init(lastLaunch: String?) {
        self.lastLaunch = lastLaunch
    }

    mutating func connected(_ id: String) { open.insert(id) }

    /// Nil when the app is still open in another window, or the window has nothing to do with a drive.
    mutating func closed(_ ids: Set<String>) -> DriveSession.AppClose? {
        if !open.isDisjoint(with: ids) {
            open.subtract(ids)
            return open.isEmpty ? .now : nil
        }
        guard let lastLaunch, ids.contains(lastLaunch) else { return nil }
        return .beforeThisLaunch
    }
}

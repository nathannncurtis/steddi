import UIKit
import CarPlay
import CoreLocation
import os

private let carplayLog = Logger(subsystem: "to.nathancurtis.steddi", category: "CarPlay")

/// Connects the car's screen to the running drive. Coming or going never changes the drive.
class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {

    private var carWindow: CPWindow?
    private var mapController: CarPlayMapController?
    private var screen: CarPlayScreen?
    private var coordinator: CarPlayDriveCoordinator?
    private var browser: CarPlayBrowser?
    private var launchURL: URL?

    // MARK: - Scene

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        launchURL = connectionOptions.urlContexts.first?.url
    }

    /// The dashboard's buttons open these links to bring this screen forward.
    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        guard let url = URLContexts.first?.url else { return }
        open(url)
    }

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController,
        to window: CPWindow
    ) {
        connect(interfaceController, window: window, scene: templateApplicationScene)
    }

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didDisconnect interfaceController: CPInterfaceController,
        from window: CPWindow
    ) {
        disconnect()
    }

    func sceneWillEnterForeground(_ scene: UIScene) { CarScreens.shared.mainScreen(isInFront: true) }

    func sceneDidBecomeActive(_ scene: UIScene) { CarScreens.shared.mainScreen(isInFront: true) }

    func sceneDidEnterBackground(_ scene: UIScene) { CarScreens.shared.mainScreen(isInFront: false) }

    func contentStyleDidChange(_ contentStyle: UIUserInterfaceStyle) {
        mapController?.applyMapStyle()
    }

    // MARK: - Connect

    private func connect(
        _ interfaceController: CPInterfaceController,
        window: CPWindow,
        scene: CPTemplateApplicationScene
    ) {
        guard let app = UIApplication.shared.delegate as? AppDelegate else { return }
        if coordinator != nil { disconnect() }
        let session = app.driveSession
        let phoneLocation = app.locationService
        let locationProblem: () -> LocationProblem? = { [weak phoneLocation] in
            phoneLocation.flatMap {
                LocationProblem.access($0.authorizationStatus, isReducedAccuracy: $0.isReducedAccuracy)
            }
        }

        CarPlayReport.shared.connected()
        let map = CarPlayMapController()
        map.isOnScreen = { [weak scene] in scene?.activationState != .background }
        map.isFullScreen = true
        map.songs = .shared
        map.location = { [weak phoneLocation] in phoneLocation }
        map.lacksLiveTraffic = { [weak session] in session?.lacksLiveTraffic ?? false }
        map.lastPosition = { [weak phoneLocation] in phoneLocation?.currentLocation }
        window.rootViewController = map
        // UIKit loads the view at the next layout pass; loading it now draws an active route at once.
        map.loadViewIfNeeded()

        let screen = CarPlayScreen(interfaceController: interfaceController, map: map)
        let coordinator = CarPlayDriveCoordinator(
            session: session, mirror: .shared, surface: screen, locationProblem: locationProblem
        )
        let browser = CarPlayBrowser(
            interfaceController: interfaceController,
            container: app.modelContainer,
            session: session,
            savedDataIsClosed: app.savedDataIsClosed,
            location: { [weak map] in map?.currentUserLocation },
            locationProblem: locationProblem,
            showPreview: { [weak screen] in screen?.showPreview($0, onCancel: $1) }
        )
        screen.coordinator = coordinator
        screen.onCommutes = { [weak browser] in browser?.showCommutes() }
        screen.onPlaces = { [weak browser] in browser?.showPlaces() }
        screen.onPosition = { [weak browser] in browser?.positionArrived() }
        screen.onStartPreviewed = { [weak session] plan, context in session?.begin(plan: plan, context: context) }

        carWindow = window
        mapController = map
        self.screen = screen
        self.coordinator = coordinator
        self.browser = browser

        NavigationStateManager.shared.isCarPlayActive = true
        NowPlayingService.shared.registerCommands()
        session.carConnected()
        session.resumeInterruptedDrive()

        // The root stays this one map template: replacing it crashes the iOS 26 simulator.
        interfaceController.setRootTemplate(screen.mapTemplate, animated: false) { [weak self] success, error in
            if !success {
                let reason = error?.localizedDescription ?? "no reason"
                carplayLog.error("setRootTemplate failed: \(reason, privacy: .public)")
                CarPlayReport.shared.save("CarPlay did not take Steddi's screen: \(reason)")
            }
            guard let self, self.coordinator === coordinator else { return }
            coordinator.start()
            if let url = self.launchURL {
                self.launchURL = nil
                self.open(url)
            }
        }
    }

    private func disconnect() {
        coordinator?.stop()
        screen?.close()
        coordinator = nil
        screen = nil
        browser = nil
        mapController = nil
        carWindow = nil
        NavigationStateManager.shared.isCarPlayActive = false
        CarScreens.shared.mainScreen(isInFront: true)
        DriveSession.shared?.carDisconnected()
    }

    // MARK: - Links

    private func open(_ url: URL) {
        guard let browser else {
            launchURL = url
            return
        }
        let phase = DriveSession.shared?.phase
        guard phase != .active, phase != .betweenLegs else { return }
        switch PhoneSceneDelegate.resolveRoute(from: url) {
        case .startFirstActiveCommute:
            browser.startFirstCommute()
        case .startSpecificCommute(let id, let direction):
            browser.startCommute(id: id, direction: direction)
        case .navigate(let name, let latitude, let longitude):
            browser.startPlace(
                name: name, coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
            )
        case .showPlaces:
            browser.showPlaces()
        default:
            break
        }
    }
}

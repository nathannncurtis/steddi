import UIKit
import CarPlay
import MapKit
import Observation

/// Steddi's card on the CarPlay Dashboard: the live map, and two shortcuts while no drive is running.
class CarPlayDashboardDelegate: UIResponder, CPTemplateApplicationDashboardSceneDelegate {

    struct Buttons: Equatable {
        enum Kind: Equatable {
            case shortcuts
            case driving(instruction: String, eta: String, distance: String)
        }
        let kind: Kind
        let accent: String
    }

    private var controller: CPDashboardController?
    private var dashboardWindow: UIWindow?
    private weak var dashboardScene: CPTemplateApplicationDashboardScene?
    private(set) var map: CarPlayMapController?
    private var needsFreshMap = false
    private var shown: Buttons?
    private var connection = 0

    private var session: DriveSession? { DriveSession.shared }

    private var locationProblem: LocationProblem? {
        guard let location = (UIApplication.shared.delegate as? AppDelegate)?.locationService else { return nil }
        return LocationProblem.access(location.authorizationStatus, isReducedAccuracy: location.isReducedAccuracy)
    }

    func templateApplicationDashboardScene(
        _ templateApplicationDashboardScene: CPTemplateApplicationDashboardScene,
        didConnect dashboardController: CPDashboardController,
        to window: UIWindow
    ) {
        controller = dashboardController
        dashboardWindow = window
        dashboardScene = templateApplicationDashboardScene

        needsFreshMap = !templateApplicationDashboardScene.isInForeground
        probe("connect")
        Task { @MainActor [weak self] in
            while let self, self.dashboardWindow != nil { self.probe("tick"); try? await Task.sleep(for: .seconds(3)) }
        }
        showMap(in: window)

        NotificationCenter.default.addObserver(
            self, selector: #selector(accentChanged), name: .steddiAccentColorChanged, object: nil
        )
        connection += 1
        session?.resumeInterruptedDrive()
        observe(connection)
    }

    func templateApplicationDashboardScene(
        _ templateApplicationDashboardScene: CPTemplateApplicationDashboardScene,
        didDisconnect dashboardController: CPDashboardController,
        from window: UIWindow
    ) {
        NotificationCenter.default.removeObserver(self, name: .steddiAccentColorChanged, object: nil)
        connection += 1
        map?.stopNavigation()
        map = nil
        controller = nil
        dashboardWindow = nil
        shown = nil
    }

    // MARK: - Map

    func sceneWillEnterForeground(_ scene: UIScene) { freshenMap() }

    func sceneDidBecomeActive(_ scene: UIScene) { freshenMap() }

    func sceneDidEnterBackground(_ scene: UIScene) { needsFreshMap = true }

    /// CarPlay connects the Dashboard before anyone looks at it, and a map made then stays an empty grid.
    private func freshenMap() {
        probe("freshen needsFresh=\(needsFreshMap)")
        if UserDefaults.standard.bool(forKey: "probeOldDashboard") { return }
        guard needsFreshMap, let dashboardWindow else { return }
        needsFreshMap = false
        map?.stopNavigation()
        showMap(in: dashboardWindow)
        refresh()
    }

    private func probe(_ what: String) {
        let view = map?.view.subviews.compactMap { $0 as? MKMapView }.first
        NSLog("PROBE dash \(what) scene=\(dashboardScene?.activationState.rawValue ?? -9) app=\(UIApplication.shared.applicationState.rawValue) window=\(String(describing: dashboardWindow?.frame)) hidden=\(String(describing: dashboardWindow?.isHidden)) map=\(String(describing: view?.bounds)) insets=\(String(describing: view?.safeAreaInsets)) dist=\(view?.camera.centerCoordinateDistance ?? -1) lat=\(view?.centerCoordinate.latitude ?? 0) following=\(map?.follower?.isActive ?? false) writes=\(map?.follower?.cameraWrites ?? -1)")
    }

    private func showMap(in window: UIWindow) {
        let map = CarPlayMapController()
        map.carStyle = { [weak window] in window?.traitCollection.userInterfaceStyle ?? .unspecified }
        map.isOnScreen = { [weak self] in self?.dashboardScene?.activationState != .background }
        window.rootViewController = map
        map.loadViewIfNeeded()
        self.map = map
    }

    private func observe(_ connection: Int) {
        guard connection == self.connection else { return }
        withObservationTracking {
            refresh()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observe(connection) }
        }
    }

    @objc private func accentChanged() {
        refresh()
    }

    private func refresh() {
        guard let controller, let session else { return }
        if session.phase == .active, let drive = session.drive {
            map?.startNavigation(routeCoords: drive.plan.polyline)
        } else if session.drive == nil || session.phase == .arrived {
            map?.stopNavigation()
        }
        let next = Self.buttons(
            for: session, accent: SteddiTheme.currentAccentOption.rawValue, locationProblem: locationProblem
        )
        guard next != shown else { return }
        shown = next
        controller.shortcutButtons = make(next.kind)
    }

    static func buttons(for session: DriveSession, accent: String, locationProblem: LocationProblem?) -> Buttons {
        guard session.phase == .active, let engine = session.drive?.engine else {
            return Buttons(kind: .shortcuts, accent: accent)
        }
        let pause = CarPlayGuidance.pause(
            engine: engine.guidanceState, session: session.guidance, locationProblem: locationProblem
        )
        return Buttons(
            kind: .driving(
                instruction: pause?.text ?? engine.instruction,
                eta: NavigationAttributes.ContentState.duration(minutes: engine.etaMinutes),
                distance: engine.distanceRemaining
            ),
            accent: accent
        )
    }

    private func make(_ kind: Buttons.Kind) -> [CPDashboardButton] {
        switch kind {
        case .driving(let instruction, let eta, let distance):
            return [button("location.fill", [instruction, "Navigating"], [eta, distance]) {
                $0.openMainScreen(.showNavigation)
            }]
        case .shortcuts:
            return [
                button("car.fill", ["Start Commute", "Commute"], ["Tap to navigate", "Go"]) { $0.startCommute() },
                button("clock.fill", ["Recent Places", "Recents"], ["Navigate somewhere", "Places"]) {
                    $0.openMainScreen(.showPlaces)
                },
            ]
        }
    }

    private func button(
        _ symbol: String,
        _ titles: [String],
        _ subtitles: [String],
        action: @escaping @MainActor (CarPlayDashboardDelegate) -> Void
    ) -> CPDashboardButton {
        let image = UIImage(systemName: symbol)?
            .withTintColor(SteddiTheme.accentUIColor, renderingMode: .alwaysOriginal) ?? UIImage()
        return CPDashboardButton(titleVariants: titles, subtitleVariants: subtitles, image: image) { [weak self] _ in
            guard let self else { return }
            action(self)
        }
    }

    /// Starts from here when the direction and route are known; otherwise the main screen asks.
    private func startCommute() {
        guard let app = UIApplication.shared.delegate as? AppDelegate else { return }
        let rows = CarPlayCommuteRow.active(
            in: app.modelContainer.mainContext,
            location: CarPlayBrowser.recent(map?.currentUserLocation, now: Date())
        )
        guard let row = rows.first, case .start(let direction) = row.tap else {
            openMainScreen(.startCommute)
            return
        }
        Task { @MainActor [weak self] in
            let outcome = await app.driveSession.start(
                .commute(id: row.id, direction: direction), preview: .whenCommuteAsks
            )
            switch outcome {
            case .started, .busy: break
            case .needsPreview, .needsDirection, .failed: self?.openMainScreen(.startCommute)
            }
        }
    }

    private func openMainScreen(_ link: DashboardLink) {
        dashboardScene?.open(link.url, options: nil) { _ in }
    }
}

private extension UIScene {
    var isInForeground: Bool { activationState == .foregroundActive || activationState == .foregroundInactive }
}

private enum DashboardLink: String {
    case startCommute = "start-commute"
    case showPlaces = "places"
    case showNavigation = "navigate"

    var url: URL { URL(string: "steddi://\(rawValue)")! }
}

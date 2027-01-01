import UIKit
import CarPlay
import Observation

/// Steddi's card on the CarPlay Dashboard: the live map, and two shortcuts while no drive is running.
class CarPlayDashboardDelegate: UIResponder, CPTemplateApplicationDashboardSceneDelegate {

    struct Buttons: Equatable {
        enum Kind: Equatable {
            /// The commute the button starts; nil when the full screen has to ask.
            case shortcuts(CarPlayCommuteRow.Choice?)
            case finding
            case driving(instruction: String, eta: String, distance: String)
            case arrived(place: String)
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

    private var start: CarPlayStart?
    private var commute: CarPlayCommuteRow?
    private var commutePlace: CLLocation?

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
        CarScreens.shared.dashboard(isInFront: templateApplicationDashboardScene.isInForeground)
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
        CarScreens.shared.dashboard(isInFront: false)
        map?.stopNavigation()
        map = nil
        controller = nil
        dashboardWindow = nil
        shown = nil
    }

    // MARK: - Map

    func sceneWillEnterForeground(_ scene: UIScene) { cameToFront() }

    func sceneDidBecomeActive(_ scene: UIScene) { cameToFront() }

    func sceneDidEnterBackground(_ scene: UIScene) {
        needsFreshMap = true
        CarScreens.shared.dashboard(isInFront: false)
    }

    private func cameToFront() {
        CarScreens.shared.dashboard(isInFront: true)
        freshenMap()
    }

    /// CarPlay connects the Dashboard before anyone looks at it, and a map made then stays an empty grid.
    private func freshenMap() {
        guard needsFreshMap, let dashboardWindow else { return }
        needsFreshMap = false
        map?.stopNavigation()
        showMap(in: dashboardWindow)
        refresh()
    }

    private func showMap(in window: UIWindow) {
        let map = CarPlayMapController()
        map.carStyle = { [weak window] in window?.traitCollection.userInterfaceStyle ?? .unspecified }
        map.isOnScreen = { [weak self] in self?.dashboardScene?.activationState != .background }
        map.lastPosition = { (UIApplication.shared.delegate as? AppDelegate)?.locationService.currentLocation }
        map.onIdlePosition = { [weak self] in self?.moved(to: $0) }
        window.rootViewController = map
        map.loadViewIfNeeded()
        self.map = map
        pickCommute()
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

    private var freshLocation: CLLocation? {
        let phone = (UIApplication.shared.delegate as? AppDelegate)?.locationService.currentLocation
        return CarPlayBrowser.recent(map?.currentUserLocation, now: Date()) ?? CarPlayBrowser.recent(phone, now: Date())
    }

    private func pickCommute() {
        guard let app = UIApplication.shared.delegate as? AppDelegate else { return }
        commutePlace = freshLocation
        commute = CarPlayCommuteRow.first(in: app.modelContainer.mainContext, location: commutePlace)
    }

    /// The button's words stay put until the car is somewhere else.
    private func moved(to place: CLLocation) {
        if let commutePlace, place.distance(from: commutePlace) < CarPlayFoundStart.maxMovedMeters { return }
        pickCommute()
        refresh()
    }

    private func refresh() {
        guard let controller, let session else { return }
        if session.phase == .active, let drive = session.drive {
            map?.startNavigation(routeCoords: drive.plan.polyline)
        } else if session.drive == nil || session.isParked {
            map?.stopNavigation()
        }
        let next = Self.buttons(
            for: session, accent: SteddiTheme.currentAccentOption.rawValue, locationProblem: locationProblem,
            commute: commute?.known
        )
        guard next != shown else { return }
        shown = next
        controller.shortcutButtons = make(next.kind)
    }

    static func buttons(
        for session: DriveSession, accent: String, locationProblem: LocationProblem?,
        commute: CarPlayCommuteRow.Choice? = nil
    ) -> Buttons {
        if let drive = session.drive, drive.engine.hasArrived, !session.isParked {
            return Buttons(kind: .arrived(place: drive.context.destinationName), accent: accent)
        }
        if session.phase == .routing { return Buttons(kind: .finding, accent: accent) }
        guard session.phase == .active, let engine = session.drive?.engine else {
            return Buttons(kind: .shortcuts(commute), accent: accent)
        }
        let pause = CarPlayGuidance.pause(
            engine: engine.guidanceState, session: session.guidance, locationProblem: locationProblem,
            signal: engine.signal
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
            return [button("location.fill", [instruction, "Navigating"], distance.isEmpty ? [eta] : ["\(eta), \(distance)", eta]) {
                $0.openMainScreen(.showNavigation)
            }]
        case .arrived(let place):
            return [button(
                NavigationAttributes.arrivalSymbol, ["Arrived at \(place)", "Arrived"], [place]
            ) { $0.openMainScreen(.showNavigation) }]
        case .finding:
            return [button("car.fill", ["Finding the route", "Finding"], ["One moment"]) { _ in }, places()]
        case .shortcuts(let commute):
            return [
                button(
                    "car.fill", commute.map { [$0.title, "Commute"] } ?? ["Start Commute", "Commute"],
                    [commute?.detail ?? "Tap to navigate", "Go"]
                ) { $0.startCommute() },
                places(),
            ]
        }
    }

    private func places() -> CPDashboardButton {
        button("clock.fill", ["Places"], ["Pick a place", "Saved"]) {
            $0.openMainScreen(.showPlaces)
        }
    }

    private func button(
        _ symbol: String,
        _ titles: [String],
        _ subtitles: [String],
        action: @escaping @MainActor (CarPlayDashboardDelegate) -> Void
    ) -> CPDashboardButton {
        let image = CarPlayScreen.glyph(symbol, size: 24) ?? UIImage()
        return CPDashboardButton(titleVariants: titles, subtitleVariants: subtitles, image: image) { [weak self] _ in
            guard let self else { return }
            action(self)
        }
    }

    /// Starts from here when the direction and route are known; otherwise the main screen asks.
    private func startCommute() {
        guard let app = UIApplication.shared.delegate as? AppDelegate else { return }
        CarPlayFoundStart.leave(nil)
        guard let row = commute, let known = row.known else {
            openMainScreen(.startCommute)
            return
        }
        let place = freshLocation
        let start = self.start ?? CarPlayStart(session: app.driveSession)
        self.start = start
        start.begin(.commute(id: row.id, direction: known.direction), preview: .whenCommuteAsks, finished: { [weak self] outcome in
            switch outcome {
            case .started, .busy: break
            case .needsPreview, .failed:
                CarPlayFoundStart.leave(CarPlayFoundStart(name: row.name, outcome: outcome, place: place, foundAt: Date()))
                self?.openMainScreen(.startCommute)
            case .needsDirection:
                self?.openMainScreen(.startCommute)
            }
        })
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

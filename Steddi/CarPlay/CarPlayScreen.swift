import UIKit
import CarPlay
import MapKit

/// The car's map template: turn cards, buttons, alerts, panning and the route preview.
@MainActor
final class CarPlayScreen: NSObject, CarPlaySurface {

    private enum Mode {
        case idle, preview, guiding
    }

    let mapTemplate = CPMapTemplate()
    weak var coordinator: CarPlayDriveCoordinator?
    var onCommutes: (() -> Void)?
    var onPlaces: (() -> Void)?
    /// Every position while no drive runs.
    var onPosition: (() -> Void)?
    var onStartPreviewed: ((RoutePlan, DriveContext) -> Void)?

    private let interfaceController: CPInterfaceController
    private let map: CarPlayMapController

    private var mode: Mode = .idle
    private var trip: CPTrip?
    private var navigation: CPNavigationSession?
    private var isHeldForReroute = false
    private var maneuvers: [(spec: CarPlayManeuver, item: CPManeuver)] = []
    private var speedLimit: String?
    private var voiceShown = VoiceGuidanceService.shared.enabled

    private var shownAlert: (item: CPNavigationAlert, alert: CarPlayAlert)?
    private var waitingAlert: CarPlayAlert?

    private var preview: CarPlayRoutePreview?
    private var previewTrip: CPTrip?
    /// Set while the preview is the one open on the phone.
    private var phonePreview: UUID?
    private var previewCancel: (() -> Void)?

    private var end = CarPlayEndButton()
    private var disarmTask: Task<Void, Never>?
    private var idleBar = CarPlayIdleBar()
    private var isFinding = false
    private var isPanning = false
    private static let barSeconds = 8
    private var barTask: Task<Void, Never>?
    private var pinchScale: CGFloat = 1
    private let report: CarPlayReport
    private static let checkSeconds = 15
    private var checkTask: Task<Void, Never>?
    private var lastAnswer: Date?

    init(interfaceController: CPInterfaceController, map: CarPlayMapController, report: CarPlayReport = .shared) {
        self.interfaceController = interfaceController
        self.map = map
        self.report = report
        super.init()
        mapTemplate.automaticallyHidesNavigationBar = true
        mapTemplate.hidesButtonsWithNavigationBar = false
        mapTemplate.guidanceBackgroundColor = Self.cardColor.uiColor
        mapTemplate.mapDelegate = self
        map.onFreeLookChanged = { [weak self] isFreeLook in
            guard let self, !isFreeLook, self.isPanning else { return }
            self.mapTemplate.dismissPanningInterface(animated: true)
        }
        map.onIdlePosition = { [weak self] location in
            guard let self else { return }
            self.onPosition?()
            guard location.speed >= 0 else { return }
            self.followPreview(location)
            let mps = location.speed
            let hid = self.idleBar.hides
            self.idleBar.update(mph: mps * 2.23694, at: Date())
            if self.idleBar.hides != hid, self.mode == .idle { self.applyButtons() }
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(accentChanged), name: .steddiAccentColorChanged, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(settingsChanged), name: UserDefaults.didChangeNotification, object: nil
        )
        applyButtons()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func close() {
        map.stopSlide()
        disarmTask?.cancel()
        checkTask?.cancel()
        preview?.cancel()
        map.stopNavigation()
        map.onFreeLookChanged = nil
        map.onIdlePosition = nil
        mapTemplate.mapDelegate = nil
    }

    // MARK: - Trip

    func beginTrip(to name: String, destination: CLLocationCoordinate2D?, route: [CLLocationCoordinate2D]) {
        closePreview()
        endPanning()
        if interfaceController.presentedTemplate != nil {
            interfaceController.dismissTemplate(animated: false) { _, _ in }
        }
        interfaceController.popToRootTemplate(animated: false) { _, _ in }

        let end = destination ?? route.last
        let trip = Self.trip(to: name, at: end, choices: [CPRouteChoice(
            summaryVariants: [name], additionalInformationVariants: [], selectionSummaryVariants: [name]
        )])
        self.trip = trip
        maneuvers = []
        disarmTask?.cancel()
        self.end = CarPlayEndButton()
        report.note("start of a trip")
        navigation = mapTemplate.startNavigationSession(for: trip)
        map.startNavigation(routeCoords: route)
        mode = .guiding
        applyButtons()
        watchCar()
    }

    private func watchCar() {
        checkTask?.cancel()
        lastAnswer = nil
        checkTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.checkSeconds))
                guard let self, !Task.isCancelled else { return }
                guard !self.carAnswers() else { continue }
                // Unplugging ends the trip within a moment and is no problem.
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, self.checkCar() else { return }
            }
        }
    }

    /// CarPlay names the template on top while it is there. Once its side is gone there is none, and only the map
    /// that Steddi draws stays on screen.
    private func carAnswers() -> Bool {
        guard interfaceController.topTemplate != nil else { return false }
        lastAnswer = Date()
        return true
    }

    func checkCar() -> Bool {
        if carAnswers() { return true }
        report.save("CarPlay stopped showing Steddi's cards and buttons.", lastAnswer: lastAnswer)
        return false
    }

    /// Keeps the buttons in view for a moment, so the crossed-out speaker is seen.
    func holdBar() {
        barTask?.cancel()
        barTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.barSeconds))
            guard !Task.isCancelled else { return }
            self?.barTask = nil
            self?.applyButtons()
        }
        applyButtons()
    }

    func setManeuvers(_ next: [CarPlayManeuver]) {
        guard let navigation else { return }
        let known = maneuvers
        var added: [CPManeuver] = []
        maneuvers = next.map { spec in
            if let match = known.first(where: { $0.spec == spec }) { return match }
            let item = Self.maneuver(spec)
            added.append(item)
            return (spec, item)
        }
        report.note("\(maneuvers.count) turns, \(added.count) new")
        if !added.isEmpty { navigation.add(added) }
        navigation.upcomingManeuvers = maneuvers.map(\.item)
        updateSongCardRoom()
    }

    func updateManeuver(id: Int, _ estimate: CarPlayEstimate) {
        guard let item = maneuvers.first(where: { $0.spec.id == id })?.item else { return }
        report.note("distance to the turn")
        navigation?.updateEstimates(Self.estimates(estimate), for: item)
    }

    func updateTrip(_ estimate: CarPlayEstimate, speed: CarPlaySpeed?) {
        guard let trip else { return }
        report.note(speed == nil ? "arrival" : "arrival with speed")
        mapTemplate.update(Self.estimates(estimate, speed: speed), for: trip, with: .default)
    }

    func pause(_ reason: CarPlayPause) {
        let text = reason.explanation
        let color = Self.cardColor.uiColor
        isHeldForReroute = reason == .rerouting
        report.note("pause, \(Self.kind(of: reason))")
        switch reason {
        case .rerouting: navigation?.pauseTrip(for: .rerouting, description: text, turnCardColor: color)
        case .offRoute: navigation?.pauseTrip(for: .proceedToRoute, description: text, turnCardColor: color)
        case .arrived: navigation?.pauseTrip(for: .arrived, description: text, turnCardColor: color)
        case .loadingLeg: navigation?.pauseTrip(for: .loading, description: text, turnCardColor: color)
        case .noPosition, .waitingForGPS: navigation?.pauseTrip(for: .locating, description: text, turnCardColor: color)
        }
    }

    func resume(
        _ next: [CarPlayManeuver], maneuver: CarPlayEstimate, trip: CarPlayEstimate, speed: CarPlaySpeed?
    ) {
        guard let navigation, let first = next.first else { return }
        maneuvers = next.map { ($0, Self.maneuver($0)) }
        let items = maneuvers.map(\.item)
        let lanes = CPLaneGuidance()
        lanes.lanes = []
        lanes.instructionVariants = first.instructions
        // CarPlay closes the app when a trip resumes from any pause but this one.
        if !isHeldForReroute { pause(.rerouting) }
        isHeldForReroute = false
        report.note("resume with \(items.count) turns")
        navigation.resumeTrip(updatedRouteInformation: CPRouteInformation(
            maneuvers: items,
            laneGuidances: [],
            currentManeuvers: Array(items.prefix(1)),
            currentLaneGuidance: lanes,
            trip: Self.estimates(trip, speed: speed),
            maneuverTravelEstimates: Self.estimates(maneuver)
        ))
        navigation.upcomingManeuvers = items
        updateSongCardRoom()
        updateManeuver(id: first.id, maneuver)
        updateTrip(trip, speed: speed)
    }

    func finishTrip() {
        report.note("trip finished")
        navigation?.finishTrip()
        forgetTrip()
    }

    func cancelTrip() {
        if navigation != nil { report.note("trip canceled") }
        navigation?.cancelTrip()
        forgetTrip()
    }

    private static func kind(of reason: CarPlayPause) -> String {
        switch reason {
        case .rerouting: return "rerouting"
        case .offRoute: return "off route"
        case .arrived: return "arrived"
        case .loadingLeg: return "loading"
        case .noPosition: return "no position"
        case .waitingForGPS: return "waiting for GPS"
        }
    }

    private func forgetTrip() {
        checkTask?.cancel()
        checkTask = nil
        barTask?.cancel()
        barTask = nil
        navigation = nil
        trip = nil
        maneuvers = []
    }

    func showIdle() {
        endPanning()
        map.stopNavigation()
        guard mode != .preview else { return }
        mode = .idle
        applyButtons()
    }

    func showFinding(_ isFinding: Bool) {
        self.isFinding = isFinding
        applyButtons()
    }

    func showSpeedLimit(_ text: String?) {
        speedLimit = text
        applyButtons()
    }

    // MARK: - Alerts

    func present(_ alert: CarPlayAlert) {
        // Presenting over a visible alert does nothing, so the next one waits for it to leave.
        guard mapTemplate.currentNavigationAlert == nil else {
            waitingAlert = alert
            return
        }
        let made = navigationAlert(alert)
        shownAlert = (made, alert)
        updateSongCardRoom()
        report.note("alert")
        mapTemplate.present(navigationAlert: made, animated: true)
    }

    func updateAlert(_ alert: CarPlayAlert) {
        if waitingAlert != nil {
            waitingAlert = alert
            return
        }
        let text = Self.text(for: alert)
        shownAlert?.alert = alert
        shownAlert?.item.updateTitleVariants(text.titles, subtitleVariants: text.subtitles)
    }

    func dismissAlert() {
        waitingAlert = nil
        shownAlert = nil
        mapTemplate.dismissNavigationAlert(animated: true) { _ in }
    }

    static func text(for alert: CarPlayAlert) -> (titles: [String], subtitles: [String]) {
        switch alert {
        case .nextLeg(_, let arrivedAt, let next, let failed):
            return (
                ["Arrived at \(arrivedAt)", "Arrived"],
                [failed ? "The next route did not load. Try again." : next.map { "Next stop: \($0)" } ?? "Continue the trip?"]
            )
        case .camera(_, let title, let detail, _):
            return (["\(title) ahead", title], [detail, detail.components(separatedBy: ", ")[0]])
        case .zone(_, let name):
            return (["No-go zone ahead"], ["Your route goes through \(name)", name])
        case .fasterRoute(_, let name, let minutes):
            return (
                ["Save about \(NavigationAttributes.ContentState.duration(minutes: minutes))"],
                [name.map { $0.isEmpty ? "Faster route" : "Faster route: \($0)" } ?? "Faster route"]
            )
        case .arrived(_, let name, let side):
            return (side.words.map { [$0] } ?? ["You have arrived", "Arrived"], [name])
        }
    }

    private func navigationAlert(_ alert: CarPlayAlert) -> CPNavigationAlert {
        let parts: (accept: String, decline: String?, icon: String)
        switch alert {
        case .nextLeg: parts = ("Go to Next Stop", "Pause Trip", NavigationAttributes.arrivalSymbol)
        case .camera(_, _, _, let symbol): parts = ("OK", nil, symbol)
        case .zone: parts = ("OK", nil, "exclamationmark.triangle.fill")
        case .fasterRoute: parts = ("Switch", "Stay", "arrow.triangle.branch")
        case .arrived: parts = ("OK", nil, NavigationAttributes.arrivalSymbol)
        }
        let text = Self.text(for: alert)
        let made = CPNavigationAlert(
            titleVariants: text.titles,
            subtitleVariants: text.subtitles,
            image: Self.glyph(parts.icon, size: 28),
            primaryAction: CPAlertAction(title: parts.accept, style: .default) { [weak self] _ in
                self?.coordinator?.alertAccepted(alert)
            },
            secondaryAction: parts.decline.map { title in
                CPAlertAction(title: title, style: .cancel) { [weak self] _ in
                    self?.coordinator?.alertDeclined(alert)
                }
            },
            duration: 0
        )
        // The security scan still builds with Xcode 26, which does not know the close button.
        #if compiler(>=6.4)
        if #available(iOS 27.0, *), case .nextLeg = alert { made.showsCloseButton = false }
        #endif
        return made
    }

    /// A tapped button may report the alert gone before it reports itself, so the answer gets a moment to come in.
    private func noteClosed(_ alert: CarPlayAlert) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            self?.coordinator?.alertClosed(alert)
        }
    }

    // MARK: - Route preview

    func showPhonePreview(_ open: OpenPreview) {
        showPreview(open.preview, selected: open.selectedIndex)
        phonePreview = open.id
    }

    func closePhonePreview(_ id: UUID) {
        if phonePreview == id { closePreview() }
    }

    /// `onCancel` brings back the list the place was picked from.
    func showPreview(_ drivePreview: DrivePreview, onCancel: (() -> Void)? = nil) {
        showPreview(drivePreview, selected: 0)
        previewCancel = onCancel
    }

    private func showPreview(_ drivePreview: DrivePreview, selected: Int) {
        guard mode != .guiding, !drivePreview.routes.isEmpty else { return }
        closePreview()
        let preview = CarPlayRoutePreview(preview: drivePreview)
        preview.select(selected)
        let name = drivePreview.context.destinationName
        let unit = MeasurementUnit.current
        let times = drivePreview.routes.prefix(3).map(\.expectedTravelTime)
        // CarPlay selects the first choice, so the chosen route leads.
        let order = Self.choiceOrder(count: drivePreview.routes.count, selected: selected)
        let choices = order.map { index in
            let route = drivePreview.routes[index]
            let summary = route.name.isEmpty ? "Route \(index + 1)" : "Via \(route.name)"
            let choice = CPRouteChoice(
                summaryVariants: [summary],
                additionalInformationVariants: Self.details(
                    of: route, labels: drivePreview.labels(for: index),
                    distance: CarPlayRoutePreview.detail(
                        index, seconds: times, distance: unit.formatNavDistance(meters: route.distance)
                    )
                ),
                selectionSummaryVariants: [summary]
            )
            choice.userInfo = index
            return choice
        }
        let trip = Self.trip(
            to: name, at: drivePreview.context.destination ?? drivePreview.routes[0].polyline.last, choices: choices
        )
        self.preview = preview
        previewTrip = trip
        mode = .preview
        applyButtons()
        preview.onChange = { [weak self] in self?.refreshPreview() }

        interfaceController.popToRootTemplate(animated: true) { [weak self] _, _ in
            guard let self, self.previewTrip === trip else { return }
            self.mapTemplate.showTripPreviews([trip], textConfiguration: CPTripPreviewTextConfiguration(
                startButtonTitle: "Start", additionalRoutesButtonTitle: "More Routes", overviewButtonTitle: "Overview"
            ))
            self.refreshPreview()
        }
        preview.load()
    }

    /// Longest first; a route's no-go zone stays in the short one.
    static func details(of route: FetchedRoute, labels: [String], distance: String) -> [String] {
        guard let first = labels.first else { return [distance] }
        let all = ([distance] + labels).joined(separator: ", ")
        let short = route.zoneNote?.label ?? distance
        return labels.count > 1 ? [all, "\(distance), \(first)", short] : [all, short]
    }

    static func choiceOrder(count: Int, selected: Int) -> [Int] {
        let all = Array(0..<min(count, 3))
        return all.filter { $0 == selected } + all.filter { $0 != selected }
    }

    private func refreshPreview() {
        guard let preview, let previewTrip, let route = preview.selectedRoute else { return }
        let estimate = CarPlayEstimate(meters: route.distance, seconds: 0, unit: .current, now: Date())
        // Below zero the car shows "--", which is what a time still loading should look like.
        mapTemplate.updateEstimates(CPTravelEstimates(
            distanceRemaining: estimate.display,
            distanceRemainingToDisplay: estimate.display,
            timeRemaining: preview.seconds(for: preview.selectedIndex) ?? -1
        ), for: previewTrip)
        map.showPreview(routes: preview.routes.map(\.polyline), selected: preview.selectedIndex)
    }

    /// Driving off without pressing Start: the map follows the car, and far from the route the card closes.
    private func followPreview(_ location: CLLocation) {
        guard mode == .preview, let preview, location.speed > CarPlayRoutePreview.movingSpeedMPS else { return }
        if CarPlayRoutePreview.hasLeft(preview.routes.map(\.polyline), at: location.coordinate) {
            previewCancel = nil
            previewCancelled()
        } else {
            map.followPreview()
        }
    }

    private func previewCancelled() {
        let (id, goBack) = (phonePreview, previewCancel)
        closePreview()
        if let id { coordinator?.phonePreviewCancelled(id) }
        goBack?()
    }

    private func closePreview() {
        guard let preview else { return }
        preview.cancel()
        self.preview = nil
        previewTrip = nil
        phonePreview = nil
        previewCancel = nil
        mapTemplate.hideTripPreviews()
        map.clearPreview()
        mode = .idle
        applyButtons()
    }

    /// CarPlay's alerts and pan arrows take the song card's place.
    private func updateSongCardRoom() {
        let room = SongCardLayout.Room(
            isFree: mode == .guiding && !isPanning && shownAlert == nil && mapTemplate.currentNavigationAlert == nil,
            hasFollowOnTurn: maneuvers.count > 1
        )
        if map.songCardRoom != room { map.songCardRoom = room }
    }

    // MARK: - Buttons

    private func applyButtons() {
        updateSongCardRoom()
        report.note("buttons, \(mode)")
        mapTemplate.automaticallyHidesNavigationBar = hidesBar
        if isPanning {
            mapTemplate.leadingNavigationBarButtons = []
            mapTemplate.trailingNavigationBarButtons = [CPBarButton(title: "Done") { [weak self] _ in
                self?.mapTemplate.dismissPanningInterface(animated: true)
                self?.map.endLook()
            }]
            return
        }
        switch mode {
        case .idle where isFinding:
            mapTemplate.mapButtons = mapButtons()
            mapTemplate.leadingNavigationBarButtons = [
                CPBarButton(title: "Cancel") { [weak self] _ in self?.coordinator?.startCancelled() },
            ]
            mapTemplate.trailingNavigationBarButtons = [Self.label("Finding the route")]
        case .idle:
            mapTemplate.mapButtons = mapButtons()
            mapTemplate.leadingNavigationBarButtons = [
                CPBarButton(title: "Commutes") { [weak self] _ in self?.onCommutes?() },
            ]
            mapTemplate.trailingNavigationBarButtons = [
                CPBarButton(title: "Places") { [weak self] _ in self?.onPlaces?() },
            ]
        case .preview:
            mapTemplate.mapButtons = []
            mapTemplate.leadingNavigationBarButtons = [
                CPBarButton(title: "Cancel") { [weak self] _ in self?.previewCancelled() },
            ]
            mapTemplate.trailingNavigationBarButtons = []
        case .guiding:
            mapTemplate.mapButtons = mapButtons()
            mapTemplate.leadingNavigationBarButtons = [muteButton()] + limitLabel()
            mapTemplate.trailingNavigationBarButtons = [
                CPBarButton(title: end.title) { [weak self] _ in self?.endTapped() },
            ]
        }
    }

    private var hidesBar: Bool {
        guard !isPanning else { return false }
        switch mode {
        case .idle: return idleBar.hides && !isFinding
        case .preview: return false
        case .guiding: return !end.isArmed && barTask == nil
        }
    }

    private func endTapped() {
        guard let coordinator else { return }
        if end.tap(at: Date(), hasArrived: coordinator.hasArrived) { return coordinator.endTapped() }
        guard end.isArmed else { return }
        applyButtons()
        disarmTask?.cancel()
        disarmTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(EndConfirmation.window))
            guard let self, !Task.isCancelled else { return }
            self.end.disarm()
            self.applyButtons()
        }
    }

    /// Pan leads because a car that shows fewer buttons drops them from the end.
    private func mapButtons() -> [CPMapButton] {
        [
            mapButton("arrow.up.and.down.and.arrow.left.and.right") { $0.mapTemplate.showPanningInterface(animated: true) },
            mapButton("location.fill") { $0.map.recenter() },
            mapButton("plus.magnifyingglass") { $0.map.zoomIn() },
            mapButton("minus.magnifyingglass") { $0.map.zoomOut() },
        ]
    }

    private func mapButton(_ symbol: String, action: @escaping @MainActor (CarPlayScreen) -> Void) -> CPMapButton {
        let button = CPMapButton { [weak self] _ in
            guard let self else { return }
            action(self)
        }
        button.image = UIImage(systemName: symbol)
        return button
    }

    private func muteButton() -> CPBarButton {
        voiceShown = VoiceGuidanceService.shared.enabled
        let symbol = voiceShown ? "speaker.wave.2.fill" : "speaker.slash.fill"
        return CPBarButton(image: UIImage(systemName: symbol) ?? UIImage()) { [weak self] _ in
            VoiceGuidanceService.shared.enabled.toggle()
            self?.applyButtons()
        }
    }

    /// The map itself may carry no overlays, so the limit sits in the bar as text that cannot be tapped.
    private func limitLabel() -> [CPBarButton] {
        guard let speedLimit else { return [] }
        return [Self.label("Limit \(speedLimit)")]
    }

    private static func label(_ text: String) -> CPBarButton {
        let label = CPBarButton(title: text) { _ in }
        label.isEnabled = false
        return label
    }

    @objc nonisolated private func settingsChanged() {
        Task { @MainActor [weak self] in
            guard let self, self.mode == .guiding, !self.isPanning,
                  self.voiceShown != VoiceGuidanceService.shared.enabled else { return }
            self.applyButtons()
        }
    }

    @objc nonisolated private func accentChanged() {
        Task { @MainActor [weak self] in
            guard let self, !self.maneuvers.isEmpty else { return }
            for (spec, item) in self.maneuvers { Self.setSymbol(spec.symbol, on: item) }
            self.navigation?.upcomingManeuvers = self.maneuvers.map(\.item)
        }
    }

    // MARK: - Panning

    private func endPanning() {
        map.stopSlide()
        guard isPanning else { return }
        isPanning = false
        mapTemplate.dismissPanningInterface(animated: false)
        applyButtons()
    }

    private func move(_ direction: CPMapTemplate.PanDirection, by fraction: CGFloat, animated: Bool) {
        let size = map.view.bounds.size
        map.panMap(translation: Self.translation(direction, size: size, fraction: fraction), animated: animated)
    }

    /// Looking up means the map slides down.
    static func translation(_ direction: CPMapTemplate.PanDirection, size: CGSize, fraction: CGFloat) -> CGPoint {
        var move = CGPoint.zero
        if direction.contains(.up) { move.y += size.height * fraction }
        if direction.contains(.down) { move.y -= size.height * fraction }
        if direction.contains(.left) { move.x += size.width * fraction }
        if direction.contains(.right) { move.x -= size.width * fraction }
        return move
    }

    // MARK: - Making CarPlay objects

    static let cardColor = ThemePalette.dark.surfaceSecondary

    /// The map item carries the name: setting `destinationNameVariants` crashes on iOS 27.
    static func trip(to name: String, at coordinate: CLLocationCoordinate2D?, choices: [CPRouteChoice]) -> CPTrip {
        let destination = coordinate.map {
            MKMapItem(location: CLLocation(latitude: $0.latitude, longitude: $0.longitude), address: nil)
        } ?? MKMapItem.forCurrentLocation()
        destination.name = name
        return CPTrip(origin: MKMapItem.forCurrentLocation(), destination: destination, routeChoices: choices)
    }

    /// iOS 27 shows `distanceRemaining` as given and ignores `distanceRemainingToDisplay`. It leaves route details
    /// out of a running drive's card, so the speed follows the distance as part of its unit.
    static func estimates(_ estimate: CarPlayEstimate, speed: CarPlaySpeed? = nil) -> CPTravelEstimates {
        var distance = estimate.display
        if #available(iOS 27.0, *), let speed {
            let unit = UnitLength(symbol: "\(distance.unit.symbol) · \(speed.text)", converter: distance.unit.converter)
            distance = Measurement(value: distance.value, unit: unit)
        }
        return CPTravelEstimates(
            distanceRemaining: distance,
            distanceRemainingToDisplay: estimate.display,
            timeRemaining: estimate.seconds
        )
    }

    static func maneuver(_ spec: CarPlayManeuver) -> CPManeuver {
        let item = CPManeuver()
        item.instructionVariants = spec.instructions
        setSymbol(spec.symbol, on: item)
        item.initialTravelEstimates = estimates(CarPlayEstimate(
            meters: spec.leadMeters, seconds: spec.leadSeconds, unit: .current, now: Date()
        ))
        return item
    }

    /// The turn card is dark day and night; the dashboard and notifications follow the car.
    private static func setSymbol(_ name: String, on item: CPManeuver) {
        item.symbolImage = tinted(name, size: 28, color: SteddiTheme.currentAccentOption.rgb)
        item.dashboardSymbolImage = glyph(name, size: 28)
        item.notificationSymbolImage = glyph(name, size: 28)
    }

    private static func tinted(_ name: String, size: CGFloat, color: RGBColor) -> UIImage? {
        let configuration = UIImage.SymbolConfiguration(pointSize: size, weight: .bold)
        guard let symbol = UIImage(systemName: name, withConfiguration: configuration) else { return nil }
        let tinted = symbol.withTintColor(color.uiColor, renderingMode: .alwaysOriginal)
        return UIGraphicsImageRenderer(size: symbol.size).image { _ in tinted.draw(at: .zero) }
    }

    /// The accent on dark cards, and a darker cut of it that stays readable on light ones.
    static func glyph(_ name: String, size: CGFloat) -> UIImage? {
        let accent = SteddiTheme.currentAccentOption.rgb
        let asset = UIImageAsset()
        for (style, color) in [(UIUserInterfaceStyle.light, readableOnWhite(accent)), (.dark, accent)] {
            guard let drawn = tinted(name, size: size, color: color) else { return nil }
            asset.register(drawn, with: UITraitCollection(userInterfaceStyle: style))
        }
        return asset.image(with: UITraitCollection(userInterfaceStyle: .dark))
    }

    static func readableOnWhite(_ color: RGBColor) -> RGBColor {
        let white = RGBColor(1, 1, 1)
        let cuts = stride(from: 0.0, through: 0.9, by: 0.05).lazy.map { ContrastRatio.darken(color, by: $0) }
        return cuts.first { ContrastRatio.ratio($0, white) >= ContrastRatio.aaLarge } ?? RGBColor(0, 0, 0)
    }
}

// MARK: - CPMapTemplateDelegate

extension CarPlayScreen: CPMapTemplateDelegate {

    func mapTemplateDidShowPanningInterface(_ mapTemplate: CPMapTemplate) {
        isPanning = true
        map.noteLook()
        applyButtons()
    }

    func mapTemplateDidDismissPanningInterface(_ mapTemplate: CPMapTemplate) {
        map.stopSlide()
        guard isPanning else { return }
        isPanning = false
        end.arrowsClosed(at: Date())
        applyButtons()
    }

    func mapTemplate(_ mapTemplate: CPMapTemplate, panWith direction: CPMapTemplate.PanDirection) {
        map.noteLook()
        move(direction, by: 0.2, animated: true)
    }

    func mapTemplate(_ mapTemplate: CPMapTemplate, panBeganWith direction: CPMapTemplate.PanDirection) {
        map.setFreeLook(true)
        map.startSlide(.held(Self.translation(direction, size: map.view.bounds.size, fraction: 0.4)))
    }

    func mapTemplate(_ mapTemplate: CPMapTemplate, panEndedWith direction: CPMapTemplate.PanDirection) {
        map.stopSlide()
        map.setFreeLook(false)
    }

    func mapTemplateDidBeginPanGesture(_ mapTemplate: CPMapTemplate) {
        map.setFreeLook(true)
    }

    // CarPlay reports the distance since its last call, not since the drag began.
    func mapTemplate(
        _ mapTemplate: CPMapTemplate,
        didUpdatePanGestureWithTranslation translation: CGPoint,
        velocity: CGPoint
    ) {
        map.panMap(translation: translation)
    }

    func mapTemplate(_ mapTemplate: CPMapTemplate, didEndPanGestureWithVelocity velocity: CGPoint) {
        map.setFreeLook(false)
        map.flick(velocity: velocity)
    }

    func mapTemplateDidBeginZoomGesture(_ mapTemplate: CPMapTemplate) {
        pinchScale = 1
        map.setFreeLook(true, zooms: true)
    }

    func mapTemplate(
        _ mapTemplate: CPMapTemplate,
        didUpdateZoomGestureWithCenter center: CGPoint,
        scale: CGFloat,
        velocity: CGFloat
    ) {
        guard scale > 0 else { return }
        map.zoomMap(scale: scale / pinchScale, around: center)
        pinchScale = scale
    }

    func mapTemplate(_ mapTemplate: CPMapTemplate, didEndZoomGestureWithVelocity velocity: CGFloat) {
        map.setFreeLook(false)
    }

    func mapTemplate(_ mapTemplate: CPMapTemplate, selectedPreviewFor trip: CPTrip, using routeChoice: CPRouteChoice) {
        guard trip === previewTrip, let index = routeChoice.userInfo as? Int else { return }
        preview?.select(index)
    }

    func mapTemplate(_ mapTemplate: CPMapTemplate, startedTrip trip: CPTrip, using routeChoice: CPRouteChoice) {
        guard trip === previewTrip, let preview else { return }
        if let index = routeChoice.userInfo as? Int { preview.select(index) }
        let start = preview.startPlan
        closePreview()
        if let start { onStartPreviewed?(start.plan, start.context) }
    }

    func mapTemplateDidCancelNavigation(_ mapTemplate: CPMapTemplate) {
        coordinator?.systemCancelled()
    }

    func mapTemplate(
        _ mapTemplate: CPMapTemplate,
        didDismiss navigationAlert: CPNavigationAlert,
        dismissalContext: CPNavigationAlert.DismissalContext
    ) {
        if let shownAlert, shownAlert.item === navigationAlert {
            self.shownAlert = nil
            if dismissalContext == .userDismissed { noteClosed(shownAlert.alert) }
        }
        // CarPlay keeps naming this alert as the current one until this call has returned.
        Task { @MainActor [weak self] in self?.alertLeft() }
    }

    private func alertLeft() {
        guard let next = waitingAlert else { return updateSongCardRoom() }
        waitingAlert = nil
        present(next)
    }

    func mapTemplate(_ mapTemplate: CPMapTemplate, shouldShowNotificationFor maneuver: CPManeuver) -> Bool {
        needsAction(maneuver)
    }

    func mapTemplate(
        _ mapTemplate: CPMapTemplate,
        shouldUpdateNotificationFor maneuver: CPManeuver,
        with travelEstimates: CPTravelEstimates
    ) -> Bool {
        needsAction(maneuver)
    }

    /// Staying on the road is not worth a banner over another app.
    private func needsAction(_ maneuver: CPManeuver) -> Bool {
        maneuvers.first { $0.item === maneuver }?.spec.isCruise != true
    }

    func mapTemplate(_ mapTemplate: CPMapTemplate, shouldShowNotificationFor navigationAlert: CPNavigationAlert) -> Bool {
        true
    }
}

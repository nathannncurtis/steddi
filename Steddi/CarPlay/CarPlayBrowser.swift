import UIKit
import CarPlay
import CoreLocation
import Observation
import SwiftData

/// A commute as one row, read once so the list never touches a model that was deleted since.
struct CarPlayCommuteRow: Equatable {

    enum Tap: Equatable {
        case start(CommuteDirection)
        case ask([Choice])
        /// One of its places was deleted.
        case unavailable
    }

    struct Choice: Equatable {
        let direction: CommuteDirection
        let title: String
        let detail: String?
    }

    let id: UUID
    let name: String
    let detail: String
    let tap: Tap
    /// The way it would start without a question.
    let known: Choice?

    init(commute: Commute, location: CLLocation?, now: Date, unfinished: UnfinishedDrive? = nil) {
        id = commute.id
        name = commute.name
        guard let origin = commute.origin, let destination = commute.destination else {
            detail = "One of its places was removed"
            tap = .unavailable
            known = nil
            return
        }
        switch CommuteDirectionResolver.startDirection(
            commute: commute, currentLocation: location, now: now, unfinished: unfinished
        ) {
        case let direction?:
            let target = commute.targetPlace(for: direction)?.name ?? destination.name
            let start = commute.startPlace(for: direction)?.name ?? origin.name
            let minutes = Self.minutes(commute, direction, now: now)
            detail = ["\(start) \u{2192} \(target)", minutes].compactMap { $0 }.joined(separator: ", ")
            tap = .start(direction)
            known = Choice(direction: direction, title: "To \(target)", detail: minutes)
        case nil:
            detail = "\(origin.name) \u{2194} \(destination.name)"
            tap = .ask([
                Choice(
                    direction: .originToDestination, title: "To \(destination.name)",
                    detail: Self.minutes(commute, .originToDestination, now: now)
                ),
                Choice(
                    direction: .destinationToOrigin, title: "To \(origin.name)",
                    detail: Self.minutes(commute, .destinationToOrigin, now: now)
                ),
            ])
            known = nil
        }
    }

    static func minutes(_ commute: Commute, _ direction: CommuteDirection, now: Date = Date()) -> String? {
        commute.preferredRoute(for: direction).flatMap {
            UsualTime.estimate(for: $0, in: commute.modelContext, now: now)?.text
        }
    }

    static func active(in context: ModelContext, location: CLLocation?, now: Date = Date()) -> [CarPlayCommuteRow] {
        let unfinished = UnfinishedDrive.current(now: now)
        return activeCommutes(in: context).map {
            CarPlayCommuteRow(commute: $0, location: location, now: now, unfinished: unfinished)
        }
    }

    /// What "Start Commute" means here and now.
    static func first(
        in context: ModelContext, location: CLLocation?, now: Date = Date(), log: DepartureLog = DepartureLog(),
        defaults: UserDefaults = .standard
    ) -> CarPlayCommuteRow? {
        let unfinished = UnfinishedDrive.current(in: defaults, now: now)
        return CommutePicker.pick(
            from: activeCommutes(in: context), at: location, now: now, log: log, unfinished: unfinished
        ).map { CarPlayCommuteRow(commute: $0, location: location, now: now, unfinished: unfinished) }
    }

    private static func activeCommutes(in context: ModelContext) -> [Commute] {
        let descriptor = FetchDescriptor<Commute>(
            predicate: #Predicate { $0.isActive },
            sortBy: [SortDescriptor(\.createdAt)]
        )
        return (try? context.fetch(descriptor)) ?? []
    }
}

/// The Commutes and Places lists, and starting a drive from them.
@MainActor
final class CarPlayBrowser: NSObject {

    static let maxLocationAge: TimeInterval = 120

    private let interfaceController: CPInterfaceController
    private let container: ModelContainer
    private let session: DriveSession
    private let savedDataIsClosed: Bool
    private let location: () -> CLLocation?
    private let locationProblem: () -> LocationProblem?
    private let showPreview: (DrivePreview, _ onCancel: (() -> Void)?) -> Void
    private let pending: CarPlayStart
    private weak var pendingList: CPListTemplate?
    private weak var commutesList: CPListTemplate?
    /// The rows were made before the first position, so they may ask for a direction that is known by now.
    private var rowsLackPosition = false
    private weak var failure: CPAlertTemplate?
    private weak var pressedRow: CPListItem?
    /// The row whose drive is being started, and what it said before.
    private weak var startedRow: CPListItem?
    private var startedDetail: String?
    private var stopSpinner: (() -> Void)?

    init(
        interfaceController: CPInterfaceController,
        container: ModelContainer,
        session: DriveSession,
        savedDataIsClosed: Bool,
        location: @escaping () -> CLLocation?,
        locationProblem: @escaping () -> LocationProblem?,
        showPreview: @escaping (DrivePreview, _ onCancel: (() -> Void)?) -> Void
    ) {
        self.interfaceController = interfaceController
        self.container = container
        self.session = session
        self.savedDataIsClosed = savedDataIsClosed
        self.location = location
        self.locationProblem = locationProblem
        self.showPreview = showPreview
        pending = CarPlayStart(session: session)
        super.init()
        interfaceController.delegate = self
        watchFailedStarts()
        watchWaitingStart()
    }

    // MARK: - Lists

    /// The template already in the stack that shows the same thing.
    static func open(_ name: String, in templates: [CPTemplate]) -> CPTemplate? {
        templates.first { $0.userInfo as? String == name }
    }

    /// A list that is already open stays, and no copy of it opens.
    private func reopen(_ name: String) -> Bool {
        guard let open = Self.open(name, in: interfaceController.templates) else { return false }
        if interfaceController.topTemplate !== open {
            interfaceController.pop(to: open, animated: true) { _, _ in }
        }
        return true
    }

    private func push(_ list: CPListTemplate, as name: String) {
        list.userInfo = name
        interfaceController.pushTemplate(list, animated: true) { _, _ in }
    }

    func showCommutes() {
        guard !reopen("commutes") else { return }
        let list = CPListTemplate(title: "Commutes", sections: [])
        let words = Self.emptyWords(in: container.mainContext)
        sayEmpty(list, title: words.title, detail: words.detail)
        commutesList = list
        fillCommutes(list)
        push(list, as: "commutes")
    }

    func positionArrived() {
        guard rowsLackPosition, !pending.isRunning, let commutesList, freshLocation() != nil else { return }
        fillCommutes(commutesList)
    }

    private func fillCommutes(_ list: CPListTemplate) {
        let position = freshLocation()
        rowsLackPosition = position == nil
        let rows = CarPlayCommuteRow.active(in: container.mainContext, location: position)
        let items = rows.prefix(CPListTemplate.maximumItemCount).map { row in
            let item = CPListItem(text: row.name, detailText: row.detail)
            item.setImage(Self.icon("arrow.triangle.swap"))
            item.isEnabled = row.tap != .unavailable
            item.handler = { [weak self, weak list] pressed, completion in
                guard let self else { return completion() }
                self.press(pressed)
                self.tapped(row, from: list, completion: completion)
            }
            return item
        }
        list.updateSections(items.isEmpty ? [] : [CPListSection(items: Array(items))])
    }

    static func emptyWords(in context: ModelContext) -> (title: String, detail: String) {
        Commute.areAllPaused(in: context)
            ? ("Your commute is paused", "Turn it on in Steddi.")
            : ("No commutes", "Commutes you save in Steddi show here")
    }

    func showPlaces() {
        guard !reopen("places") else { return }
        let places = Self.places(in: container.mainContext)
        let list = CPListTemplate(title: "Places", sections: [])
        let items = places.prefix(CPListTemplate.maximumItemCount).map { place in
            let name = place.name
            let coordinate = place.coordinate
            let address = place.address
            let item = CPListItem(text: name, detailText: address)
            item.setImage(Self.icon(place.icon) ?? Self.icon("mappin.circle.fill"))
            item.handler = { [weak self, weak list] pressed, completion in
                guard let self else { return completion() }
                self.press(pressed)
                self.start(
                    .place(name: name, coordinate: coordinate, address: address),
                    name: name, preview: .always, from: list, completion: completion
                )
            }
            return item
        }
        sayEmpty(list, title: "No places", detail: "Places you save in Steddi show here")
        list.updateSections(items.isEmpty ? [] : [CPListSection(items: Array(items))])
        push(list, as: "places")
    }

    /// In the order the driver gave them on the phone.
    static func places(in context: ModelContext) -> [PinnedLocation] {
        (try? context.fetch(FetchDescriptor<PinnedLocation>(
            sortBy: PinnedLocation.listOrder
        ))) ?? []
    }

    private func sayEmpty(_ list: CPListTemplate, title: String, detail: String) {
        list.emptyViewTitleVariants = [savedDataIsClosed ? SavedDataWords.listText : title]
        list.emptyViewSubtitleVariants = [
            savedDataIsClosed ? SavedDataWords.carDetail(isDriving: session.isDriving) : detail,
        ]
    }

    private func askDirection(_ row: CarPlayCommuteRow, choices: [CarPlayCommuteRow.Choice]) {
        let name = "direction-\(row.id)"
        guard !reopen(name) else { return }
        let list = CPListTemplate(title: row.name, sections: [])
        let items = choices.map { choice in
            let item = CPListItem(text: choice.title, detailText: choice.detail)
            item.setImage(Self.icon("arrow.triangle.turn.up.right.diamond.fill"))
            item.handler = { [weak self, weak list] pressed, completion in
                guard let self else { return completion() }
                self.press(pressed)
                self.startCommute(row, choice.direction, from: list, completion: completion)
            }
            return item
        }
        list.updateSections([CPListSection(items: items)])
        push(list, as: name)
    }

    // MARK: - Starting

    /// The dashboard's "Start Commute".
    func startFirstCommute() {
        if let found = CarPlayFoundStart.take(at: freshLocation(), now: Date()) {
            finish(found.outcome, name: found.name, goBack: { [weak self] in self?.showCommutes() })
            return
        }
        guard let row = CarPlayCommuteRow.first(in: container.mainContext, location: freshLocation()) else {
            showCommutes()
            return
        }
        tapped(row, from: nil) {}
    }

    func startCommute(id: UUID, direction: CommuteDirection?) {
        let rows = CarPlayCommuteRow.active(in: container.mainContext, location: freshLocation())
        guard let row = rows.first(where: { $0.id == id }) else {
            showError("That commute is no longer saved.")
            return
        }
        if let direction, row.tap != .unavailable {
            startCommute(row, direction, from: nil) {}
        } else {
            tapped(row, from: nil) {}
        }
    }

    func startPlace(name: String, coordinate: CLLocationCoordinate2D) {
        start(
            .place(name: name, coordinate: coordinate, address: nil),
            name: name, preview: .always, from: nil, completion: {}
        )
    }

    private func tapped(_ row: CarPlayCommuteRow, from list: CPListTemplate?, completion: @escaping () -> Void) {
        switch row.tap {
        case .start(let direction):
            startCommute(row, direction, from: list, completion: completion)
        case .ask(let choices):
            askDirection(row, choices: choices)
            completion()
        case .unavailable:
            showError("\(row.name) is missing one of its places.")
            completion()
        }
    }

    private func startCommute(
        _ row: CarPlayCommuteRow,
        _ direction: CommuteDirection,
        from list: CPListTemplate?,
        completion: @escaping () -> Void
    ) {
        start(
            .commute(id: row.id, direction: direction),
            name: row.name, preview: .whenCommuteAsks, from: list, completion: completion
        )
    }

    /// `completion` stops the row's spinner, so it waits for the route.
    private func start(
        _ request: DriveStartRequest,
        name: String,
        preview: DrivePreviewPolicy,
        from list: CPListTemplate?,
        completion: @escaping () -> Void
    ) {
        if session.waitingStart?.isReady == true, pending.isRunning, list != nil,
           let startedRow, startedRow === pressedRow {
            session.showWaitingRoute()
            return completion()
        }
        let cancel = CPBarButton(title: "Cancel") { [weak self] _ in self?.pending.cancel() }
        // Without a list there is nowhere to show what the drive waits for.
        pending.begin(
            request, preview: preview, waits: list != nil,
            stopped: { [weak self, weak list] in
                list?.trailingNavigationBarButtons = []
                guard let self else { return completion() }
                self.startedRow?.setDetailText(self.startedDetail)
                self.startedRow = nil
                self.endSpinner()
            },
            finished: { [weak self, goBack = list.flatMap { self.wayBack(to: $0) }] outcome in
                self?.finish(outcome, name: name, goBack: goBack)
            }
        )
        // The start before this one has put its own row back by now.
        stopSpinner = completion
        startedRow = list == nil ? nil : pressedRow
        startedDetail = startedRow?.detailText
        pendingList = list
        list?.trailingNavigationBarButtons = [cancel]
    }

    /// Opens the list again after the route card took its place.
    private func wayBack(to list: CPListTemplate) -> (() -> Void)? {
        if list.userInfo as? String == "places" { return { [weak self] in self?.showPlaces() } }
        return { [weak self] in self?.showCommutes() }
    }

    private func finish(_ outcome: DriveStartOutcome, name: String, goBack: (() -> Void)?) {
        switch outcome {
        case .started, .busy:
            break
        case .needsPreview(let drivePreview):
            showPreview(drivePreview, goBack)
        case .needsDirection:
            showError("Pick a direction for \(name).")
        case .failed(let failure):
            session.dismissFailedStart()
            showError(Self.messages(for: failure, name: name, access: locationProblem()))
        }
    }

    private func endSpinner() {
        stopSpinner?()
        stopSpinner = nil
    }

    private func press(_ row: any CPSelectableListItem) {
        pressedRow = row as? CPListItem
    }

    /// The pressed row says what its drive waits for, and can be pressed again once the route is ready.
    private func watchWaitingStart() {
        let waiting = withObservationTracking {
            session.waitingStart
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.watchWaitingStart() }
        }
        guard pending.isRunning else { return }
        if waiting != nil { endSpinner() }
        startedRow?.setDetailText(waiting?.message ?? startedDetail)
    }

    /// Siri and notifications start a drive without this list, so their failures are shown as they happen.
    private func watchFailedStarts() {
        let failed = withObservationTracking {
            session.failedStart
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.watchFailedStarts() }
        }
        // Closed on the phone, so it closes here too.
        if failed == nil, let failure, interfaceController.presentedTemplate === failure {
            interfaceController.dismissTemplate(animated: true) { _, _ in }
        }
        guard let failed, failed.isUnattended, failed.request != nil || session.isDriving else { return }
        failure = showError(Self.messages(for: failed.failure, name: nil, access: locationProblem()))
    }

    /// Longest first; the car shows the longest that fits.
    static func messages(for failure: DriveStartFailure, name: String?, access: LocationProblem?) -> [String] {
        switch failure {
        case .noLocation:
            let problem = access ?? .waiting
            return [problem.message, problem.shortMessage]
        case .noRoute(_, .nothingFound, let place): return [failure.message, "No road to \(place)."]
        case .noRoute(_, _, let place): return [failure.message, "No route to \(place). Try again later."]
        case .paused: return [failure.message, "Your commute is paused"]
        case .underway: return [failure.message]
        case .notFound: return [name.map { "\($0) is no longer saved." } ?? failure.message]
        }
    }

    private func showError(_ message: String) { showError([message]) }

    @discardableResult
    private func showError(_ variants: [String]) -> CPAlertTemplate? {
        guard interfaceController.presentedTemplate == nil else { return nil }
        let done = CPAlertAction(title: "OK", style: .default) { [weak self] _ in
            self?.session.dismissFailedStart()
            self?.interfaceController.dismissTemplate(animated: true) { _, _ in }
        }
        let alert = CPAlertTemplate(titleVariants: variants, actions: [done])
        interfaceController.presentTemplate(alert, animated: true) { _, _ in }
        return alert
    }

    /// An old position could pick the wrong direction.
    private func freshLocation() -> CLLocation? {
        Self.recent(location(), now: Date())
    }

    static func recent(_ location: CLLocation?, now: Date) -> CLLocation? {
        location.flatMap { now.timeIntervalSince($0.timestamp) <= maxLocationAge ? $0 : nil }
    }

    private static func icon(_ name: String) -> UIImage? {
        CarPlayScreen.glyph(name, size: 24)
    }
}

extension CarPlayBrowser: CPInterfaceControllerDelegate {

    /// Going back from the list calls off the start that was pressed in it.
    func templateDidDisappear(_ aTemplate: CPTemplate, animated: Bool) {
        guard pending.isRunning, aTemplate === pendingList,
              !interfaceController.templates.contains(where: { $0 === aTemplate }) else { return }
        pending.cancel()
    }
}

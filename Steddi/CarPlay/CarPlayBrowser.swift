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

    init(commute: Commute, location: CLLocation?, now: Date) {
        id = commute.id
        name = commute.name
        guard let origin = commute.origin, let destination = commute.destination else {
            detail = "One of its places was removed"
            tap = .unavailable
            return
        }
        switch CommuteDirectionResolver.resolve(commute: commute, currentLocation: location, now: now) {
        case .confident(let direction, let target):
            let start = commute.startPlace(for: direction)?.name ?? origin.name
            detail = [
                "\(start) \u{2192} \(target)", Self.minutes(commute, direction),
            ].compactMap { $0 }.joined(separator: ", ")
            tap = .start(direction)
        case .ambiguous:
            detail = "\(origin.name) \u{2194} \(destination.name)"
            tap = .ask([
                Choice(
                    direction: .originToDestination, title: "To \(destination.name)",
                    detail: Self.minutes(commute, .originToDestination)
                ),
                Choice(
                    direction: .destinationToOrigin, title: "To \(origin.name)",
                    detail: Self.minutes(commute, .destinationToOrigin)
                ),
            ])
        }
    }

    private static func minutes(_ commute: Commute, _ direction: CommuteDirection) -> String? {
        commute.preferredRoute(for: direction)?.typicalDurationSeconds.map {
            "about " + NavigationAttributes.ContentState.duration(minutes: NavigationAttributes.ContentState.minutes(seconds: $0))
        }
    }

    static func active(in context: ModelContext, location: CLLocation?, now: Date = Date()) -> [CarPlayCommuteRow] {
        let descriptor = FetchDescriptor<Commute>(
            predicate: #Predicate { $0.isActive },
            sortBy: [SortDescriptor(\.createdAt)]
        )
        let commutes = (try? context.fetch(descriptor)) ?? []
        return commutes.map { CarPlayCommuteRow(commute: $0, location: location, now: now) }
    }
}

/// The Commutes and Places lists, and starting a drive from them.
@MainActor
final class CarPlayBrowser: NSObject {

    static let maxLocationAge: TimeInterval = 120

    private let interfaceController: CPInterfaceController
    private let container: ModelContainer
    private let session: DriveSession
    private let location: () -> CLLocation?
    private let locationProblem: () -> LocationProblem?
    private let showPreview: (DrivePreview) -> Void
    private let pending: CarPlayStart
    private weak var pendingList: CPListTemplate?

    init(
        interfaceController: CPInterfaceController,
        container: ModelContainer,
        session: DriveSession,
        location: @escaping () -> CLLocation?,
        locationProblem: @escaping () -> LocationProblem?,
        showPreview: @escaping (DrivePreview) -> Void
    ) {
        self.interfaceController = interfaceController
        self.container = container
        self.session = session
        self.location = location
        self.locationProblem = locationProblem
        self.showPreview = showPreview
        pending = CarPlayStart(session: session)
        super.init()
        interfaceController.delegate = self
        watchFailedStarts()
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
        let rows = CarPlayCommuteRow.active(in: container.mainContext, location: freshLocation())
        let list = CPListTemplate(title: "Commutes", sections: [])
        let items = rows.prefix(CPListTemplate.maximumItemCount).map { row in
            let item = CPListItem(text: row.name, detailText: row.detail)
            item.setImage(Self.icon("arrow.triangle.swap"))
            item.isEnabled = row.tap != .unavailable
            item.handler = { [weak self, weak list] _, completion in
                guard let self else { return completion() }
                self.tapped(row, from: list, completion: completion)
            }
            return item
        }
        list.emptyViewTitleVariants = ["No commutes"]
        list.emptyViewSubtitleVariants = ["Commutes you save in Steddi show here"]
        list.updateSections(items.isEmpty ? [] : [CPListSection(items: Array(items))])
        push(list, as: "commutes")
    }

    func showPlaces() {
        guard !reopen("places") else { return }
        let descriptor = FetchDescriptor<PinnedLocation>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        let places = (try? container.mainContext.fetch(descriptor)) ?? []
        let list = CPListTemplate(title: "Places", sections: [])
        let items = places.prefix(CPListTemplate.maximumItemCount).map { place in
            let name = place.name
            let coordinate = place.coordinate
            let address = place.address
            let item = CPListItem(text: name, detailText: address)
            item.setImage(Self.icon("mappin.circle.fill"))
            item.handler = { [weak self, weak list] _, completion in
                guard let self else { return completion() }
                self.start(
                    .place(name: name, coordinate: coordinate, address: address),
                    name: name, preview: .always, from: list, completion: completion
                )
            }
            return item
        }
        list.emptyViewTitleVariants = ["No places"]
        list.emptyViewSubtitleVariants = ["Places you save in Steddi show here"]
        list.updateSections(items.isEmpty ? [] : [CPListSection(items: Array(items))])
        push(list, as: "places")
    }

    private func askDirection(_ row: CarPlayCommuteRow, choices: [CarPlayCommuteRow.Choice]) {
        let name = "direction-\(row.id)"
        guard !reopen(name) else { return }
        let list = CPListTemplate(title: row.name, sections: [])
        let items = choices.map { choice in
            let item = CPListItem(text: choice.title, detailText: choice.detail)
            item.setImage(Self.icon("arrow.triangle.turn.up.right.diamond.fill"))
            item.handler = { [weak self, weak list] _, completion in
                guard let self else { return completion() }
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
        guard let row = CarPlayCommuteRow.active(in: container.mainContext, location: freshLocation()).first else {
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
        let cancel = CPBarButton(title: "Cancel") { [weak self] _ in self?.pending.cancel() }
        pending.begin(
            request, preview: preview,
            stopped: { [weak list] in
                list?.trailingNavigationBarButtons = []
                completion()
            },
            finished: { [weak self] outcome in self?.finish(outcome, name: name) }
        )
        pendingList = list
        list?.trailingNavigationBarButtons = [cancel]
    }

    private func finish(_ outcome: DriveStartOutcome, name: String) {
        switch outcome {
        case .started, .busy:
            break
        case .needsPreview(let drivePreview):
            showPreview(drivePreview)
        case .needsDirection:
            showError("Pick a direction for \(name).")
        case .failed(let failure):
            session.dismissFailedStart()
            showError(Self.messages(for: failure, name: name, access: locationProblem()))
        }
    }

    /// Siri and notifications start a drive without this list, so their failures are shown as they happen.
    private func watchFailedStarts() {
        let failed = withObservationTracking {
            session.failedStart
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.watchFailedStarts() }
        }
        guard let failed, failed.isUnattended, failed.request != nil else { return }
        showError(Self.messages(for: failed.failure, name: nil, access: locationProblem()))
    }

    /// Longest first; the car shows the longest that fits.
    static func messages(for failure: DriveStartFailure, name: String?, access: LocationProblem?) -> [String] {
        switch failure {
        case .noLocation:
            let problem = access ?? .waiting
            return [problem.message, problem.shortMessage]
        case .noRoute: return [failure.message]
        case .notFound: return [name.map { "\($0) is no longer saved." } ?? failure.message]
        }
    }

    private func showError(_ message: String) { showError([message]) }

    private func showError(_ variants: [String]) {
        guard interfaceController.presentedTemplate == nil else { return }
        let done = CPAlertAction(title: "OK", style: .default) { [weak self] _ in
            self?.session.dismissFailedStart()
            self?.interfaceController.dismissTemplate(animated: true) { _, _ in }
        }
        interfaceController.presentTemplate(
            CPAlertTemplate(titleVariants: variants, actions: [done]), animated: true
        ) { _, _ in }
    }

    /// An old position could pick the wrong direction.
    private func freshLocation() -> CLLocation? {
        Self.recent(location(), now: Date())
    }

    static func recent(_ location: CLLocation?, now: Date) -> CLLocation? {
        location.flatMap { now.timeIntervalSince($0.timestamp) <= maxLocationAge ? $0 : nil }
    }

    private static func icon(_ name: String) -> UIImage? {
        UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: 24, weight: .medium))?
            .withTintColor(SteddiTheme.accentUIColor, renderingMode: .alwaysOriginal)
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

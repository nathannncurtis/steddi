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

    static func minutes(_ commute: Commute, _ direction: CommuteDirection, now: Date = Date()) -> String? {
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
final class CarPlayBrowser {

    static let maxLocationAge: TimeInterval = 120

    private let interfaceController: CPInterfaceController
    private let container: ModelContainer
    private let session: DriveSession
    private let location: () -> CLLocation?
    private let locationProblem: () -> LocationProblem?
    private let showPreview: (DrivePreview) -> Void
    private var startID: UUID?
    private weak var startedRow: CPListItem?
    private var stopSpinner: (() -> Void)?
    private weak var pressedRow: CPListItem?
    private var pressedDetail: String?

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
        watchFailedStarts()
        watchWaitingStart()
    }

    // MARK: - Lists

    func showCommutes() {
        let rows = CarPlayCommuteRow.active(in: container.mainContext, location: freshLocation())
        let list = CPListTemplate(title: "Commutes", sections: [])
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
        list.emptyViewTitleVariants = ["No commutes"]
        list.emptyViewSubtitleVariants = ["Commutes you save in Steddi show here"]
        list.updateSections(items.isEmpty ? [] : [CPListSection(items: Array(items))])
        interfaceController.pushTemplate(list, animated: true) { _, _ in }
    }

    func showPlaces() {
        let descriptor = FetchDescriptor<PinnedLocation>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        let places = (try? container.mainContext.fetch(descriptor)) ?? []
        let list = CPListTemplate(title: "Places", sections: [])
        let items = places.prefix(CPListTemplate.maximumItemCount).map { place in
            let name = place.name
            let coordinate = place.coordinate
            let address = place.address
            let item = CPListItem(text: name, detailText: address)
            item.setImage(Self.icon("mappin.circle.fill"))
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
        list.emptyViewTitleVariants = ["No places"]
        list.emptyViewSubtitleVariants = ["Places you save in Steddi show here"]
        list.updateSections(items.isEmpty ? [] : [CPListSection(items: Array(items))])
        interfaceController.pushTemplate(list, animated: true) { _, _ in }
    }

    private func askDirection(_ row: CarPlayCommuteRow, choices: [CarPlayCommuteRow.Choice]) {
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
        interfaceController.pushTemplate(list, animated: true) { _, _ in }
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
        if let waiting = session.waitingStart {
            if waiting.isReady, list != nil, let startedRow, startedRow === pressedRow {
                session.showWaitingRoute()
                return completion()
            }
            session.cancelStart()
        } else if startID != nil {
            return completion()
        }
        let id = UUID()
        startID = id
        startedRow = list == nil ? nil : pressedRow
        stopSpinner = completion
        list?.trailingNavigationBarButtons = [CPBarButton(title: "Cancel") { [weak self] _ in
            self?.session.cancelStart()
        }]
        Task { @MainActor [weak self, weak list] in
            guard let self else { return completion() }
            // Without a list there is nowhere to show what the drive waits for.
            let outcome = await self.session.start(request, preview: preview, waits: list != nil)
            guard self.startID == id else { return }
            self.startID = nil
            self.startedRow?.setDetailText(self.pressedDetail)
            self.startedRow = nil
            self.endSpinner()
            list?.trailingNavigationBarButtons = []

            switch outcome {
            case .started:
                break
            case .needsPreview(let drivePreview):
                // The driver went back while the routes were loading.
                if let list, !self.interfaceController.templates.contains(where: { $0 === list }) { return }
                self.showPreview(drivePreview)
            case .busy:
                break
            case .needsDirection:
                self.showError("Pick a direction for \(name).")
            case .failed(let failure):
                self.session.dismissFailedStart()
                self.showError(Self.messages(for: failure, name: name, access: self.locationProblem()))
            }
        }
    }

    private func endSpinner() {
        stopSpinner?()
        stopSpinner = nil
    }

    private func press(_ row: any CPSelectableListItem) {
        guard row !== pressedRow else { return }
        if let pressedRow { pressedRow.setDetailText(pressedDetail) }
        pressedRow = row as? CPListItem
        pressedDetail = pressedRow?.detailText
    }

    /// The pressed row says what its drive waits for, and can be pressed again once the route is ready.
    private func watchWaitingStart() {
        let waiting = withObservationTracking {
            session.waitingStart
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.watchWaitingStart() }
        }
        guard startID != nil else { return }
        if waiting != nil { endSpinner() }
        startedRow?.setDetailText(waiting?.message ?? pressedDetail)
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

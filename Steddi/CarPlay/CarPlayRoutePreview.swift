import Foundation
import CoreLocation
import Observation

/// The routes offered before a drive starts. The minutes are the live-traffic ones, which arrive
/// after the preview is already on screen.
@Observable
@MainActor
final class CarPlayRoutePreview {

    enum Minutes: Equatable {
        case loading
        case live(TimeInterval)
        case unavailable
    }

    typealias ETAFetch = @MainActor (CLLocationCoordinate2D, CLLocationCoordinate2D) async throws -> TimeInterval

    let preview: DrivePreview
    private(set) var selectedIndex = 0
    private(set) var minutes: Minutes = .loading
    @ObservationIgnored private(set) var loadTask: Task<Void, Never>?

    @ObservationIgnored var onChange: (() -> Void)?

    @ObservationIgnored private let fetchETA: ETAFetch

    init(
        preview: DrivePreview,
        fetchETA: @escaping ETAFetch = { try await DirectionsService().fetchDirectETA(from: $0, to: $1) }
    ) {
        self.preview = preview
        self.fetchETA = fetchETA
    }

    var routes: [FetchedRoute] { preview.routes }
    var selectedRoute: FetchedRoute? { routes.indices.contains(selectedIndex) ? routes[selectedIndex] : nil }

    func load() {
        guard loadTask == nil else { return }
        guard let line = routes.first?.polyline, let origin = line.first, let end = line.last else {
            minutes = .unavailable
            return
        }
        let destination = preview.context.destination ?? end
        let fetchETA = self.fetchETA
        loadTask = Task { @MainActor [weak self] in
            let seconds = try? await fetchETA(origin, destination)
            guard let self, !Task.isCancelled else { return }
            if let seconds, seconds > 0 {
                self.minutes = .live(seconds)
            } else {
                self.minutes = .unavailable
            }
            self.onChange?()
        }
    }

    func cancel() {
        loadTask?.cancel()
        onChange = nil
    }

    func select(_ index: Int) {
        guard routes.indices.contains(index), index != selectedIndex else { return }
        selectedIndex = index
        onChange?()
    }

    /// Nil while the live time is still loading. The live time is for the first route; the others
    /// keep their planned difference from it. Without a live time the planned one is shown.
    func seconds(for index: Int) -> TimeInterval? {
        guard let first = routes.first, routes.indices.contains(index) else { return nil }
        let planned = routes[index].expectedTravelTime
        switch minutes {
        case .loading: return nil
        case .live(let live): return max(60, live + planned - first.expectedTravelTime)
        case .unavailable: return planned
        }
    }

    /// The distance, and what the driver's zones and settings have to do with the route. Longest first.
    func details(for index: Int, unit: MeasurementUnit) -> [String] {
        guard routes.indices.contains(index) else { return [] }
        let distance = unit.formatNavDistance(meters: routes[index].distance)
        let labels = preview.labels(for: index)
        guard let first = labels.first else { return [distance] }
        let variants = [([distance] + labels).joined(separator: ", "), "\(distance), \(first)", distance]
        return labels.count > 1 ? variants : Array(variants.dropFirst())
    }

    var startPlan: (plan: RoutePlan, context: DriveContext)? {
        guard let selectedRoute else { return nil }
        var context = preview.context
        context.preferences = preview.preferences
        return (selectedRoute.adhocPlan, context)
    }
}

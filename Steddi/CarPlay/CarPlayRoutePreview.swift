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

    /// Nil while the live time is still loading. The live time is for the quickest route, which is not
    /// the first one when that goes around a zone; the others keep their planned difference from it.
    /// Without a live time the planned one is shown.
    func seconds(for index: Int) -> TimeInterval? {
        guard let quickest = routes.map(\.expectedTravelTime).min(), routes.indices.contains(index) else { return nil }
        let planned = routes[index].expectedTravelTime
        switch minutes {
        case .loading: return nil
        case .live(let live): return max(60, live + planned - quickest)
        case .unavailable: return planned
        }
    }

    static let movingSpeedMPS = 4.47
    static let leftMeters = 805.0

    static func hasLeft(_ routes: [[CLLocationCoordinate2D]], at place: CLLocationCoordinate2D) -> Bool {
        routes.allSatisfy { RouteGeometry.distance(from: place, toPolyline: $0) > leftMeters }
    }

    /// How a route compares with the quickest one. The live minutes come too late for this text.
    static func detail(_ index: Int, seconds: [TimeInterval], distance: String) -> String {
        guard seconds.count > 1, seconds.allSatisfy({ $0 > 0 }), let quickest = seconds.min() else { return distance }
        if index == seconds.firstIndex(of: quickest) { return "Fastest, \(distance)" }
        let minutes = Int((seconds[index] - quickest) / 60)
        return minutes < 1
            ? "Same time, \(distance)"
            : "\(NavigationAttributes.ContentState.duration(minutes: minutes)) slower, \(distance)"
    }

    var startPlan: (plan: RoutePlan, context: DriveContext)? {
        guard let selectedRoute else { return nil }
        var context = preview.context
        context.preferences = preview.preferences
        return (selectedRoute.plan(isPicked: selectedIndex > 0), context)
    }
}

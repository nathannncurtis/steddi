import Foundation
import SwiftData

/// A one-off journey of ordered stops, driven leg by leg.
@Model
final class Trip {
    var id: UUID
    var name: String
    var createdAt: Date

    @Relationship(deleteRule: .cascade, inverse: \TripStop.trip)
    var stops: [TripStop]?

    /// `originalName` and the default keep trips saved by versions that stored `flowMode` loading unchanged.
    @Attribute(originalName: "flowMode") var flowModeRaw: String = TripFlowMode.continuous.rawValue

    var flowMode: TripFlowMode {
        get { TripFlowMode(rawValue: flowModeRaw) ?? .continuous }
        set { flowModeRaw = newValue.rawValue }
    }

    // Per-trip route preferences (nil = use global Settings defaults)
    var avoidsTolls: Bool?
    var avoidsHighways: Bool?
    var thresholdPercentage: Double?   // Reroute sensitivity for all legs
    var hardMinuteFloor: Int?          // Hard minute floor for long drives

    var isArchived: Bool
    var completedAt: Date?             // Set when the final stop is reached
    /// Timestamp of the last leg navigation — drives the resume banner.
    var lastNavigatedAt: Date?

    /// Held by id so that reordering stops mid-trip keeps the position. nil = not started.
    var currentStopId: UUID?
    /// Nil on trips from versions that went by position alone and may have passed a stop without checking it.
    var goesByChecks: Bool?
    /// When the offer to resume was closed.
    var resumeDismissedAt: Date?
    var changedAt: Date?

    init(name: String, flowMode: TripFlowMode = .continuous) {
        self.id = UUID()
        self.name = name
        self.createdAt = Date()
        self.flowModeRaw = flowMode.rawValue
        self.isArchived = false
        self.goesByChecks = true
    }

    // MARK: - Ordered Stops

    /// All stops sorted by order.
    var orderedStops: [TripStop] {
        (stops ?? []).sorted { $0.order < $1.order }
    }

    /// Pure state-machine view of this trip's position.
    var progression: TripProgression {
        let ordered = orderedStops
        return TripProgression(
            stopIds: ordered.map(\.id),
            visited: isInProgress ? Set(ordered.filter { $0.arrivalTime != nil }.map(\.id)) : [],
            currentStopId: currentStopId
        )
    }

    /// Clamped, because a stop can be deleted without going through `removeStop`.
    var currentStopIndex: Int {
        let ordered = orderedStops
        guard !ordered.isEmpty else { return 0 }
        let resolved = progression.currentIndex
        return min(max(0, resolved), ordered.count - 1)
    }

    /// Found by id; if that stop is gone, the clamped position is used.
    var currentStop: TripStop? {
        let ordered = orderedStops
        guard !ordered.isEmpty else { return nil }
        if let currentStopId, let match = ordered.first(where: { $0.id == currentStopId }) {
            return match
        }
        guard currentStopId != nil else { return nil }
        // currentStopId set but orphaned by external mutation: resolve to the
        // clamped current index so navigation never points past the end.
        return ordered[currentStopIndex]
    }

    /// Stops still to come after the current one.
    var remainingStops: [TripStop] {
        let ids = Set(progression.remainingStopIds)
        return orderedStops.filter { ids.contains($0.id) }
    }

    /// The stop a start or a resume would drive to.
    var nextStop: TripStop? { currentStop ?? orderedStops.first }

    /// 1 on the way to the first stop, and one more for every stop visited.
    var legNumber: Int { min(progression.visited.count + 1, max(1, orderedStops.count)) }

    /// Last driven, changed or made.
    var lastUsedAt: Date { [lastNavigatedAt, changedAt, createdAt].compactMap { $0 }.max() ?? createdAt }

    /// Whether navigation has begun and the trip hasn't been completed.
    var isInProgress: Bool {
        currentStopId != nil && completedAt == nil
    }

    // MARK: - Lifecycle

    /// Begin (or restart) the trip from its first stop, without the checks of the last time.
    func start() {
        for stop in orderedStops { stop.arrivalTime = nil }
        goesByChecks = true
        currentStopId = orderedStops.first?.id
        completedAt = nil
        isArchived = false
        lastNavigatedAt = Date()
    }

    /// The position moves at once, so a relaunch after arrival resumes on the right leg.
    @discardableResult
    func advanceAfterArrival(now: Date = Date()) -> TripProgression.AdvanceResult {
        checkPassedStops()
        if let currentStop, currentStop.arrivalTime == nil { currentStop.arrivalTime = now }
        var progression = progression
        let result = progression.advance()
        settle(progression, now: now)
        lastNavigatedAt = now
        return result
    }

    /// Deleting the next stop moves on to the one after it; with none left the trip is done.
    func removeStop(_ stop: TripStop) {
        checkPassedStops()
        var progression = progression
        progression.removeStop(id: stop.id)
        stops?.removeAll { $0.id == stop.id }
        if isInProgress { settle(progression, now: Date()) }
        renumberStops()
        changedAt = Date()
    }

    /// While a stop is being driven to, it stays the target whatever the order.
    func reorderStops(_ newOrder: [TripStop], isDriving: Bool) {
        checkPassedStops()
        var progression = progression
        progression.reorder(to: newOrder.map(\.id), isDriving: isDriving)
        for (index, stop) in newOrder.enumerated() { stop.order = index }
        currentStopId = progression.currentStopId
        renumberStops()
        changedAt = Date()
    }

    private func settle(_ progression: TripProgression, now: Date) {
        currentStopId = progression.currentStopId
        if progression.currentStopId == nil {
            completedAt = now
            isArchived = true
        }
    }

    /// Once, for a trip already under way: everything before its place counts as visited.
    func checkPassedStops() {
        guard goesByChecks == nil else { return }
        goesByChecks = true
        guard isInProgress else { return }
        for stop in orderedStops.prefix(currentStopIndex) where stop.arrivalTime == nil {
            stop.arrivalTime = lastNavigatedAt ?? Date()
        }
    }

    /// Abandon progress: back to not-started so the next tap starts at stop 0.
    func resetProgress() {
        currentStopId = nil
        completedAt = nil
        isArchived = false
        lastNavigatedAt = nil
        for stop in orderedStops { stop.arrivalTime = nil }
    }

    /// Resuming is offered for a week, and not again after it was closed until the trip is driven.
    static let resumeOfferDays = 7.0

    func offersResume(now: Date = Date()) -> Bool {
        guard isInProgress, !isArchived, let lastNavigatedAt,
              now.timeIntervalSince(lastNavigatedAt) <= Self.resumeOfferDays * 86_400 else { return false }
        return resumeDismissedAt.map { $0 < lastNavigatedAt } ?? true
    }

    /// Keep order values contiguous after a removal.
    private func renumberStops() {
        for (index, stop) in orderedStops.enumerated() {
            stop.order = index
            if stop.needsName == true { stop.name = TripStop.placeholder(at: index) }
        }
    }
}

/// Navigation behavior between trip legs.
enum TripFlowMode: String, Codable {
    case continuous  // Auto-start next leg on arrival at a stop
    case manual      // Show a next-leg prompt; user confirms to continue
}

// MARK: - Route Preferences

extension Trip {
    /// Stop settings beat trip settings, which beat Settings.
    func routePreferences(for stop: TripStop?) -> RoutePreferences {
        let globalTolls = UserDefaults.standard.bool(forKey: "steddi.defaultAvoidsTolls")
        let globalHighways = UserDefaults.standard.bool(forKey: "steddi.defaultAvoidsHighways")
        return RoutePreferences(
            avoidsTolls: stop?.avoidsTolls ?? avoidsTolls ?? globalTolls,
            avoidsHighways: stop?.avoidsHighways ?? avoidsHighways ?? globalHighways
        )
    }
}

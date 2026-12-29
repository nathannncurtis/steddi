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

    init(name: String, flowMode: TripFlowMode = .continuous) {
        self.id = UUID()
        self.name = name
        self.createdAt = Date()
        self.flowModeRaw = flowMode.rawValue
        self.isArchived = false
    }

    // MARK: - Ordered Stops

    /// All stops sorted by order.
    var orderedStops: [TripStop] {
        (stops ?? []).sorted { $0.order < $1.order }
    }

    /// Pure state-machine view of this trip's position.
    var progression: TripProgression {
        TripProgression(stopIds: orderedStops.map(\.id), currentStopId: currentStopId)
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

    /// Stops after the current one (for ETA summing and leg counts).
    var remainingStops: [TripStop] {
        let ordered = orderedStops
        guard currentStopIndex < ordered.count else { return [] }
        return Array(ordered.dropFirst(currentStopIndex + 1))
    }

    /// Whether navigation has begun and the trip hasn't been completed.
    var isInProgress: Bool {
        currentStopId != nil && completedAt == nil
    }

    // MARK: - Lifecycle

    /// Begin (or restart) the trip from its first stop.
    func start() {
        currentStopId = orderedStops.first?.id
        completedAt = nil
        isArchived = false
        lastNavigatedAt = Date()
    }

    /// The position moves at once, so a relaunch after arrival resumes on the right leg.
    @discardableResult
    func advanceAfterArrival() -> TripProgression.AdvanceResult {
        var progression = progression
        let result = progression.advance()
        switch result {
        case .nextLeg(let nextId):
            currentStopId = nextId
        case .completed:
            currentStopId = nil
            completedAt = Date()
            isArchived = true
        }
        lastNavigatedAt = Date()
        return result
    }

    /// Deleting the current stop resumes from the one before it.
    func removeStop(_ stop: TripStop) {
        var progression = progression
        progression.removeStop(id: stop.id)
        currentStopId = progression.currentStopId

        stops?.removeAll { $0.id == stop.id }
        renumberStops()
    }

    /// Apply a new stop ordering (drag reorder). The current stop keeps its
    /// identity — only the ordinals shift.
    func reorderStops(_ newOrder: [TripStop]) {
        for (index, stop) in newOrder.enumerated() {
            stop.order = index
        }
    }

    /// Abandon progress: back to not-started so the next tap starts at stop 0.
    func resetProgress() {
        currentStopId = nil
        completedAt = nil
        isArchived = false
        for stop in orderedStops { stop.arrivalTime = nil }
    }

    /// Keep order values contiguous after a removal.
    private func renumberStops() {
        for (index, stop) in orderedStops.enumerated() {
            stop.order = index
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

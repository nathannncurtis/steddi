import Foundation

/// Where a trip stands, worked out from stop ids alone. The next stop is the first one in the list that
/// was not visited, so moving or deleting stops can neither send the driver back nor drop one.
struct TripProgression: Equatable {
    /// Stop ids in trip order.
    private(set) var stopIds: [UUID]
    private(set) var visited: Set<UUID>
    /// The stop being driven to, or the next one. Nil when the trip is not started or is done.
    private(set) var currentStopId: UUID?

    init(stopIds: [UUID], visited: Set<UUID> = [], currentStopId: UUID?) {
        self.stopIds = stopIds
        self.visited = visited
        self.currentStopId = currentStopId
    }

    enum AdvanceResult: Equatable {
        case nextLeg(UUID)
        case completed
    }

    var firstUnvisited: UUID? { stopIds.first { !visited.contains($0) } }

    /// An id that is no longer in the list resolves to the first stop not visited.
    var currentIndex: Int {
        currentStopId.flatMap { stopIds.firstIndex(of: $0) }
            ?? firstUnvisited.flatMap { stopIds.firstIndex(of: $0) }
            ?? 0
    }

    /// Stops still to come after the current one.
    var remainingStopIds: [UUID] {
        guard stopIds.indices.contains(currentIndex) else { return [] }
        let current = stopIds[currentIndex]
        return stopIds.filter { $0 != current && !visited.contains($0) }
    }

    /// The current stop was reached.
    mutating func advance() -> AdvanceResult {
        if stopIds.indices.contains(currentIndex) { visited.insert(stopIds[currentIndex]) }
        currentStopId = firstUnvisited
        return currentStopId.map { .nextLeg($0) } ?? .completed
    }

    mutating func removeStop(id: UUID) {
        stopIds.removeAll { $0 == id }
        if currentStopId == id { currentStopId = firstUnvisited }
    }

    /// The stop being driven to stays the target; a trip that waits goes to the first one not visited.
    mutating func reorder(to newOrder: [UUID], isDriving: Bool) {
        stopIds = newOrder
        if !isDriving, currentStopId != nil { currentStopId = firstUnvisited }
    }
}

// MARK: - Trip-Aware ETA

extension TripProgression {
    /// One leg's inputs for trip-level ETA summation.
    struct LegEstimate: Equatable {
        /// Duration from a saved Route, when the leg has one.
        var savedDurationSeconds: TimeInterval?
        /// Straight-line meters between the leg's endpoints — the fallback
        /// input when no saved duration exists.
        var straightLineMeters: Double
    }

    /// Short legs are town streets and long ones are mostly freeway.
    static let townSpeedMPS = 13.4112
    static let freewaySpeedMPS = 26.8224
    static let townMeters = 8_046.72
    static let freewayMeters = 80_467.2
    /// Roads bend more than the straight line, and less so on a long way.
    static let shortRoadFactor = 1.3
    static let longRoadFactor = 1.2
    static let shortRoadMeters = 16_093.44

    /// The leg's own time when it is known, otherwise one from its length.
    static func estimatedSeconds(for leg: LegEstimate) -> TimeInterval {
        if let saved = leg.savedDurationSeconds, saved > 0 { return saved }
        let meters = leg.straightLineMeters
        let share = min(1, max(0, (meters - townMeters) / (freewayMeters - townMeters)))
        let speed = townSpeedMPS + share * (freewaySpeedMPS - townSpeedMPS)
        return meters * (meters <= shortRoadMeters ? shortRoadFactor : longRoadFactor) / speed
    }

    /// "About" stays until every leg left has a real time, and an estimate over an hour is not given to the minute.
    static func remainingText(seconds: TimeInterval, legs: [LegEstimate]) -> String {
        typealias Time = NavigationAttributes.ContentState
        let minutes = Time.minutes(seconds: seconds)
        guard legs.contains(where: { ($0.savedDurationSeconds ?? 0) <= 0 }) else { return Time.duration(minutes: minutes) }
        let rough = minutes > 60 ? Int((Double(minutes) / 15).rounded()) * 15 : minutes
        return "About \(Time.duration(minutes: rough))"
    }

    /// Trip-aware ETA: the live ETA for the current leg plus estimates for
    /// every remaining leg. No direction requests fire — remaining legs use
    /// precomputed/saved durations or distance-based estimates.
    static func remainingTripSeconds(
        currentLegSeconds: TimeInterval,
        remainingLegs: [LegEstimate]
    ) -> TimeInterval {
        max(0, currentLegSeconds) + remainingLegs.reduce(0) { $0 + estimatedSeconds(for: $1) }
    }
}

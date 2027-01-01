import Foundation

/// Keeps a drive's offer while the driver plans the route by hand instead, so leaving the planner
/// without saving brings the offer back with its line already built.
struct RouteSaveReturn {
    private(set) var driveID: UUID?
    private(set) var line: MatchedRoute?
    private(set) var isPlanning = false

    mutating func plan(insteadOf driveID: UUID, line: MatchedRoute?) {
        self.driveID = driveID
        self.line = line
        isPlanning = true
    }

    /// The drive whose offer comes back; nil when a route was saved or a new drive is under way.
    mutating func plannerClosed(saved: Bool, isDriving: Bool) -> UUID? {
        guard isPlanning else { return nil }
        isPlanning = false
        guard !saved, !isDriving, let driveID else {
            self = RouteSaveReturn()
            return nil
        }
        return driveID
    }

    func line(for driveID: UUID) -> MatchedRoute? {
        self.driveID == driveID ? line : nil
    }
}

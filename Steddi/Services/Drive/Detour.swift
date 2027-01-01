import Foundation

/// The line given after a missed turn. A driver who leaves it without taking any of its turns is
/// still on the same detour, and has already been told.
struct Detour {
    static let sameSeconds: TimeInterval = 120
    static let settledSeconds: TimeInterval = 90

    private let givenAt: Date
    private let firstTurn: Int?
    private var onLineSince: Date?
    private(set) var isOver = false

    init(firstTurn: Int?, at now: Date) {
        self.firstTurn = firstTurn
        givenAt = now
    }

    /// - Parameter target: the maneuver being approached.
    mutating func update(target: Int, isOnRoute: Bool, now: Date) {
        guard isOnRoute else {
            onLineSince = nil
            return
        }
        let since = onLineSince ?? now
        onLineSince = since
        if firstTurn.map({ target > $0 }) ?? false || now.timeIntervalSince(since) >= Self.settledSeconds { isOver = true }
    }

    func isSame(at now: Date) -> Bool { !isOver && now.timeIntervalSince(givenAt) <= Self.sameSeconds }
}

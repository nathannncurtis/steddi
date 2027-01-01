import Foundation

/// The first line of a drive, and whether it has to be said once more: it is often given indoors,
/// minutes before the car drives off, or cut short when the car takes over the sound.
struct OpeningLine {
    static let repeatAfterSeconds = 45.0
    static let settleSeconds = 2.0
    /// No repeat when the next turn is announced this soon anyway.
    static let nextTurnSeconds = 10.0
    /// The sound moves to the car a moment before or after its screen comes on.
    static let soundMoveSeconds = 10.0

    private var key: String?
    private var saidAt: Date?
    private var carConnectedAt: Date?
    private var dueAt: Date?
    private var isCut = false
    /// Said again, or overtaken by a later line.
    var isOver = false

    mutating func said(_ key: String, at now: Date) {
        if saidAt == nil {
            saidAt = now
            self.key = key
        } else if key == self.key {
            // The prompt came back by itself.
            isCut = false
            dueAt = nil
        } else {
            isOver = true
        }
    }

    mutating func lost(_ key: String, at now: Date, isUnderWay: Bool) {
        guard key == self.key, saidAt != nil else { return }
        isCut = true
        let carJustConnected = carConnectedAt.map { now.timeIntervalSince($0) <= Self.soundMoveSeconds } ?? false
        if isUnderWay || carJustConnected { dueAt = now.addingTimeInterval(Self.settleSeconds) }
    }

    mutating func carConnected(at now: Date, isUnderWay: Bool) {
        carConnectedAt = now
        if isCut || (!isUnderWay && isOld(at: now)) { dueAt = now.addingTimeInterval(Self.settleSeconds) }
    }

    mutating func droveOff(at now: Date) {
        if isCut || isOld(at: now) { dueAt = dueAt ?? now }
    }

    /// True once, when the line is to be said again now.
    mutating func takeDue(at now: Date) -> Bool {
        guard !isOver, let dueAt, now >= dueAt else { return false }
        isOver = true
        return true
    }

    private func isOld(at now: Date) -> Bool {
        saidAt.map { now.timeIntervalSince($0) > Self.repeatAfterSeconds } ?? false
    }
}

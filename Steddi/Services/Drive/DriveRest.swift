import CoreLocation

/// Tells a broken-down car from one in traffic, so a long wait can go easy on the battery.
struct DriveRest {
    static let standingSeconds: TimeInterval = 15 * 60
    static let standingAfterEmergencySeconds: TimeInterval = 3 * 60
    static let movingMPS = 2.24
    static let movedMeters = 50.0
    static let freshFixSeconds: TimeInterval = 60

    private(set) var isResting = false
    private var stoodAt: CLLocation?
    private var stoodSince: Date?
    private var lastFixAt: Date?
    private var wasAway = false
    private var emergencyWasOpened = false

    mutating func note(_ fix: CLLocation) {
        if let change = ClockChange.seconds(from: lastFixAt, to: fix.timestamp) {
            stoodSince = stoodSince?.addingTimeInterval(change)
        }
        lastFixAt = fix.timestamp
        guard let stoodAt else {
            stand(at: fix)
            return
        }
        let isAway = fix.distance(from: stoodAt) - fix.horizontalAccuracy > Self.movedMeters
        // One fix alone can jump on a phone that lies still.
        if fix.speed > Self.movingMPS || (isAway && wasAway) { stand(at: fix) }
        wasAway = isAway
    }

    private mutating func stand(at fix: CLLocation) {
        stoodAt = fix
        stoodSince = fix.timestamp
        emergencyWasOpened = false
    }

    mutating func update(now: Date, lastFixSeenAt: Date?, isCharging: Bool, emergencyIsOpen: Bool) {
        if emergencyIsOpen { emergencyWasOpened = true }
        guard !isCharging, !emergencyIsOpen, let stoodSince else {
            isResting = false
            return
        }
        let needed = emergencyWasOpened ? Self.standingAfterEmergencySeconds : Self.standingSeconds
        // Without positions nobody knows that the car stands.
        let isKnown = lastFixSeenAt.map { now.timeIntervalSince($0) <= Self.freshFixSeconds } ?? false
        isResting = now.timeIntervalSince(stoodSince) >= needed && (isResting || isKnown)
    }
}

import Foundation

/// How loudly each camera on one drive is announced. A camera the driver passes all the time is
/// only a small card, unless the car is well over the limit.
struct CameraAlarm {
    static let overShare = SpeedWarning.overShare
    /// Closer than this there is no time left for words.
    static let secondsForWords = 4.0
    /// The warning comes this long before the camera, within the bounds below.
    static let warnSeconds = 12.0
    static let warnMeters = 150.0...500.0
    private static let passedMeters = 50.0
    private static let passedSeconds = 2.5

    struct Car {
        let speedMPS: Double
        /// Meters per second, nil when the limit is unknown or a guess.
        let limitMPS: Double?

        var isOver: Bool { limitMPS.map { speedMPS >= $0 * CameraAlarm.overShare } ?? false }
        var isWellOver: Bool { limitMPS.map { speedMPS >= $0 * SpeedWarning.wellOverShare } ?? false }
    }

    private struct Sighting {
        var alertClass: AlertClass
        let bearing: Double
        /// Kept to a small card so far, and may still sound once.
        var isQuiet = false
        var lastMeters = Double.infinity
    }

    private var sightings: [String: Sighting] = [:]
    private var passed: Set<String> = []

    /// Close enough to show. A camera once shown stays on screen when the car slows down.
    func isDue(_ alert: SpeedCameraAlert, speedMPS: Double) -> Bool {
        if alert.allIDs.contains(where: { sightings[$0] != nil }) { return true }
        let reach = min(max(speedMPS * Self.warnSeconds, Self.warnMeters.lowerBound), Self.warnMeters.upperBound)
        return alert.distanceMeters <= reach
    }

    /// The driver just reported this one, so it shows without a sound.
    mutating func mark(_ id: String, bearing: Double) {
        sightings[id] = Sighting(alertClass: .speak, bearing: bearing)
    }

    /// - Returns: the camera as it should be shown, and whether to announce it now.
    mutating func see(
        _ alert: SpeedCameraAlert, bearing: Double, car: Car, isFamiliar: (String, Double) -> Bool
    ) -> (alert: SpeedCameraAlert, isNew: Bool) {
        let hasTime = alert.distanceMeters >= car.speedMPS * Self.secondsForWords
        var isNew = false
        var sighting: Sighting
        if let known = alert.allIDs.compactMap({ sightings[$0] }).first {
            sighting = known
            if known.isQuiet, car.isOver, hasTime {
                sighting.alertClass = .speak
                sighting.isQuiet = false
                isNew = true
            }
        } else {
            isNew = true
            let isKnownRoad = isFamiliar(alert.alertID, bearing)
            let isQuiet = isKnownRoad && car.limitMPS != nil && !car.isOver
            let alertClass: AlertClass = isQuiet ? .iconOnly
                : !hasTime ? (car.isOver ? .tone : .cardOnly)
                : isKnownRoad && car.limitMPS == nil ? .tone : .speak
            sighting = Sighting(alertClass: alertClass, bearing: bearing, isQuiet: isQuiet)
        }
        sighting.lastMeters = alert.distanceMeters
        for id in alert.allIDs { sightings[id] = sighting }
        var shown = alert
        shown.alertClass = sighting.alertClass
        return (shown, isNew)
    }

    /// Cameras that were close and are no longer ahead, each with the bearing it was first seen at.
    mutating func takePassed(ahead: [SpeedCameraAlert], speedMPS: Double) -> [(id: String, bearing: Double)] {
        let ahead = Set(ahead.flatMap(\.allIDs))
        let reach = max(Self.passedMeters, speedMPS * Self.passedSeconds)
        var found: [(id: String, bearing: Double)] = []
        for (id, sighting) in sightings where !ahead.contains(id) && sighting.lastMeters <= reach {
            sightings[id]?.lastMeters = .infinity
            if passed.insert(id).inserted { found.append((id, sighting.bearing)) }
        }
        return found
    }

    /// On a new road a camera that is gone from view was not necessarily passed.
    mutating func startNewRoad() {
        for id in Array(sightings.keys) { sightings[id]?.lastMeters = .infinity }
    }
}

/// How many drives went past each camera in each direction, kept on the phone.
struct CameraHistory {
    static let key = "steddi.cameraPasses"
    static let drivesUntilFamiliar = 3
    static let lifetime: TimeInterval = 60 * 86_400
    private static let sameDirectionDegrees = 60.0

    private struct Entry: Codable {
        let id: String
        let bearing: Double
        var drives: Int
        var lastPassed: Date
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func isFamiliar(_ id: String, bearing: Double, now: Date) -> Bool {
        live(now: now).contains { Self.matches($0, id, bearing) && $0.drives >= Self.drivesUntilFamiliar }
    }

    /// Call once per drive.
    func notePassed(_ id: String, bearing: Double, now: Date) {
        var entries = live(now: now)
        if let index = entries.firstIndex(where: { Self.matches($0, id, bearing) }) {
            entries[index].drives += 1
            entries[index].lastPassed = now
        } else {
            entries.append(Entry(id: id, bearing: bearing, drives: 1, lastPassed: now))
        }
        defaults.set(try? JSONEncoder().encode(entries), forKey: Self.key)
    }

    private static func matches(_ entry: Entry, _ id: String, _ bearing: Double) -> Bool {
        entry.id == id && RouteGeometry.angularDifference(entry.bearing, bearing) <= sameDirectionDegrees
    }

    private func live(now: Date) -> [Entry] {
        guard let data = defaults.data(forKey: Self.key),
              let entries = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return entries.filter { now.timeIntervalSince($0.lastPassed) <= Self.lifetime }
    }
}

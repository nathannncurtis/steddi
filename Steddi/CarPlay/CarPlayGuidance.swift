import Foundation
import CoreLocation

/// One maneuver as CarPlay needs it.
struct CarPlayManeuver: Equatable {
    /// Below zero for "Continue on", which asks for nothing.
    let id: Int
    /// Longest first; the car picks the longest that fits.
    let instructions: [String]
    let symbol: String
    let leadMeters: Double
    let leadSeconds: TimeInterval

    var isCruise: Bool { id < 0 }
}

struct CarPlayEstimate: Equatable {
    let meters: Double
    let seconds: TimeInterval
    let display: Measurement<UnitLength>
    /// Changes only when what the driver reads would change.
    let shown: Shown

    struct Shown: Equatable {
        let display: Measurement<UnitLength>
        let minutes: Int
        let arrivalMinute: Int
    }

    /// `isTrip` is the distance to the destination, which the phone rounds differently from the one to a turn.
    /// The car works out the arrival by itself from the seconds, at a moment of its own. Aiming for the middle
    /// of the minute the phone shows keeps both on that minute.
    init(
        meters: Double, seconds: TimeInterval, unit: MeasurementUnit, now: Date, isTrip: Bool = false,
        arrival: Date? = nil
    ) {
        let meters = max(0, meters)
        let middle = arrival.map { floor($0.timeIntervalSince1970 / 60) * 60 + 30 - now.timeIntervalSince1970 }
        let seconds = max(0, middle ?? seconds)
        self.meters = meters
        self.seconds = seconds
        display = isTrip
            ? CarPlayGuidance.tripDistance(meters: meters, unit: unit)
            : CarPlayGuidance.displayDistance(meters: meters, unit: unit)
        shown = Shown(
            display: display,
            minutes: arrival.map { NavigationEngine.minutesLeft(until: $0, now: now) }
                ?? Int((seconds / 60).rounded(.up)),
            arrivalMinute: Int((now.timeIntervalSince1970 + seconds) / 60)
        )
    }
}

/// The speed as the arrival card shows it.
struct CarPlaySpeed: Equatable {
    let text: String
    let limit: String?
    let level: SpeedWarning.Level

    /// `mph` is nil when the speed is not known.
    init(
        mph: Double?, limitMph: Double?, isEstimated: Bool, level: SpeedWarning.Level, unit: MeasurementUnit,
        signal: GPSSignal = .good
    ) {
        text = signal == .lost ? "No GPS" : mph.map { unit.formatSpeed(mph: $0) } ?? "--"
        limit = signal == .lost ? nil : limitMph.map { (isEstimated ? "~" : "") + "\(unit.speedValue(mph: $0))" }
        self.level = mph == nil ? .none : level
    }

    var display: String { limit.map { "\(text) · limit \($0)" } ?? text }
}

enum CarPlayPause: Equatable {
    case rerouting
    case offRoute
    case arrived(String)
    case loadingLeg(String)
    case noPosition(LocationProblem)
    case waitingForGPS

    var text: String {
        switch self {
        case .rerouting: return "Rerouting"
        case .offRoute: return "Off route"
        case .arrived(let name): return "Arrived at \(name)"
        case .loadingLeg(let name): return "Finding the route to \(name)"
        case .noPosition(let problem): return problem.shortMessage
        case .waitingForGPS: return "Waiting for GPS"
        }
    }

    /// The turn card has room for what to do about it; the split view's button does not.
    var explanation: String { self == .offRoute ? "Off route. Follow the road for now" : text }
}

enum CarPlayAlert: Equatable {
    case nextLeg(noticeID: UUID, arrivedAt: String, next: String?, failed: Bool)
    case camera(id: String, title: String, detail: String, icon: String)
    case zone(id: UUID, name: String)
    case fasterRoute(routeID: UUID, name: String?, minutes: Int)
    case arrived(driveID: UUID, name: String, side: ManeuverSide)

    /// Two alerts with the same key are one alert whose text changed.
    var key: String {
        switch self {
        case .nextLeg(let id, _, _, let failed): return "leg-\(id)-\(failed)"
        case .camera(let id, _, _, _): return "camera-\(id)"
        case .zone(let id, _): return "zone-\(id)"
        case .fasterRoute(let id, _, _): return "route-\(id)"
        case .arrived(let id, _, _): return "arrived-\(id)"
        }
    }
}

enum CarPlayGuidance {

    @MainActor
    static func maneuvers(from engine: NavigationEngine) -> [CarPlayManeuver] {
        let isCruising = engine.guidanceState == .onRoute && !engine.hasArrived && !engine.instruction.isEmpty
            && engine.instruction != engine.currentManeuver?.display
        return maneuvers(from: engine.upcomingManeuvers, cruising: isCruising ? engine.instruction : nil)
    }

    /// The car shows whatever it is given, so it gets only what the phone's banner says now: the road to
    /// stay on during a long stretch, then the turn, with the one after it only when that follows at once.
    static func maneuvers(from upcoming: [Maneuver], cruising: String?) -> [CarPlayManeuver] {
        guard let first = upcoming.first else { return [] }
        if let cruising {
            return [CarPlayManeuver(
                id: -1 - first.id, instructions: instructions(for: cruising), symbol: "arrow.up",
                leadMeters: first.leadDistance, leadSeconds: leadSeconds(first)
            )]
        }
        let second = upcoming.dropFirst().first { $0.along - first.along <= NavigationEngine.followOnMeters }
        return ([first] + [second].compactMap { $0 }).map {
            CarPlayManeuver(
                id: $0.id, instructions: instructions(for: $0.display), symbol: symbol(for: $0),
                leadMeters: $0.leadDistance, leadSeconds: leadSeconds($0)
            )
        }
    }

    private static func leadSeconds(_ maneuver: Maneuver) -> TimeInterval {
        maneuver.plannedLeadSeconds
            ?? maneuver.leadDistance / ManeuverText.classSpeedMPS(road: nil, legMeters: maneuver.leadDistance)
    }

    /// "Turn left onto Old Mill Road toward Salem", "Turn left onto Old Mill Rd", "Turn left".
    static func instructions(for text: String) -> [String] {
        guard let road = ManeuverText.roadAfter(text),
              let range = text.range(of: road, options: .backwards) else { return [text] }
        let lead = String(text[..<range.lowerBound])
        var action = lead.trimmingCharacters(in: .whitespaces)
        for word in [" onto", " on"] where action.lowercased().hasSuffix(word) {
            action = String(action.dropLast(word.count))
            break
        }
        var variants = [text]
        for candidate in [lead + road, lead + abbreviated(road), action]
        where !candidate.isEmpty && candidate.count < (variants.last?.count ?? 0) {
            variants.append(candidate)
        }
        return variants
    }

    private static let shortWords = [
        "street": "St", "avenue": "Ave", "boulevard": "Blvd", "road": "Rd", "drive": "Dr",
        "lane": "Ln", "court": "Ct", "place": "Pl", "highway": "Hwy", "parkway": "Pkwy",
        "freeway": "Fwy", "expressway": "Expy", "turnpike": "Tpke",
    ]

    static func abbreviated(_ road: String) -> String {
        road.split(separator: " ", omittingEmptySubsequences: false).enumerated().map { index, word in
            index == 0 ? String(word) : shortWords[word.lowercased()] ?? String(word)
        }.joined(separator: " ")
    }

    /// A gentle fork drawn as a square turn reads as a different maneuver.
    static func symbol(for maneuver: Maneuver) -> String {
        guard maneuver.kind == .bear || maneuver.kind == .fork else { return NavigationAttributes.shownSymbol(maneuver.symbol) }
        switch maneuver.side {
        case .left: return "arrow.up.left"
        case .right: return "arrow.up.right"
        case .none: return NavigationAttributes.shownSymbol(maneuver.symbol)
        }
    }

    /// The engine keeps saying "rerouting" between attempts; the session knows whether one is running.
    /// Without access to the position no turn can be trusted, so that comes first.
    static func pause(
        engine: GuidanceState, session: GuidanceStatus, locationProblem: LocationProblem?, signal: GPSSignal = .good
    ) -> CarPlayPause? {
        if let locationProblem { return .noPosition(locationProblem) }
        if signal == .waiting { return .waitingForGPS }
        guard engine != .onRoute else { return nil }
        switch session {
        case .rerouting: return .rerouting
        case .offRoute: return .offRoute
        case .onRoute: return engine == .rerouting ? .rerouting : .offRoute
        }
    }

    /// Seconds to the next maneuver. A stopped car uses the trip's own pace.
    static func secondsToManeuver(
        meters: Double,
        speedMph: Double,
        tripMeters: Double,
        tripSeconds: TimeInterval
    ) -> TimeInterval {
        guard meters > 0 else { return 0 }
        let speed = speedMph * 0.44704
        if speed >= 3 { return meters / speed }
        guard tripMeters > 0, tripSeconds > 0 else { return 0 }
        return tripSeconds * min(1, meters / tripMeters)
    }

    /// The same steps the phone's banner uses.
    static func displayDistance(meters: Double, unit: MeasurementUnit) -> Measurement<UnitLength> {
        let short = unit == .miles ? meters * 3.28084 : meters
        if short < 1000 {
            let step: Double = short < 100 ? 10 : 50
            return Measurement(value: (short / step).rounded() * step, unit: unit == .miles ? .feet : .meters)
        }
        let long = max(meters, 160) / unit.metersPerUnit
        let tenths = (long * 10).rounded() / 10
        return Measurement(
            value: tenths < 10 ? tenths : long.rounded(),
            unit: unit == .miles ? .miles : .kilometers
        )
    }

    /// The same number as `formatTripDistance`, which the phone shows for the whole trip.
    static func tripDistance(meters: Double, unit: MeasurementUnit) -> Measurement<UnitLength> {
        if meters < 160 { return displayDistance(meters: meters, unit: unit) }
        let long = meters / unit.metersPerUnit
        let tenths = (long * 10).rounded() / 10
        return Measurement(
            value: tenths < 10 ? tenths : long.rounded(), unit: unit == .miles ? .miles : .kilometers
        )
    }

    /// "45 mph", or "~35 mph" when the limit is a guess from the road type.
    static func limitText(mph: Double?, isEstimated: Bool, unit: MeasurementUnit) -> String? {
        guard let mph else { return nil }
        return (isEstimated ? "~" : "") + unit.formatSpeed(mph: mph)
    }

    static func cameraAlert(_ camera: SpeedCameraAlert, limit: String?, unit: MeasurementUnit) -> CarPlayAlert {
        let distance = "In \(unit.formatManeuverDistance(meters: camera.distanceMeters))"
        // A red light camera does not care about the limit.
        let limit = camera.kind == .redLightCamera && !camera.checksSpeedAndRed ? nil : limit
        return .camera(
            id: camera.alertID,
            title: camera.checksSpeedAndRed ? camera.name : camera.kind.displayName,
            detail: limit.map { "\(distance), limit \($0)" } ?? distance,
            icon: camera.kind.icon
        )
    }
}

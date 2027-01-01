import CoreLocation
import SwiftUI

/// What the driver can trust about the position on screen.
enum NavGPS: Equatable {
    case ok, waiting, weak, lost, off, imprecise

    /// What iOS allows comes first; the signal says the rest.
    static func state(health: LocationHealth?, signal: GPSSignal) -> NavGPS {
        if health == .denied { return .off }
        if health == .reduced { return .imprecise }
        switch signal {
        case .waiting: return .waiting
        case .good: return .ok
        case .weak: return .weak
        case .lost: return .lost
        }
    }

    @MainActor
    static func current(engine: NavigationEngine, location: LocationService?) -> NavGPS {
        guard !engine.hasArrived else { return .ok }
        return state(health: location?.health(), signal: engine.signal)
    }

    var notice: String? {
        switch self {
        case .ok, .waiting: return nil
        case .weak: return "Weak GPS signal"
        case .lost: return "GPS signal lost"
        case .off: return "Location is off"
        case .imprecise: return LocationProblem.approximate.shortMessage
        }
    }

    /// The numbers on screen are old, not live.
    var isStale: Bool { self == .waiting || self == .lost || self == .off }
}

/// One moment of a drive, copied out of the engine for the screen.
struct NavReadout {
    var instruction = ""
    var symbol = "arrow.up"
    var stepDistance = ""
    var followOn = ""
    var followOnSymbol = ""
    /// Meters between the next maneuver and the one after it, when both are on screen.
    var followOnGap: Double?
    var guidance: GuidanceState = .onRoute
    var isWrongWay = false
    var hasArrived = false
    var arrivalSide = ManeuverSide.none
    var etaMinutes = 0
    /// The time left is for a route the car is driving away from.
    var isTimeOld = false
    var distanceRemaining = ""
    var arrivalTime = ""
    var roadName = ""
    /// Nil when the speed is not known.
    var speedMph: Double?
    var limitMph: Double?
    var limitIsEstimated = false

    init() {}

    @MainActor
    init(engine: NavigationEngine, session: GuidanceStatus?) {
        instruction = engine.instruction
        symbol = NavigationAttributes.shownSymbol(engine.maneuverType)
        stepDistance = engine.stepDistance
        followOn = engine.followOnInstruction
        followOnSymbol = NavigationAttributes.shownSymbol(engine.followOnManeuverSymbol)
        followOnGap = NavDisplay.followOnGap(
            instruction: engine.instruction, followOn: engine.followOnInstruction, upcoming: engine.upcomingManeuvers
        )
        guidance = NavDisplay.guidance(engine: engine.guidanceState, session: session)
        isWrongWay = engine.isWrongWay
        hasArrived = engine.hasArrived
        arrivalSide = engine.arrivalSide
        etaMinutes = engine.etaMinutes
        isTimeOld = engine.isTripTimeOld
        distanceRemaining = engine.distanceRemaining
        arrivalTime = engine.arrivalTime
        roadName = engine.hasArrived ? "" : engine.roadName
        speedMph = engine.knownSpeedMph
        limitMph = engine.hasArrived ? nil : engine.speedLimitMph
        limitIsEstimated = engine.speedLimitIsEstimated
    }

    @MainActor
    init(mirror: NavigationStateManager) {
        instruction = mirror.instruction
        symbol = NavigationAttributes.shownSymbol(mirror.maneuverType)
        stepDistance = mirror.stepDistance
        followOn = mirror.followOnInstruction
        followOnSymbol = NavigationAttributes.shownSymbol(mirror.followOnManeuverSymbol)
        hasArrived = mirror.hasArrived
        etaMinutes = mirror.etaMinutes
        distanceRemaining = mirror.distanceRemaining
        arrivalTime = mirror.arrivalTime
        roadName = mirror.roadName
        speedMph = mirror.currentSpeedMph
        limitMph = mirror.speedLimitMph
        // The mirror does not say whether the limit is a guess, so it never raises a warning.
        limitIsEstimated = true
    }
}

struct NavInstruction: Equatable {
    var exit: String?
    var action: String
    var road: String?
    var toward: String?
}

struct NavNextTurn: Equatable {
    var symbol: String
    var text: String
    var spoken: String
}

struct NavBanner: Equatable {
    var symbol: String
    var headline: String
    var title = ""
    var road: String?
    var exit: String?
    var toward: String?
    var notice: String?
    var noticeSymbol = "location.slash.fill"
    var isDimmed = false
    var next: NavNextTurn?
    var spoken = ""
}

struct NavTrip: Equatable {
    var value: String
    var unit: String
    var distance: String
    var arrival: String
    var spoken: String
}

/// What the card above the bottom bar warns about.
enum NavAhead {
    case camera(SpeedCameraAlert)
    case condition(RoadConditionSnapshot, meters: Double)

    var id: String {
        switch self {
        case .camera(let alert): return alert.alertID
        case .condition(let condition, _): return "condition-\(condition.id.uuidString)"
        }
    }

    var icon: String {
        switch self {
        case .camera(let alert): return alert.kind.icon
        case .condition(let condition, _): return condition.kind.icon
        }
    }

    var color: Color {
        switch self {
        case .camera(let alert): return alert.kind.color
        case .condition(let condition, _): return condition.kind.color
        }
    }

    /// For picking a readable color on `color`.
    var rgb: RGBColor {
        switch self {
        case .camera(let alert): return alert.kind.kindRGB
        case .condition(let condition, _):
            switch condition.kind {
            case .pothole: return SteddiTheme.warmRedRGB
            case .construction, .debris, .roughSurface, .other: return SteddiTheme.warningAmberRGB
            }
        }
    }
}

struct NavAheadCard: Equatable {
    var title: String
    var distance: String
    var isCompact: Bool
    var canDismiss: Bool
    var spoken: String
}

struct NavUpcomingRow: Identifiable, Equatable {
    let id: Int
    var symbol: String
    var distance: String
    var text: String
    var isArrival: Bool
}

enum NavDisplay {

    // MARK: - Route state

    /// The session knows whether a new route is being fetched right now; the engine only that the car left the old one.
    static func guidance(engine: GuidanceState, session: GuidanceStatus?) -> GuidanceState {
        switch session {
        case .rerouting: return .rerouting
        case .offRoute: return .offRoute
        case .onRoute, nil: return engine
        }
    }

    static func followOnGap(instruction: String, followOn: String, upcoming: [Maneuver]) -> Double? {
        guard upcoming.count >= 2, upcoming[0].display == instruction, upcoming[1].display == followOn else { return nil }
        return upcoming[1].along - upcoming[0].along
    }

    // MARK: - Banner

    static func banner(
        _ readout: NavReadout,
        gps: NavGPS = .ok,
        destination: String? = nil,
        zoneWarning: String? = nil,
        simplified: Bool = false,
        unit: MeasurementUnit = .current
    ) -> NavBanner {
        if readout.hasArrived {
            let place = destination ?? ""
            let side = readout.arrivalSide.words
            return NavBanner(
                symbol: NavigationAttributes.arrivalSymbol, headline: side ?? "You have arrived", title: place,
                spoken: spoken(["You have arrived", place, side ?? ""])
            )
        }
        switch readout.guidance {
        case .rerouting:
            return stateBanner("Rerouting", offRouteText(.rerouting, isWrongWay: false), gps: gps)
        case .offRoute:
            return stateBanner("Off route", offRouteText(.offRoute, isWrongWay: readout.isWrongWay), gps: gps)
        case .onRoute:
            break
        }

        let parts = parse(simplified ? DisplayModeService.simplifiedInstruction(readout.instruction) : readout.instruction)
        let distance = readout.stepDistance == unit.formatNavDistance(meters: 0) ? "Now" : readout.stepDistance
        var banner = NavBanner(symbol: readout.symbol, headline: distance)
        banner.title = parts.action
        banner.road = parts.road
        banner.exit = parts.exit
        banner.toward = parts.toward
        banner.notice = gps.notice ?? zoneWarning
        if gps.notice == nil { banner.noticeSymbol = "exclamationmark.triangle.fill" }
        banner.isDimmed = gps.isStale
        if gps == .waiting {
            banner.headline = "Waiting for GPS"
        } else if banner.headline.isEmpty {
            banner.headline = parts.action.isEmpty ? "Starting navigation" : parts.action
            banner.title = ""
        }
        banner.next = nextTurn(readout, simplified: simplified, unit: unit)
        banner.spoken = spoken([
            gps.notice, gps == .waiting ? "Waiting for GPS" : distance, readout.instruction,
            gps.notice == nil ? zoneWarning : nil
        ])
        return banner
    }

    /// The same words on the driving screen and the Lock Screen.
    static func offRouteText(_ guidance: GuidanceState, isWrongWay: Bool) -> String {
        if guidance == .rerouting { return "Finding a new way" }
        return isWrongWay ? "You are driving away from your route" : "Follow the road for now"
    }

    private static func stateBanner(_ headline: String, _ title: String, gps: NavGPS) -> NavBanner {
        NavBanner(
            symbol: "arrow.triangle.branch", headline: headline, title: title,
            notice: gps.notice, spoken: spoken([gps.notice, headline, title])
        )
    }

    private static func nextTurn(_ readout: NavReadout, simplified: Bool, unit: MeasurementUnit) -> NavNextTurn? {
        guard !readout.followOn.isEmpty else { return nil }
        let parts = parse(simplified ? DisplayModeService.simplifiedInstruction(readout.followOn) : readout.followOn)
        var action = parts.action
        if let exit = parts.exit {
            if action == "Take the exit" {
                action = "Exit \(exit)"
            } else if action.hasPrefix("Exit ") {
                action = "Exit \(exit) \(action.dropFirst(5))"
            } else {
                action = "Exit \(exit), \(action)"
            }
        }
        let lead = readout.followOnGap.map { "Then in \(unit.formatManeuverDistance(meters: $0))" } ?? "Then"
        return NavNextTurn(
            symbol: readout.followOnSymbol, text: "\(lead): \(action)", spoken: "\(lead), \(readout.followOn)"
        )
    }

    static func spoken(_ parts: [String?]) -> String {
        parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ". ")
    }

    // MARK: - Instruction wording

    private static let towardMarks = [", follow signs for ", " follow signs for ", ", following signs for ", " towards ", " toward "]

    /// Splits "Keep right to take exit 12B onto US-95 S toward Rockport" into the pieces a road sign shows.
    static func parse(_ instruction: String) -> NavInstruction {
        var action = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        var toward: String?
        let marks = towardMarks.compactMap { action.range(of: $0, options: .caseInsensitive) }
        if let mark = marks.min(by: { $0.lowerBound < $1.lowerBound }) {
            let rest = action[mark.upperBound...].trimmingCharacters(in: .whitespaces)
            toward = rest.isEmpty ? nil : rest.replacingOccurrences(
                of: " towards? ", with: ", ", options: [.regularExpression, .caseInsensitive]
            )
            action = String(action[..<mark.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
        }

        let road = ManeuverText.roadAfter(action)
        var exit: String?
        // A roundabout's exit is a count, not a number on a sign.
        let isRoundabout = action.range(of: "roundabout|rotary", options: [.regularExpression, .caseInsensitive]) != nil
        if !isRoundabout,
           let found = action.range(
               of: #"\bexit\s+[0-9]+[a-z]?(-[0-9]*[a-z]?)?\b"#, options: [.regularExpression, .caseInsensitive]
           ) {
            exit = String(action[found].drop(while: { !$0.isNumber })).uppercased()
            let rest = action.replacingOccurrences(
                of: #"(,?\s*\b(to take|and take|take|at|to|via|using))?(\s+the)?\s*\bexit\s+[0-9]+[a-z]?(-[0-9]*[a-z]?)?\b"#,
                with: "", options: [.regularExpression, .caseInsensitive]
            ).trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
            if rest.isEmpty {
                action = "Take the exit"
            } else if rest.lowercased().hasPrefix("onto ") {
                action = "Exit " + rest
            } else {
                action = rest
            }
        }
        return NavInstruction(exit: exit, action: action, road: road, toward: toward)
    }

    private static let shortForms = [
        "Street": "St", "Avenue": "Ave", "Boulevard": "Blvd", "Highway": "Hwy", "Parkway": "Pkwy",
        "Expressway": "Expy", "Freeway": "Fwy", "Turnpike": "Tpke", "Road": "Rd", "Drive": "Dr", "Lane": "Ln",
        "Court": "Ct", "Place": "Pl"
    ]

    static func abbreviated(_ text: String) -> String {
        text.split(separator: " ").map { shortForms[String($0)] ?? String($0) }.joined(separator: " ")
    }

    static func lineCount(_ text: String, perLine: Int) -> Int {
        guard perLine > 0 else { return Int.max }
        var lines = 0
        var used = 0
        for word in text.split(separator: " ") {
            let length = word.count
            if lines > 0, used + 1 + length <= perLine {
                used += 1 + length
            } else {
                let extra = (max(1, length) - 1) / perLine
                lines += 1 + extra
                used = length - extra * perLine
            }
        }
        return lines
    }

    /// The fullest wording that fits. The arrow already shows the turn, so the road name outlives the verb.
    static func fitted(_ text: String, road: String?, perLine: Int, maxLines: Int) -> String {
        var choices = [text, abbreviated(text)]
        if let road { choices += [road, abbreviated(road)] }
        return choices.first { lineCount($0, perLine: perLine) <= maxLines } ?? choices[choices.count - 1]
    }

    // MARK: - Time and distance left

    static func trip(_ readout: NavReadout) -> NavTrip {
        let minutes = readout.etaMinutes
        guard minutes > 0 else {
            return NavTrip(
                value: "--", unit: "min", distance: readout.distanceRemaining,
                arrival: readout.arrivalTime, spoken: "Arrival time not known yet"
            )
        }
        let text = NavigationAttributes.ContentState.duration(minutes: minutes)
        let split = text.lastIndex(of: " ") ?? text.endIndex
        return NavTrip(
            value: String(text[..<split]),
            unit: text[split...].trimmingCharacters(in: .whitespaces),
            distance: readout.distanceRemaining,
            arrival: readout.arrivalTime,
            spoken: spoken([
                "\(text) left",
                readout.distanceRemaining,
                readout.arrivalTime.isEmpty ? nil : "Arriving at \(readout.arrivalTime)"
            ])
        )
    }

    // MARK: - Cameras and road conditions

    /// One card at a time. A camera goes first when both are close. Cameras still chime while the car rolls
    /// on after arriving, so their card stays until it parks.
    static func ahead(
        camera: SpeedCameraAlert?, condition: RoadConditionSnapshot?, position: CLLocationCoordinate2D?,
        hasArrived: Bool = false, isParked: Bool = false
    ) -> NavAhead? {
        if let camera, !isParked { return .camera(camera) }
        guard !hasArrived, let condition, let position else { return nil }
        return .condition(
            condition, meters: RouteGeometry.haversineDistance(from: position, to: condition.coordinate)
        )
    }

    static func aheadCard(_ ahead: NavAhead, hasRerouteCard: Bool, unit: MeasurementUnit = .current) -> NavAheadCard {
        switch ahead {
        case .camera(let alert):
            return cameraCard(alert, hasRerouteCard: hasRerouteCard, unit: unit)
        case .condition(let condition, let meters):
            let title = "\(condition.kind.spokenName) ahead"
            let distance = unit.formatManeuverDistance(meters: meters)
            return NavAheadCard(
                title: title, distance: distance,
                isCompact: hasRerouteCard || condition.alertClass == .iconOnly,
                canDismiss: false, spoken: "\(title), \(distance)"
            )
        }
    }

    static func cameraCard(
        _ alert: SpeedCameraAlert, hasRerouteCard: Bool, unit: MeasurementUnit = .current
    ) -> NavAheadCard {
        let distance = unit.formatManeuverDistance(meters: alert.distanceMeters)
        let isCompact = hasRerouteCard || alert.alertClass == .iconOnly
        return NavAheadCard(
            title: "\(alert.kind.spokenName) ahead",
            distance: distance,
            isCompact: isCompact,
            canDismiss: !isCompact && reportID(alertID: alert.alertID) != nil,
            spoken: "\(alert.kind.spokenName) ahead, \(distance)"
        )
    }

    /// Only the driver's own reports can be taken back; mapped cameras belong to the map data.
    static func reportID(alertID: String) -> UUID? {
        guard alertID.hasPrefix("report-") else { return nil }
        return UUID(uuidString: String(alertID.dropFirst("report-".count)))
    }

    // MARK: - Turn list

    static func upcomingRows(
        _ maneuvers: [Maneuver], instruction: String, stepDistance: String,
        guidance: GuidanceState, hasArrived: Bool = false, unit: MeasurementUnit = .current
    ) -> [NavUpcomingRow] {
        guard guidance == .onRoute, !hasArrived, let first = maneuvers.first else { return [] }
        // On a long stretch the banner says which road to stay on, so the turn itself heads the list.
        let bannerShowsFirst = first.display == instruction
        return maneuvers.dropFirst(bannerShowsFirst ? 1 : 0).map { maneuver in
            NavUpcomingRow(
                id: maneuver.id,
                symbol: NavigationAttributes.shownSymbol(maneuver.symbol),
                distance: maneuver.id == first.id ? stepDistance : unit.formatManeuverDistance(meters: maneuver.leadDistance),
                text: maneuver.kind == .arrive ? "Arrive at your destination" : maneuver.display,
                isArrival: maneuver.kind == .arrive
            )
        }
    }

    // MARK: - Compass

    static let compassLetters = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]

    /// 45-degree sector, 0 = north. It changes only 9 degrees past a boundary, so the letter cannot flicker.
    static func compassSector(current: Int?, degrees: Double) -> Int {
        let bearing = RouteGeometry.normalizeBearing(degrees)
        if let current, RouteGeometry.angleBetween(Double(current) * 45, bearing) <= 31.5 { return current }
        return Int((bearing + 22.5) / 45) % 8
    }
}

/// Whether the speed readout warns. It goes by the share over the limit: 10 over is ordinary on a
/// freeway and reckless past a school. It holds steady around each step instead of flashing.
struct SpeedWarning: Equatable {
    enum Level: Int { case none, over, wellOver }

    static let overShare = 1.15
    static let wellOverShare = 1.3
    private static let slack = 0.04

    private(set) var level = Level.none
    private var limit: Double?

    mutating func update(speedMph: Double, limitMph: Double?, isEstimated: Bool) {
        guard let limitMph, limitMph > 0, !isEstimated else {
            self = SpeedWarning()
            return
        }
        if limit != limitMph {
            limit = limitMph
            level = .none
        }
        let share = speedMph / limitMph
        let over = Self.overShare - (level == .none ? 0 : Self.slack)
        let wellOver = Self.wellOverShare - (level == .wellOver ? Self.slack : 0)
        level = share >= wellOver ? .wellOver : share >= over ? .over : .none
    }
}

struct NavSpeed: Equatable {
    var value: String
    var unit: String
    var limit: String?
    var gauge: Double
    var spoken: String

    static func display(
        _ readout: NavReadout, gps: NavGPS, level: SpeedWarning.Level, unit: MeasurementUnit = .current
    ) -> NavSpeed {
        let unitName = unit.spokenName.plural + " per hour"
        let isLost = gps == .lost
        let limitValue = isLost ? nil : readout.limitMph.map { unit.speedValue(mph: $0) }
        let known = gps.isStale ? nil : readout.speedMph
        let speed = known.map { unit.speedValue(mph: $0) }
        return NavSpeed(
            value: isLost ? "No" : speed.map { "\($0)" } ?? "--",
            unit: isLost ? "GPS" : unit.speedAbbreviation,
            limit: limitValue.map { readout.limitIsEstimated ? "~\($0)" : "\($0)" },
            gauge: known.map { min(1, max(0, $0) / max(1, (readout.limitMph ?? 65) * 1.3)) } ?? 0,
            spoken: NavDisplay.spoken([
                isLost ? "No GPS" : speed.map { "Current speed \($0) \(unitName)" } ?? "Current speed not known",
                limitValue.map { "\(readout.limitIsEstimated ? "Estimated speed limit" : "Speed limit") \($0)" },
                level == .none ? nil : "Over the limit"
            ])
        )
    }
}

/// The first tap asks, a second within the window ends the drive. After arrival one tap is enough.
struct EndConfirmation: Equatable {
    static let window: TimeInterval = 4
    /// VoiceOver needs time to read the question.
    static let spokenWindow: TimeInterval = 10

    private(set) var armedUntil: Date?

    /// True when the drive should end now.
    mutating func tap(at now: Date, hasArrived: Bool, window: TimeInterval = EndConfirmation.window) -> Bool {
        if hasArrived { return true }
        if let armedUntil, now < armedUntil {
            self.armedUntil = nil
            return true
        }
        armedUntil = now.addingTimeInterval(window)
        return false
    }

    mutating func disarm() { armedUntil = nil }

    func label(hasArrived: Bool) -> String {
        hasArrived ? "Done" : armedUntil == nil ? "End" : "End?"
    }
}

/// Where the car was when Report was opened. The hazard is there, not where the car is once a row is tapped.
struct ReportSpot {
    let coordinate: CLLocationCoordinate2D
    let heading: Double?

    static func resolve(opened: ReportSpot?, now: ReportSpot?) -> ReportSpot? { opened ?? now }

    @MainActor
    init?(engine: NavigationEngine) {
        guard let coordinate = engine.currentCoordinate else { return nil }
        self.init(coordinate: coordinate, heading: engine.headingDegrees)
    }

    init(coordinate: CLLocationCoordinate2D, heading: Double?) {
        self.coordinate = coordinate
        self.heading = heading
    }
}

struct NavToast: Equatable {
    let id: Int
    let text: String
    let isFailure: Bool
    var note: String?

    var symbol: String { note ?? (isFailure ? "location.slash.fill" : "checkmark.circle.fill") }
    var seconds: Double { isFailure || note != nil ? 4 : 2 }

    static func voiceStillOff(id: Int) -> NavToast {
        NavToast(id: id, text: "Voice is still off", isFailure: false, note: "speaker.slash.fill")
    }

    static func reported(_ label: String, hasSpot: Bool, id: Int) -> NavToast {
        NavToast(id: id, text: hasSpot ? "\(label) reported" : "No GPS position, not saved", isFailure: !hasSpot)
    }
}

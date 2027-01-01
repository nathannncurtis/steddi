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

/// Weak GPS comes and goes by the second, so its line waits until it is real and then stays long
/// enough to read. A lost signal shows at once.
struct WeakSignalNotice {
    static let waitSeconds: TimeInterval = 3
    static let staySeconds: TimeInterval = 5

    private var weakSince: Date?
    private var shownSince: Date?

    /// What the screen should say, given what the signal is now.
    mutating func state(for now: NavGPS, at time: Date) -> NavGPS {
        switch now {
        case .weak:
            let since = weakSince ?? time
            weakSince = since
            guard shownSince != nil || time.timeIntervalSince(since) >= Self.waitSeconds else { return .ok }
            shownSince = shownSince ?? time
            return .weak
        case .ok:
            weakSince = nil
            if let shownSince, time.timeIntervalSince(shownSince) < Self.staySeconds { return .weak }
            shownSince = nil
            return .ok
        case .waiting, .lost, .off, .imprecise:
            self = WeakSignalNotice()
            return now
        }
    }
}

/// One moment of a drive, copied out of the engine for the screen.
struct NavReadout {
    var instruction = ""
    var symbol = "arrow.up"
    var stepDistance = ""
    /// Meters to the maneuver, when the sign counts down to one.
    var stepMeters: Double?
    var followOn = ""
    var followOnSymbol = ""
    /// Meters between the next maneuver and the one after it, when both are on screen.
    var followOnGap: Double?
    var followOnIsClose = false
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
    /// When the speed was measured.
    var measuredAt: Date?

    init() {}

    @MainActor
    init(engine: NavigationEngine, session: GuidanceStatus?) {
        instruction = engine.instruction
        symbol = NavigationAttributes.shownSymbol(engine.maneuverType)
        stepDistance = engine.stepDistance
        stepMeters = engine.stepDistance.isEmpty ? nil : engine.stepDistanceRaw
        followOn = engine.followOnInstruction
        followOnSymbol = NavigationAttributes.shownSymbol(engine.followOnManeuverSymbol)
        followOnGap = NavDisplay.followOnGap(
            instruction: engine.instruction, followOn: engine.followOnInstruction, upcoming: engine.upcomingManeuvers
        )
        followOnIsClose = engine.followOnIsClose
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
        measuredAt = engine.navPose?.fixTimestamp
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
    /// Set when the two turns are so close that the second needs to be seen along with the first.
    var close: Close?

    struct Close: Equatable {
        var distance: String
        var action: String
    }
}

struct NavBanner: Equatable {
    var symbol: String
    var headline: String
    var title = ""
    var road: String?
    var toward: String?
    /// Which side of the road the destination is on.
    var side: String?
    var notice: String?
    var noticeSymbol = "location.slash.fill"
    var isDimmed = false
    var next: NavNextTurn?
    var spoken = ""

    /// The line under the wording.
    var detail: String? { toward.map { "toward \($0)" } ?? side }
    /// Changes when the sign is about something else, not with the distance.
    var turnKey: String { "\(symbol)|\(title)" }
}

struct NavTrip: Equatable {
    var value: String
    var unit: String
    var distance: String
    var arrival: String
    var spoken: String

    /// "6:20 PM" and "(7:20 there)", for where both do not fit on one line.
    var arrivalHere: String { arrival.range(of: " (").map { String(arrival[..<$0.lowerBound]) } ?? arrival }
    var arrivalThere: String { arrival.range(of: " (").map { "(\(arrival[$0.upperBound...])" } ?? "" }
}

/// What the card above the bottom bar warns about.
enum NavAhead {
    case camera(SpeedCameraAlert)
    case condition(RoadConditionSnapshot, meters: Double)
    /// The driver's own report, just saved, which can still be taken back.
    case saved(SpeedCameraAlert)

    var id: String {
        switch self {
        case .camera(let alert): return alert.alertID
        case .condition(let condition, _): return "condition-\(condition.id.uuidString)"
        case .saved(let alert): return "saved-\(alert.alertID)"
        }
    }

    var isSaved: Bool {
        if case .saved = self { return true }
        return false
    }

    var icon: String {
        switch self {
        case .camera(let alert), .saved(let alert): return alert.kind.icon
        case .condition(let condition, _): return condition.kind.icon
        }
    }

    var color: Color {
        switch self {
        case .camera(let alert), .saved(let alert): return alert.kind.color
        case .condition(let condition, _): return condition.kind.color
        }
    }

    /// For picking a readable color on `color`.
    var rgb: RGBColor {
        switch self {
        case .camera(let alert), .saved(let alert): return alert.kind.kindRGB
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

    /// Everything on one line, for the small card.
    var line: String { distance.isEmpty ? title : "\(title), \(distance)" }
}

struct NavUpcomingRow: Identifiable, Equatable {
    let id: Int
    var symbol: String
    var distance: String
    var text: String
    var isArrival: Bool
}

/// How the sign goes from one turn to the next.
enum NavSignChange: Equatable {
    /// The next turn is so close that the driver needs the sign finished now.
    case instant
    case fade
    /// The turn was already in the line under the sign, so it moves up from there.
    case rise

    static let fadeSeconds = 0.2
    static let riseSeconds = 0.35
    static let closeTurnSeconds = 5.0

    static func to(
        _ readout: NavReadout, lastFollowOn: String, allowsMotion: Bool = SteddiMotion.shouldAnimate
    ) -> NavSignChange {
        let speed = (readout.speedMph ?? 0) / 2.23694
        if let meters = readout.stepMeters, meters < speed * closeTurnSeconds { return .instant }
        return allowsMotion && !lastFollowOn.isEmpty && readout.instruction == lastFollowOn ? .rise : .fade
    }

    var animation: Animation? {
        switch self {
        case .instant: return nil
        case .fade: return .easeInOut(duration: Self.fadeSeconds)
        case .rise: return .easeInOut(duration: Self.riseSeconds)
        }
    }

    var transition: AnyTransition {
        switch self {
        case .instant: return .identity
        case .fade: return .opacity
        case .rise: return .asymmetric(insertion: .offset(y: 44).combined(with: .opacity), removal: .opacity)
        }
    }
}

enum NavDisplay {
    /// 50 feet. Closer than this a number says nothing anymore.
    static let nowMeters = 15.24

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
                symbol: NavigationAttributes.arrivalSymbol, headline: "You have arrived", title: place, side: side,
                spoken: spoken(["You have arrived", place, side])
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
        var banner = NavBanner(symbol: readout.symbol, headline: readout.stepDistance)
        banner.title = signText(parts)
        banner.road = parts.road.map { road in parts.exit.map { "Exit \($0), \(road)" } ?? road }
        banner.toward = parts.toward
        banner.notice = gps.notice ?? zoneWarning
        if gps.notice == nil { banner.noticeSymbol = "exclamationmark.triangle.fill" }
        banner.isDimmed = gps.isStale
        if gps == .waiting {
            banner.headline = "Waiting for GPS"
        } else if banner.headline.isEmpty {
            banner.headline = banner.title.isEmpty ? "Starting navigation" : banner.title
            banner.title = ""
        } else if !gps.isStale, let meters = readout.stepMeters, meters < nowMeters {
            banner.headline = "Now"
        }
        banner.next = nextTurn(readout, simplified: simplified, unit: unit)
        banner.spoken = spoken([
            gps.notice, gps == .waiting ? "Waiting for GPS" : readout.stepDistance.isEmpty ? nil : banner.headline,
            readout.instruction, gps.notice == nil ? zoneWarning : nil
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
        let action = signText(parts)
        let gap = readout.followOnGap.map { unit.formatManeuverDistance(meters: $0) }
        let lead = gap.map { "Then in \($0)" } ?? "Then"
        return NavNextTurn(
            symbol: readout.followOnSymbol, text: "\(lead): \(action)", spoken: "\(lead), \(readout.followOn)",
            close: readout.followOnIsClose ? gap.map { NavNextTurn.Close(distance: $0, action: action) } : nil
        )
    }

    /// The exit number comes first, as on the sign over the road.
    static func signText(_ parts: NavInstruction) -> String {
        guard let exit = parts.exit else { return parts.action }
        if parts.action == "Take the exit" { return "Exit \(exit)" }
        if parts.action.hasPrefix("Exit ") { return "Exit \(exit) \(parts.action.dropFirst(5))" }
        return "Exit \(exit), \(SpokenText.midSentence(parts.action))"
    }

    /// The sign already shows the name of the road the car is on.
    static func names(_ road: String, in title: String) -> Bool {
        func words(_ text: String) -> String {
            " " + abbreviated(text.replacingOccurrences(of: ",", with: "")).lowercased() + " "
        }
        return !road.isEmpty && words(title).contains(words(road))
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

    /// One card at a time. A camera goes first when both are close, and a report just made, which
    /// shows only once, goes before a road condition. Cameras still chime while the car rolls on
    /// after arriving, so their card stays until it parks.
    static func ahead(
        camera: SpeedCameraAlert?, condition: RoadConditionSnapshot?, position: CLLocationCoordinate2D?,
        saved: SpeedCameraAlert? = nil, hasArrived: Bool = false, isParked: Bool = false
    ) -> NavAhead? {
        if let camera, !isParked { return .camera(camera) }
        guard !hasArrived else { return nil }
        if let saved { return .saved(saved) }
        guard let condition, let position else { return nil }
        return .condition(
            condition, meters: RouteGeometry.haversineDistance(from: position, to: condition.coordinate)
        )
    }

    static func aheadCard(_ ahead: NavAhead, hasRerouteCard: Bool, unit: MeasurementUnit = .current) -> NavAheadCard {
        switch ahead {
        case .camera(let alert):
            return cameraCard(alert, hasRerouteCard: hasRerouteCard, unit: unit)
        case .saved(let alert):
            let title = savedText(alert.kind)
            return NavAheadCard(
                title: title, distance: "", isCompact: hasRerouteCard, canDismiss: !hasRerouteCard, spoken: title
            )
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

    static func savedText(_ kind: CameraReportKind) -> String {
        guard kind == .mobileSpeedTrap else { return "\(kind.spokenName) saved" }
        return "\(kind.spokenName) saved for \(Int(CameraReportDecay.mobileTrapExpiryHours)) hours"
    }

    static func cameraCard(
        _ alert: SpeedCameraAlert, hasRerouteCard: Bool, unit: MeasurementUnit = .current
    ) -> NavAheadCard {
        let distance = unit.formatManeuverDistance(meters: alert.distanceMeters)
        let isCompact = hasRerouteCard || alert.alertClass == .iconOnly
        return NavAheadCard(
            title: "\(alert.name) ahead",
            distance: distance,
            isCompact: isCompact,
            canDismiss: !hasRerouteCard && reportID(alertID: alert.alertID) != nil,
            spoken: "\(alert.name) ahead, \(distance)"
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
    /// At low limits a share is under 2 mph, and the color would come and go with the pedal.
    private static let leastSlackMph = 2.0

    /// Slowing for a lower limit takes a while, and the driver sees the new number at once.
    static let slowingSeconds: TimeInterval = 8
    static let slowingSecondsToLowLimit: TimeInterval = 4
    static let lowLimitMph = 25.0
    static let reactionSeconds: TimeInterval = 3
    static let slowingMph = 2.0

    private struct Reading: Equatable {
        let time: Date
        let speed: Double
    }

    private struct Drop: Equatable {
        let time: Date
        let seconds: TimeInterval
        var slowest: Double
    }

    private(set) var level = Level.none
    private var limit: Double?
    /// The last few seconds of speed, oldest first.
    private var readings: [Reading] = []
    /// Set while the driver may still be slowing down for a limit that just went down.
    private var drop: Drop?

    mutating func update(speedMph: Double, limitMph: Double?, isEstimated: Bool, at time: Date = Date()) {
        guard let limitMph, limitMph > 0, !isEstimated else {
            self = SpeedWarning()
            return
        }
        note(speedMph, at: time)
        if limit != limitMph {
            let hasDropped = limit.map { limitMph < $0 } ?? false
            limit = limitMph
            if !hasDropped {
                drop = nil
                level = .none
            } else if level != .wellOver {
                drop = Drop(
                    time: time,
                    seconds: limitMph <= Self.lowLimitMph ? Self.slowingSecondsToLowLimit : Self.slowingSeconds,
                    slowest: speedMph
                )
                level = .none
            }
        }
        let share = speedMph / limitMph
        let over = Self.overShare - (level == .none ? 0 : max(Self.slack, Self.leastSlackMph / limitMph))
        let wellOver = Self.wellOverShare - (level == .wellOver ? Self.slack : 0)
        let waits = isStillSlowing(speedMph, at: time)
        level = share >= wellOver && !waits ? .wellOver : share >= over ? .over : .none
    }

    private mutating func note(_ speed: Double, at time: Date) {
        if let last = readings.last, time < last.time { readings = [] }
        readings.append(Reading(time: time, speed: speed))
        while readings.count > 1, time.timeIntervalSince(readings[1].time) >= Self.reactionSeconds {
            readings.removeFirst()
        }
    }

    private mutating func isStillSlowing(_ speed: Double, at time: Date) -> Bool {
        guard var current = drop else { return false }
        current.slowest = min(current.slowest, speed)
        let elapsed = time.timeIntervalSince(current.time)
        let hasSlowed = (readings.first?.speed ?? speed) - speed >= Self.slowingMph
        let isStill = elapsed < current.seconds && speed - current.slowest < Self.slowingMph
            && (elapsed < Self.reactionSeconds || hasSlowed)
        drop = isStill ? current : nil
        return isStill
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
            gauge: known.flatMap { speed in readout.limitMph.map { min(1, max(0, speed) / max(1, $0 * 1.3)) } } ?? 0,
            spoken: NavDisplay.spoken([
                isLost ? "No GPS" : speed.map { "Current speed \($0) \(unitName)" } ?? "Current speed not known",
                limitValue.map { "\(readout.limitIsEstimated ? "Estimated speed limit" : "Speed limit") \($0)" },
                level == .none ? nil : level == .over ? "Over the limit" : "Well over the limit"
            ])
        )
    }
}

/// The first tap asks, a second within the window ends the drive. After arrival one tap is enough.
struct EndConfirmation: Equatable {
    static let window: TimeInterval = 4
    /// VoiceOver needs time to read the question.
    static let spokenWindow: TimeInterval = 10
    /// A second touch this soon is the first one bouncing, not an answer.
    static let bounceSeconds: TimeInterval = 0.4

    private(set) var armedUntil: Date?
    private var askedAt: Date?

    /// True when the drive should end now.
    mutating func tap(at now: Date, hasArrived: Bool, window: TimeInterval = EndConfirmation.window) -> Bool {
        if hasArrived { return true }
        if let armedUntil, now < armedUntil {
            if let askedAt, now.timeIntervalSince(askedAt) < Self.bounceSeconds { return false }
            self.armedUntil = nil
            return true
        }
        armedUntil = now.addingTimeInterval(window)
        askedAt = now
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
        // With weak GPS the position is a guess, and a report outlives it.
        guard !engine.isGPSWeak, let coordinate = engine.currentCoordinate else { return nil }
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

    static func notSaved(hasSpot: Bool, id: Int) -> NavToast {
        NavToast(id: id, text: hasSpot ? "Report not saved" : "No GPS position, not saved", isFailure: true)
    }
}

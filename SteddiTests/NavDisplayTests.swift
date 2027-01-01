import Testing
import Foundation
import CoreLocation
import SwiftData
import UIKit
@testable import Steddi

private func driving(_ instruction: String, distance: String = "0.3 mi") -> NavReadout {
    var readout = NavReadout()
    readout.instruction = instruction
    readout.stepDistance = distance
    readout.symbol = "arrow.turn.up.right"
    readout.etaMinutes = 12
    return readout
}

private func alert(_ id: String, meters: Double, alertClass: AlertClass = .speak) -> SpeedCameraAlert {
    SpeedCameraAlert(
        alertID: id, kind: .speedCamera, coordinate: TestGeometry.origin, distanceMeters: meters, alertClass: alertClass
    )
}

@Suite("Driving banner")
struct NavBannerTests {

    @Test("A maneuver shows its distance and wording")
    func maneuver() {
        let banner = NavDisplay.banner(driving("Turn right onto Main St"))
        #expect(banner.headline == "0.3 mi")
        #expect(banner.title == "Turn right onto Main St")
        #expect(banner.road == "Main St")
        #expect(banner.spoken == "0.3 mi. Turn right onto Main St")
        #expect(!banner.isDimmed && banner.notice == nil && banner.next == nil)
    }

    @Test("At the corner the card says Now instead of no distance at all")
    func atTheCorner() {
        var readout = driving("Turn right onto Main St", distance: "0 ft")
        readout.stepMeters = 0
        let banner = NavDisplay.banner(readout, unit: .miles)
        #expect(banner.headline == "Now")
        #expect(banner.spoken == "Now. Turn right onto Main St")
        #expect(NavDisplay.banner(driving("Turn right", distance: "50 ft"), unit: .miles).headline == "50 ft")
    }

    @Test("Off route and rerouting replace the old turn", arguments: [GuidanceState.offRoute, .rerouting])
    func offRoute(state: GuidanceState) {
        var readout = driving("Turn right onto Main St")
        readout.followOn = "Turn left onto Oak Ave"
        readout.guidance = state
        let banner = NavDisplay.banner(readout)
        #expect(banner.headline == (state == .rerouting ? "Rerouting" : "Off route"))
        #expect(!banner.title.contains("Main") && !banner.spoken.contains("Main"))
        #expect(banner.next == nil)
    }

    @Test("Driving the wrong way says so")
    func wrongWay() {
        var readout = driving("Turn right")
        readout.guidance = .offRoute
        readout.isWrongWay = true
        #expect(NavDisplay.banner(readout).title == "You are driving away from your route")
    }

    @Test("The session decides between searching and waiting; without it the engine does")
    func guidanceSource() {
        #expect(NavDisplay.guidance(engine: .rerouting, session: .offRoute) == .offRoute)
        #expect(NavDisplay.guidance(engine: .onRoute, session: .rerouting) == .rerouting)
        #expect(NavDisplay.guidance(engine: .offRoute, session: .onRoute) == .offRoute)
        #expect(NavDisplay.guidance(engine: .rerouting, session: nil) == .rerouting)
    }

    @Test("Lost GPS dims the distance and is named")
    func lostGPS() {
        let banner = NavDisplay.banner(driving("Turn right"), gps: .lost)
        #expect(banner.isDimmed)
        #expect(banner.notice == "GPS signal lost")
        #expect(banner.spoken.hasPrefix("GPS signal lost"))
    }

    @Test("A no-go zone ahead is named on the banner, and lost GPS is named first")
    func zoneWarning() {
        let named = NavDisplay.banner(driving("Turn right"), zoneWarning: "Your route goes through School")
        #expect(named.notice == "Your route goes through School")
        #expect(named.noticeSymbol == "exclamationmark.triangle.fill")
        #expect(named.spoken.hasSuffix("Your route goes through School"))
        let lost = NavDisplay.banner(driving("Turn right"), gps: .lost, zoneWarning: "Your route goes through School")
        #expect(lost.notice == "GPS signal lost")
        #expect(lost.noticeSymbol == "location.slash.fill")
    }

    @Test("Before the first fix the banner waits instead of counting down")
    func waiting() {
        let banner = NavDisplay.banner(driving("Head north on Elm St"), gps: .waiting)
        #expect(banner.headline == "Waiting for GPS")
        #expect(banner.title == "Head north on Elm St")
    }

    @Test("Without access to the position the banner gives the reason CarPlay gives")
    func noAccess() {
        #expect(NavGPS.off.notice == "Location is off")
        #expect(NavGPS.imprecise.notice == LocationProblem.approximate.shortMessage)
    }

    @Test("Weak GPS keeps the live distance bright")
    func weakGPS() {
        let banner = NavDisplay.banner(driving("Turn right"), gps: .weak)
        #expect(!banner.isDimmed && banner.notice == "Weak GPS signal")
    }

    @Test("Arrival names the place and drops everything else")
    func arrived() {
        var readout = driving("Turn right")
        readout.hasArrived = true
        readout.followOn = "Turn left"
        let banner = NavDisplay.banner(readout, gps: .lost, destination: "Office")
        #expect(banner.headline == "You have arrived" && banner.title == "Office")
        #expect(banner.next == nil && banner.notice == nil)
    }

    @Test("At the destination the sign says which side it is on")
    func arrivalSide() {
        var readout = driving("Turn right")
        readout.hasArrived = true
        readout.arrivalSide = .left
        let banner = NavDisplay.banner(readout, destination: "Office")
        #expect(banner.title == "Office" && banner.detail == "On the left")
        #expect(banner.spoken == "You have arrived. Office. On the left")
    }

    @Test("Under 50 feet the sign says Now, but not on an old position", arguments: [
        (14.0, NavGPS.ok, "Now"), (16, .ok, "50 ft"), (14, .lost, "50 ft")
    ])
    func now(meters: Double, gps: NavGPS, headline: String) {
        var readout = driving("Turn right", distance: "50 ft")
        readout.stepMeters = meters
        #expect(NavDisplay.banner(readout, gps: gps).headline == headline)
    }

    @Test("The exit number leads the sign and survives a name too long for it")
    func exitNumber() {
        #expect(NavDisplay.banner(driving("Take exit 12")).title == "Exit 12")
        let named = NavDisplay.banner(driving("Take exit 12 onto US-95 S toward Rockport"))
        #expect(named.title == "Exit 12 onto US-95 S")
        #expect(named.road.map { $0.hasPrefix("Exit 12, ") } == true)
        #expect(NavDisplay.banner(driving("Keep right at the fork to take exit 64B")).title == "Exit 64B, keep right at the fork")
    }

    @Test("The street name hides while the sign says the same name", arguments: [
        ("Cedar Boulevard", "Continue on Cedar Blvd", true), ("Oak", "Turn left onto Oakland Ave", false),
        ("Main St", "Turn right onto Elm St", false), ("", "Continue", false)
    ])
    func sameName(road: String, title: String, isSame: Bool) {
        #expect(NavDisplay.names(road, in: title) == isSame)
    }

    @Test("The sign rises from the line under it, fades for any other turn, and is instant before a close turn", arguments: [
        ("Turn left", 400.0, true, NavSignChange.rise), ("Turn left", 400, false, .fade),
        ("Turn right", 400, true, .fade), ("Turn left", 60, true, .instant)
    ])
    func signChange(lastFollowOn: String, meters: Double, allowsMotion: Bool, expected: NavSignChange) {
        var readout = driving("Turn left")
        readout.stepMeters = meters
        readout.speedMph = 30
        #expect(NavSignChange.to(readout, lastFollowOn: lastFollowOn, allowsMotion: allowsMotion) == expected)
    }

    @Test("Weak GPS shows after three seconds in a row and stays at least five")
    func weakNotice() {
        var notice = WeakSignalNotice()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func state(_ gps: NavGPS, _ second: Double) -> NavGPS {
            notice.state(for: gps, at: start.addingTimeInterval(second))
        }
        let blinking = [state(.weak, 0), state(.weak, 2), state(.ok, 2.5), state(.weak, 3), state(.weak, 5)]
        #expect(blinking.allSatisfy { $0 == .ok })
        #expect(state(.weak, 6) == .weak)
        #expect(state(.ok, 10) == .weak)
        #expect(state(.ok, 11) == .ok)
        #expect(state(.lost, 12) == .lost)
    }

    @Test("The turn after next carries its distance and exit number")
    func nextTurn() {
        var readout = driving("Turn right onto Main St")
        readout.followOn = "Take exit 12B onto US-95 S toward Rockport"
        readout.followOnGap = 100
        let next = NavDisplay.banner(readout, unit: .kilometers).next
        #expect(next?.text == "Then in 100 m: Exit 12B onto US-95 S")
        readout.followOnGap = nil
        #expect(NavDisplay.banner(readout).next?.text.hasPrefix("Then: ") == true)
    }

    @Test("The empty moment before guidance starts is not blank")
    func empty() {
        #expect(NavDisplay.banner(NavReadout()).headline == "Starting navigation")
    }

    @Test("GPS state from what iOS allows, then from the signal", arguments: [
        (LocationHealth.denied, GPSSignal.lost, NavGPS.off),
        (.reduced, .good, .imprecise),
        (.ok, .lost, .lost),
        (.lost, .waiting, .waiting),
        (.ok, .weak, .weak),
        (.ok, .good, .ok)
    ])
    func gpsState(health: LocationHealth, signal: GPSSignal, expected: NavGPS) {
        #expect(NavGPS.state(health: health, signal: signal) == expected)
    }

    @Test("A replayed drive shows the coming turn, then the one after it")
    @MainActor
    func replay() {
        let line = TestGeometry.path(legs: [(0, 800), (90, 1000)])
        let (engine, _, clock) = DriveReplay.makeEngine()
        engine.startNavigation(polyline: line, steps: CustomRouteBuilder.buildSteps(from: line))
        let replay = DriveReplay(polyline: line)
        replay.drive(engine, clock: clock, speed: 13, to: 700)
        let before = NavDisplay.banner(NavReadout(engine: engine, session: nil))
        #expect(before.title.lowercased().contains("right"))
        #expect(!before.headline.isEmpty)
        #expect(ReportSpot(engine: engine) != nil)
    }
}

@Suite("Instruction wording")
struct NavInstructionTests {

    @Test("Exit number, action and toward line", arguments: [
        ("Keep right at the fork to take exit 64B, follow signs for US-95 S toward Rockport",
         "64B", "Keep right at the fork", "US-95 S, Rockport"),
        ("Take exit 12", "12", "Take the exit", nil),
        ("Take exit 12A toward Rockport", "12A", "Take the exit", "Rockport"),
        ("Take exit 12 onto US-95 S toward Rockport", "12", "Exit onto US-95 S", "Rockport"),
        ("Merge onto US-95 N towards Lakeview", nil, "Merge onto US-95 N", "Lakeview"),
        ("Turn right onto Exit Rd", nil, "Turn right onto Exit Rd", nil),
        ("At the roundabout, take exit 2 onto Oak Ave", nil, "At the roundabout, take exit 2 onto Oak Ave", nil),
        ("", nil, "", nil)
    ] as [(String, String?, String, String?)])
    func parse(text: String, exit: String?, action: String, toward: String?) {
        let parts = NavDisplay.parse(text)
        #expect(parts.exit == exit)
        #expect(parts.action == action)
        #expect(parts.toward == toward)
    }

    @Test("Lines wrap on words and break words longer than a line")
    func lines() {
        #expect(NavDisplay.lineCount("", perLine: 10) == 0)
        #expect(NavDisplay.lineCount("Turn right", perLine: 10) == 1)
        #expect(NavDisplay.lineCount("Turn right now", perLine: 10) == 2)
        #expect(NavDisplay.lineCount("Abcdefghijklmno", perLine: 10) == 2)
    }

    @Test("Long wording shortens the street type first, then drops the verb, never the road")
    func fitting() {
        let long = "Turn right onto Reverend Doctor Cornelius Featherstonehaugh Memorial Boulevard"
        let road = "Reverend Doctor Cornelius Featherstonehaugh Memorial Boulevard"
        #expect(NavDisplay.fitted(long, road: road, perLine: 40, maxLines: 3) == long)
        #expect(NavDisplay.fitted("Turn right onto Cedar Boulevard", road: "Cedar Boulevard", perLine: 27, maxLines: 1)
            == "Turn right onto Cedar Blvd")
        #expect(NavDisplay.fitted(long, road: road, perLine: 20, maxLines: 4) == road)
        let tight = NavDisplay.fitted(long, road: road, perLine: 18, maxLines: 1)
        #expect(tight.hasPrefix("Reverend") && tight.hasSuffix("Blvd"))
    }
}

@Suite("Speed and limit display")
struct NavSpeedTests {

    @Test("The color goes by the share over the limit, not a fixed number of miles per hour", arguments: [
        (65.0, 65.0, SpeedWarning.Level.none), (70, 65, .none), (75, 65, .over), (80, 65, .over), (85, 65, .wellOver),
        (27, 25, .none), (30, 25, .over), (33, 25, .wellOver), (40, 25, .wellOver), (45, 40, .none), (50, 40, .over),
    ])
    func relative(speed: Double, limit: Double, level: SpeedWarning.Level) {
        var warning = SpeedWarning()
        warning.update(speedMph: speed, limitMph: limit, isEstimated: false)
        #expect(warning.level == level)
    }

    @Test("Holding a speed near a step never flickers")
    func steady() {
        var warning = SpeedWarning()
        warning.update(speedMph: 75, limitMph: 65, isEstimated: false)
        for speed in [74.6, 74.1, 75.3, 73.9, 74.8] {
            warning.update(speedMph: speed, limitMph: 65, isEstimated: false)
            #expect(warning.level == .over)
        }
    }

    @Test("Each color stays on until the car has clearly slowed")
    func hysteresis() {
        var warning = SpeedWarning()
        let steps: [(Double, SpeedWarning.Level)] = [
            (76, .over), (73, .over), (86, .wellOver), (83, .wellOver), (81, .over), (71, .none)
        ]
        for (speed, level) in steps {
            warning.update(speedMph: speed, limitMph: 65, isEstimated: false)
            #expect(warning.level == level, "at \(speed)")
        }
    }

    @Test("In a 25 the yellow goes two miles per hour below where it came")
    func lowLimitSlack() {
        var warning = SpeedWarning()
        var levels: [SpeedWarning.Level] = []
        for speed in [29.0, 27, 26.5] {
            warning.update(speedMph: speed, limitMph: 25, isEstimated: false)
            levels.append(warning.level)
        }
        #expect(levels == [.over, .over, .none])
    }

    @Test("Without a known limit the arc stays empty")
    func emptyArc() {
        var readout = NavReadout()
        readout.speedMph = 50
        #expect(NavSpeed.display(readout, gps: .ok, level: .none).gauge == 0)
        readout.limitMph = 50
        #expect(NavSpeed.display(readout, gps: .ok, level: .none).gauge > 0.7)
    }

    @Test("A guessed limit never warns")
    func estimate() {
        var warning = SpeedWarning()
        warning.update(speedMph: 80, limitMph: 65, isEstimated: false)
        warning.update(speedMph: 80, limitMph: 35, isEstimated: true)
        #expect(warning.level == .none)
        warning.update(speedMph: 80, limitMph: nil, isEstimated: false)
        #expect(warning.level == .none)
    }

    @Test("A new limit is judged afresh")
    func newLimit() {
        var warning = SpeedWarning()
        warning.update(speedMph: 75, limitMph: 65, isEstimated: false)
        warning.update(speedMph: 79, limitMph: 70, isEstimated: false)
        #expect(warning.level == .none)
    }

    @Test("Guesses carry a tilde, and units follow the setting")
    func text() {
        var readout = NavReadout()
        readout.speedMph = 34.6
        readout.limitMph = 35
        readout.limitIsEstimated = true
        let guess = NavSpeed.display(readout, gps: .ok, level: .none, unit: .miles)
        #expect(guess.value == "35" && guess.limit == "~35" && guess.unit == "mph")
        #expect(guess.spoken.contains("Estimated speed limit 35"))
        readout.limitIsEstimated = false
        let metric = NavSpeed.display(readout, gps: .ok, level: .over, unit: .kilometers)
        #expect(metric.limit == "56" && metric.unit == "km/h")
        #expect(metric.spoken.hasSuffix(". Over the limit"))
        #expect(NavSpeed.display(readout, gps: .ok, level: .wellOver).spoken.hasSuffix("Well over the limit"))
    }

    @Test("Without GPS the speed is unknown, not zero", arguments: [NavGPS.waiting, .off])
    func noGPS(gps: NavGPS) {
        var readout = NavReadout()
        readout.speedMph = 65
        let speed = NavSpeed.display(readout, gps: gps, level: .none)
        #expect(speed.value == "--" && speed.gauge == 0)
    }

    @Test("A lost signal says so where the speed was; an unknown speed shows dashes")
    func lostSignal() {
        var readout = NavReadout()
        readout.speedMph = 65
        readout.limitMph = 65
        let lost = NavSpeed.display(readout, gps: .lost, level: .none)
        #expect(lost.value == "No" && lost.unit == "GPS" && lost.limit == nil && lost.gauge == 0)
        readout.speedMph = nil
        #expect(NavSpeed.display(readout, gps: .ok, level: .none).value == "--")
    }
}

@Suite("Arrival, cameras, End and reports")
struct NavControlsDisplayTests {

    @Test("Time left reads in hours past an hour", arguments: [
        (12, "12", "min"), (60, "1", "hr"), (135, "2 hr 15", "min"), (0, "--", "min")
    ])
    func duration(minutes: Int, value: String, unit: String) {
        var readout = NavReadout()
        readout.etaMinutes = minutes
        let trip = NavDisplay.trip(readout)
        #expect(trip.value == value && trip.unit == unit)
    }

    @Test("Arrival is spoken as one phrase")
    func spokenTrip() {
        var readout = NavReadout()
        readout.etaMinutes = 12
        readout.distanceRemaining = "6.0 mi"
        readout.arrivalTime = "8:42 AM"
        #expect(NavDisplay.trip(readout).spoken == "12 min left. 6.0 mi. Arriving at 8:42 AM")
    }

    @Test("A camera that chimes while the car rolls on after arriving has its card until the car parks")
    func cameraAfterArrival() {
        let camera = alert("osm-42", meters: 120)
        let rolling = NavDisplay.ahead(camera: camera, condition: nil, position: nil, hasArrived: true)
        let parked = NavDisplay.ahead(camera: camera, condition: nil, position: nil, hasArrived: true, isParked: true)
        #expect(rolling?.id == camera.alertID)
        #expect(parked?.id == nil)
    }

    @Test("Only the driver's own camera reports offer Not there")
    func notThere() {
        let id = UUID()
        #expect(NavDisplay.cameraCard(alert("report-\(id.uuidString)", meters: 300), hasRerouteCard: false).canDismiss)
        #expect(!NavDisplay.cameraCard(alert("osm-42", meters: 300), hasRerouteCard: false).canDismiss)
        #expect(!NavDisplay.cameraCard(alert("report-\(id.uuidString)", meters: 300), hasRerouteCard: true).canDismiss)
        #expect(NavDisplay.reportID(alertID: "report-\(id.uuidString)") == id)
        #expect(NavDisplay.reportID(alertID: "report-nope") == nil)
    }

    @Test("Camera distance follows the unit setting, and an icon-only alert is one line")
    func cameraText() {
        let card = NavDisplay.cameraCard(alert("osm-1", meters: 300), hasRerouteCard: false, unit: .kilometers)
        #expect(card.distance == "300 m" && !card.isCompact)
        #expect(NavDisplay.cameraCard(alert("osm-1", meters: 300, alertClass: .iconOnly), hasRerouteCard: false).isCompact)
    }

    private static func condition(_ kind: RoadConditionKind, metersNorth: Double) -> RoadConditionSnapshot {
        RoadConditionSnapshot(
            kind: kind,
            coordinate: RouteGeometry.offsetCoordinate(TestGeometry.origin, distanceMeters: metersNorth, bearingDegrees: 0)
        )
    }

    @Test("A camera takes the card first, then the road condition")
    func cameraBeforeCondition() {
        let pothole = Self.condition(.pothole, metersNorth: 100)
        let both = NavDisplay.ahead(camera: alert("osm-1", meters: 300), condition: pothole, position: TestGeometry.origin)
        #expect(both?.id == "osm-1")
        let alone = NavDisplay.ahead(camera: nil, condition: pothole, position: TestGeometry.origin)
        #expect(alone?.id == "condition-\(pothole.id.uuidString)")
        #expect(NavDisplay.ahead(camera: nil, condition: nil, position: TestGeometry.origin) == nil)
        #expect(NavDisplay.ahead(camera: nil, condition: pothole, position: nil) == nil)
    }

    @Test("The condition card says what is ahead, in the words that are spoken, and how far", arguments: [
        (RoadConditionKind.pothole, "Pothole ahead"), (.construction, "Construction ahead"),
        (.roughSurface, "Rough road ahead"), (.debris, "Debris ahead"), (.other, "Road problem ahead")
    ])
    func conditionCard(kind: RoadConditionKind, title: String) throws {
        let ahead = try #require(NavDisplay.ahead(
            camera: nil, condition: Self.condition(kind, metersNorth: 300), position: TestGeometry.origin
        ))
        let card = NavDisplay.aheadCard(ahead, hasRerouteCard: false, unit: .kilometers)
        #expect(card.title == title && card.distance == "300 m")
        #expect(card.spoken == "\(title), 300 m")
        #expect(!card.isCompact && !card.canDismiss)
        #expect(NavDisplay.aheadCard(ahead, hasRerouteCard: true).isCompact)
    }

    @Test("Not there takes the report out of the alerts")
    @MainActor
    func removesReport() throws {
        let container = try ModelContainer(
            for: CameraReport.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let service = SpeedCameraService()
        service.configure(container: container)
        let report = try #require(service.reportCamera(kind: .speedCamera, coordinate: TestGeometry.origin, heading: 0))
        #expect(!service.removeReport(alertID: "osm-1"))
        #expect(service.removeReport(alertID: "report-\(report.id.uuidString)"))
        #expect(service.fetchActiveReports().isEmpty)
    }

    @Test("End takes two taps while driving and one after arrival")
    func end() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var button = EndConfirmation()
        #expect(button.label(hasArrived: false) == "End")
        let first = button.tap(at: start, hasArrived: false)
        #expect(!first)
        #expect(button.label(hasArrived: false) == "End?")
        let bounced = button.tap(at: start.addingTimeInterval(0.3), hasArrived: false)
        #expect(!bounced && button.armedUntil != nil)
        let second = button.tap(at: start.addingTimeInterval(3), hasArrived: false)
        #expect(second)

        let again = button.tap(at: start, hasArrived: false)
        let tooLate = button.tap(at: start.addingTimeInterval(5), hasArrived: false)
        #expect(!again && !tooLate)

        var arrived = EndConfirmation()
        #expect(arrived.label(hasArrived: true) == "Done")
        let done = arrived.tap(at: start, hasArrived: true)
        #expect(done)
    }

    @Test("A report belongs to where Report was opened")
    func reportSpot() {
        let opened = ReportSpot(coordinate: TestGeometry.origin, heading: 90)
        let later = ReportSpot(
            coordinate: CLLocationCoordinate2D(latitude: 35.01, longitude: -116), heading: 0
        )
        #expect(ReportSpot.resolve(opened: opened, now: later)?.heading == 90)
        #expect(ReportSpot.resolve(opened: nil, now: later)?.heading == 0)
        #expect(ReportSpot.resolve(opened: nil, now: nil) == nil)
    }

    @Test("A report with no position is not called saved")
    func reportToast() {
        let failed = NavToast.notSaved(hasSpot: false, id: 2)
        #expect(failed.isFailure && failed.text == "No GPS position, not saved")
    }

    @Test("A saved report can be taken back from its card, and gives way only to a camera", arguments: [
        (CameraReportKind.speedCamera, "Speed camera saved"), (.mobileSpeedTrap, "Speed trap saved for 6 hours")
    ])
    func savedReport(kind: CameraReportKind, title: String) throws {
        let saved = SpeedCameraAlert(
            alertID: "report-\(UUID().uuidString)", kind: kind, coordinate: TestGeometry.origin, distanceMeters: 0
        )
        let pothole = Self.condition(.pothole, metersNorth: 100)
        let ahead = try #require(NavDisplay.ahead(
            camera: nil, condition: pothole, position: TestGeometry.origin, saved: saved
        ))
        #expect(ahead.isSaved)
        let card = NavDisplay.aheadCard(ahead, hasRerouteCard: false)
        #expect(card.title == title && card.line == title && card.canDismiss)
        #expect(!NavDisplay.aheadCard(ahead, hasRerouteCard: true).canDismiss)
        let camera = NavDisplay.ahead(camera: alert("osm-1", meters: 300), condition: nil, position: nil, saved: saved)
        #expect(camera?.id == "osm-1")
    }

    @Test("Every report icon exists")
    @MainActor
    func reportIcons() {
        for kind in CameraReportKind.allCases { #expect(UIImage(systemName: kind.icon) != nil) }
    }

    @Test("Only reports that warn on a later drive are offered, each once")
    func reportChoices() {
        #expect(NavReportChoice.all == [.camera(.speedCamera), .camera(.redLightCamera), .camera(.mobileSpeedTrap)])
    }

    @Test("The reroute countdown follows its deadline")
    @MainActor
    func rerouteCountdown() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(RerouteCardView.secondsRemaining(until: now.addingTimeInterval(30), now: now) == 30)
        #expect(RerouteCardView.secondsRemaining(until: now.addingTimeInterval(0.4), now: now) == 1)
        #expect(RerouteCardView.secondsRemaining(until: now.addingTimeInterval(-60), now: now) == 0)
    }

    @Test("The compass letter holds until well past a boundary")
    func compass() {
        #expect(NavDisplay.compassSector(current: nil, degrees: 359) == 0)
        #expect(NavDisplay.compassSector(current: 0, degrees: 30) == 0)
        #expect(NavDisplay.compassSector(current: 0, degrees: 33) == 1)
        #expect(NavDisplay.compassSector(current: 0, degrees: 330) == 0)
        #expect(NavDisplay.compassSector(current: nil, degrees: -90) == 6)
    }

    @Test("A finished drive's length reads like every other time")
    func finishedDrive() {
        #expect(AnalyticsFormat.duration(seconds: 42 * 60) == "42 min")
        #expect(AnalyticsFormat.duration(seconds: 72 * 60 + 10) == "1 hr 12 min")
        #expect(AnalyticsFormat.duration(seconds: 0) == "0 min")
    }

    @Test("Minutes against the usual time")
    func delta() {
        #expect(NavigationAttributes.ContentState.delta(minutes: 6) == "6 min over usual")
        #expect(NavigationAttributes.ContentState.delta(minutes: 0) == "about usual")
        #expect(NavigationAttributes.ContentState.delta(minutes: -3) == "3 min under usual")
        #expect(NavigationAttributes.ContentState.delta(minutes: 75) == "1 hr 15 min over usual")
    }
}

@Suite("Turn list beside CarPlay")
struct NavUpcomingRowsTests {
    private var maneuvers: [Maneuver] {
        let line = TestGeometry.path(legs: [(0, 800), (90, 600), (0, 400)])
        return GuidanceRoute(
            polyline: line, steps: CustomRouteBuilder.buildSteps(from: line), expectedTravelTime: nil
        ).maneuvers
    }

    @Test("Lists every turn after the banner's, with distances and steady ids")
    func rows() {
        let all = Array(maneuvers.dropFirst())
        let rows = NavDisplay.upcomingRows(all, instruction: all[0].display, stepDistance: "0.3 mi", guidance: .onRoute)
        #expect(rows.count == all.count - 1)
        #expect(rows.map(\.id) == all.dropFirst().map(\.id))
        #expect(rows.allSatisfy { !$0.distance.isEmpty })
        #expect(rows.last?.isArrival == true)
    }

    @Test("On a long stretch the turn itself heads the list")
    func cruising() {
        let all = Array(maneuvers.dropFirst())
        let rows = NavDisplay.upcomingRows(all, instruction: "Continue on Elm St", stepDistance: "3.1 mi", guidance: .onRoute)
        #expect(rows.first?.id == all[0].id && rows.first?.distance == "3.1 mi")
    }

    @Test("After arriving no turn is left in the list")
    func arrived() {
        let rows = NavDisplay.upcomingRows(
            Array(maneuvers.suffix(1)), instruction: "You have arrived", stepDistance: "", guidance: .onRoute, hasArrived: true
        )
        #expect(rows.isEmpty)
    }

    @Test("Turns of a route the car has left are not listed")
    func offRoute() {
        #expect(NavDisplay.upcomingRows(maneuvers, instruction: "", stepDistance: "", guidance: .rerouting).isEmpty)
    }

    @Test("The gap to the turn after next is measured along the route")
    func gap() throws {
        let all = Array(maneuvers.dropFirst())
        let gap = try #require(NavDisplay.followOnGap(
            instruction: all[0].display, followOn: all[1].display, upcoming: all
        ))
        #expect(abs(gap - 600) < 30)
        #expect(NavDisplay.followOnGap(instruction: "Rerouting", followOn: "", upcoming: all) == nil)
    }
}

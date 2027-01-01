import Testing
import Foundation
import CarPlay
import CoreLocation
import SwiftData
@testable import Steddi

@Suite("CarPlay guidance mapping")
struct CarPlayGuidanceTests {

    private func maneuver(
        _ text: String, kind: ManeuverKind, side: ManeuverSide, id: Int = 1, along: Double = 500
    ) -> Maneuver {
        Maneuver(
            id: id, along: along, coordinate: DriveTestRoad.point(east: 500), kind: kind, side: side,
            bearingIn: nil, bearingOut: nil, roadAfter: ManeuverText.roadAfter(text),
            display: text, spoken: text, symbol: ManeuverText.symbol(kind: kind, side: side),
            leadDistance: 500, plannedLeadSeconds: 40
        )
    }

    @Test("A long road name gets shorter versions for narrow cards")
    func instructionVariants() {
        #expect(CarPlayGuidance.instructions(for: "Turn left onto Old Mill Road toward Salem") == [
            "Turn left onto Old Mill Road toward Salem",
            "Turn left onto Old Mill Road",
            "Turn left onto Old Mill Rd",
            "Turn left",
        ])
        #expect(CarPlayGuidance.instructions(for: "Arrive at your destination") == ["Arrive at your destination"])
        #expect(CarPlayGuidance.instructions(for: "Your destination is on the right") == [
            "Your destination is on the right",
        ])
        #expect(CarPlayGuidance.abbreviated("Avenue of the Pines") == "Avenue of the Pines")
    }

    @Test("Forks and bears point gently; turns keep the square arrow")
    func symbols() {
        #expect(CarPlayGuidance.symbol(for: maneuver("Keep left", kind: .fork, side: .left)) == "arrow.up.left")
        #expect(CarPlayGuidance.symbol(for: maneuver("Bear right", kind: .bear, side: .right)) == "arrow.up.right")
        #expect(CarPlayGuidance.symbol(for: maneuver("Turn left", kind: .turn, side: .left)) == "arrow.turn.up.left")
    }

    @Test("Far from the next exit the car names the road to stay on, and nothing about the exit")
    func longStretch() {
        let upcoming = [maneuver("Take exit 12", kind: .exit, side: .right, id: 3), maneuver("Turn left", kind: .turn, side: .left, id: 4)]
        let shown = CarPlayGuidance.maneuvers(from: upcoming, cruising: "Continue on Highway 9")
        #expect(shown.count == 1)
        #expect(shown.first?.instructions.first == "Continue on Highway 9")
        #expect(shown.first?.symbol == "arrow.up")
        #expect(shown.first?.isCruise == true)
    }

    @Test("A turn comes with the one after it only when that follows at once")
    func followOn() {
        let first = maneuver("Turn left onto Elm St", kind: .turn, side: .left, id: 1)
        let close = maneuver("Turn right onto Oak St", kind: .turn, side: .right, id: 2, along: 700)
        let far = maneuver("Take exit 12", kind: .exit, side: .right, id: 2, along: 40_000)
        let shown = CarPlayGuidance.maneuvers(from: [first, close], cruising: nil)
        #expect(shown.map(\.id) == [1, 2])
        #expect(shown.map(\.isCruise) == [false, false])
        #expect(shown.first?.leadMeters == 500)
        #expect(shown.first?.leadSeconds == 40)
        #expect(CarPlayGuidance.maneuvers(from: [first, far], cruising: nil).map(\.id) == [1])
        #expect(CarPlayGuidance.maneuvers(from: [], cruising: nil).isEmpty)
    }

    @Test("Rerouting shows only while a route is being fetched")
    func pauseReason() {
        #expect(CarPlayGuidance.pause(engine: .onRoute, session: .rerouting, locationProblem: nil) == nil)
        #expect(CarPlayGuidance.pause(engine: .rerouting, session: .rerouting, locationProblem: nil) == .rerouting)
        #expect(CarPlayGuidance.pause(engine: .rerouting, session: .offRoute, locationProblem: nil) == .offRoute)
        #expect(CarPlayGuidance.pause(engine: .offRoute, session: .onRoute, locationProblem: nil) == .offRoute)
    }

    @Test("Distances follow the app's unit, in the steps the phone uses")
    func displayDistances() {
        #expect(CarPlayGuidance.displayDistance(meters: 100, unit: .miles) == Measurement(value: 350, unit: .feet))
        #expect(CarPlayGuidance.displayDistance(meters: 1_609.34, unit: .miles) == Measurement(value: 1, unit: .miles))
        #expect(CarPlayGuidance.displayDistance(meters: 420, unit: .kilometers) == Measurement(value: 400, unit: .meters))
        #expect(CarPlayGuidance.displayDistance(meters: 12_400, unit: .kilometers).value == 12)
    }

    @Test("Every distance in the car is the number the phone shows", arguments: [40.0, 159, 200, 290, 5_000, 15_450, 90_000])
    func tripDistances(meters: Double) {
        for unit in [MeasurementUnit.miles, .kilometers] {
            let car = CarPlayGuidance.displayDistance(meters: meters, unit: unit)
            let isShort = car.unit == UnitLength.feet || car.unit == UnitLength.meters
            let number = isShort || car.value >= 10 ? "\(Int(car.value))" : String(format: "%.1f", car.value)
            #expect("\(number) \(car.unit.symbol)" == unit.formatNavDistance(meters: meters))
        }
    }

    @Test("The last stretch to the destination counts in steps of 50 feet, then 10")
    func lastStretch() {
        #expect(MeasurementUnit.miles.formatNavDistance(meters: 133.2) == "450 ft")
        #expect(MeasurementUnit.miles.formatNavDistance(meters: 20) == "70 ft")
        #expect(CarPlayGuidance.displayDistance(meters: 133.2, unit: .miles) == Measurement(value: 450, unit: .feet))
    }

    @Test("The car lands on the arrival minute the phone shows, whenever it works it out")
    func arrivalInSync() {
        let minute = Date(timeIntervalSince1970: 1_800_000_000)
        for second in stride(from: 0.0, to: 60, by: 7) {
            for part in stride(from: 1.0, to: 60, by: 9) {
                let now = minute.addingTimeInterval(second)
                let arrival = minute.addingTimeInterval(36 * 60 + part)
                let trip = CarPlayEstimate(
                    meters: 50_000, seconds: arrival.timeIntervalSince(now), unit: .miles, now: now,
                    arrival: arrival
                )
                for delay in [-20.0, 0, 20] {
                    let shown = now.addingTimeInterval(delay + trip.seconds)
                    #expect(floor(shown.timeIntervalSince(minute) / 60) == 36)
                }
                #expect(trip.shown.minutes == 36)
                #expect(NavigationEngine.minutesLeft(until: arrival, now: now) == 36)
            }
        }
    }

    @Test("End asks once in the car, and ignores a tap that was meant for the map arrows")
    func endButton() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var button = CarPlayEndButton()
        func tap(_ seconds: Double, arrived: Bool = false) -> Bool {
            button.tap(at: now.addingTimeInterval(seconds), hasArrived: arrived)
        }
        button.arrowsClosed(at: now)
        let late = tap(1)
        #expect(!late)
        #expect(button.title == "End")
        let first = tap(2)
        #expect(!first)
        #expect(button.title == "End?")
        let second = tap(4)
        #expect(second)

        let again = tap(10)
        #expect(!again)
        button.disarm()
        #expect(button.title == "End")
        let arrived = tap(20, arrived: true)
        #expect(arrived)
    }

    @Test("The buttons that start a drive hide only on the move, and come back at a stop")
    func idleBar() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var bar = CarPlayIdleBar()
        func drive(_ mph: Double, _ seconds: ClosedRange<Int>) {
            for second in seconds { bar.update(mph: mph, at: now.addingTimeInterval(Double(second))) }
        }
        drive(0, 0...100)
        #expect(!bar.hides)
        drive(25, 101...130)
        #expect(!bar.hides)
        drive(25, 131...131)
        #expect(bar.hides)
        drive(10, 132...200)
        #expect(bar.hides)
        drive(0, 201...205)
        #expect(bar.hides)
        drive(0, 206...206)
        #expect(!bar.hides)
        drive(25, 207...210)
        #expect(!bar.hides)
    }

    @Test("A failed start says why: trying again is offered only for a real wait")
    @MainActor
    func startFailures() {
        func text(_ access: LocationProblem?) -> String? {
            CarPlayBrowser.messages(for: .noLocation, name: "Work", access: access).first
        }
        #expect(text(.off) == LocationProblem.off.message)
        #expect(text(.notAsked) == LocationProblem.notAsked.message)
        #expect(text(nil) == LocationProblem.waiting.message)
        let noRoute = CarPlayBrowser.messages(for: .noRoute(.noRoadsHere, .offline, to: "Library"), name: "Work", access: nil)
        #expect(noRoute.last == "No route to Library. Try again later.")
        #expect(noRoute.count == 2)
    }

    @Test("A position from before the last stop does not pick the direction")
    @MainActor
    func oldPosition() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let fix = DriveTestRoad.fix(east: 0, at: now)
        #expect(CarPlayBrowser.recent(fix, now: now.addingTimeInterval(60)) != nil)
        #expect(CarPlayBrowser.recent(fix, now: now.addingTimeInterval(600)) == nil)
    }

    @Test("A trip can be made on this version of iOS, and it carries the destination's name")
    @MainActor
    func tripName() {
        let place = CLLocationCoordinate2D(latitude: 38.8895, longitude: -77.0353)
        #expect(CarPlayScreen.trip(to: "Work", at: place, choices: []).destination.name == "Work")
        #expect(CarPlayScreen.trip(to: "Work", at: nil, choices: []).routeChoices.isEmpty)
    }

    @Test("An estimated limit is marked, a posted one is not")
    func limits() {
        #expect(CarPlayGuidance.limitText(mph: 35, isEstimated: true, unit: .miles) == "~35 mph")
        #expect(CarPlayGuidance.limitText(mph: 35, isEstimated: false, unit: .miles) == "35 mph")
        #expect(CarPlayGuidance.limitText(mph: nil, isEstimated: true, unit: .miles) == nil)
    }

    @Test("A camera panel says ahead, has a short version, and leaves the limit out for a red light camera")
    @MainActor
    func cameraWords() {
        func text(_ kind: CameraReportKind) -> (titles: [String], subtitles: [String]) {
            CarPlayScreen.text(for: CarPlayGuidance.cameraAlert(
                SpeedCameraAlert(
                    alertID: "osm-1", kind: kind, coordinate: DriveTestRoad.point(east: 0), distanceMeters: 644
                ),
                limit: "35 mph", unit: .miles
            ))
        }
        let speed = text(.speedCamera)
        #expect(speed.titles == ["Speed camera ahead", "Speed camera"])
        #expect(speed.subtitles == ["In 0.4 mi, limit 35 mph", "In 0.4 mi"])
        #expect(text(.redLightCamera).subtitles.allSatisfy { !$0.contains("limit") })
    }

    @Test("Off the route, the turn card says what to do")
    func offRouteWords() {
        #expect(CarPlayPause.offRoute.explanation == "Off route. Follow the road for now")
        #expect(CarPlayPause.rerouting.explanation == "Rerouting")
    }

    @Test("Looking up slides the map down; looking right slides it left")
    @MainActor
    func panDirections() {
        let size = CGSize(width: 800, height: 400)
        #expect(CarPlayScreen.translation(.up, size: size, fraction: 0.5) == CGPoint(x: 0, y: 200))
        #expect(CarPlayScreen.translation(.right, size: size, fraction: 0.25) == CGPoint(x: -200, y: 0))
    }

    @Test("Turn arrows stay readable on a light card for every accent")
    @MainActor
    func arrowContrast() {
        for accent in SteddiTheme.AccentOption.allCases {
            let color = CarPlayScreen.readableOnWhite(accent.rgb)
            #expect(ContrastRatio.ratio(color, RGBColor(1, 1, 1)) >= ContrastRatio.aaLarge)
            #expect(ContrastRatio.ratio(accent.rgb, CarPlayScreen.cardColor) >= ContrastRatio.aaLarge)
        }
    }

    @Test("Every distance the car gets is already in the driver's unit")
    @MainActor
    func estimateUnits() {
        let turn = CarPlayEstimate(meters: 61, seconds: 10, unit: .miles, now: Date())
        #expect(CarPlayScreen.estimates(turn).distanceRemaining == Measurement(value: 200, unit: .feet))
        let trip = CarPlayEstimate(meters: 32_186.8, seconds: 1_800, unit: .miles, now: Date())
        #expect(CarPlayScreen.estimates(trip).distanceRemaining == Measurement(value: 20, unit: .miles))
    }

    @Test("The speed follows the distance on the arrival card, and the distance stays true")
    @MainActor
    func speedOnTheCard() {
        let trip = CarPlayEstimate(meters: 32_186.8, seconds: 1_800, unit: .miles, now: Date())
        let speed = CarPlaySpeed(mph: 62, unit: .miles)
        let sent = CarPlayScreen.estimates(trip, speed: speed)
        if #available(iOS 27.0, *) {
            #expect(sent.distanceRemaining.unit.symbol == "mi · 62 mph")
        } else {
            #expect(sent.distanceRemaining.unit.symbol == "mi")
        }
        #expect(abs(sent.distanceRemaining.converted(to: .meters).value - 32_186.8) < 1)
        #expect(sent.timeRemaining == 1_800)
    }
}

@Suite("CarPlay commute rows")
@MainActor
struct CarPlayCommuteRowTests {

    private func makeCommute() throws -> (ModelContainer, Commute) {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: ModelStoreLocator.schema, configurations: [configuration])
        let home = DriveTestRoad.point(east: 0)
        let work = DriveTestRoad.point(east: 10_000)
        let commute = Commute(
            name: "Office",
            origin: PinnedLocation(name: "Home", latitude: home.latitude, longitude: home.longitude),
            destination: PinnedLocation(name: "Work", latitude: work.latitude, longitude: work.longitude)
        )
        container.mainContext.insert(commute)
        return (container, commute)
    }

    private func location(east: Double) -> CLLocation {
        DriveTestRoad.fix(east: east, speed: 0, at: Date())
    }

    @Test("Leaving work: the row says it goes home and starts that way")
    func goesHome() throws {
        let (container, commute) = try makeCommute()
        defer { withExtendedLifetime(container) {} }
        let row = CarPlayCommuteRow(commute: commute, location: location(east: 10_000), now: Date())
        #expect(row.tap == .start(.destinationToOrigin))
        #expect(row.detail == "Work \u{2192} Home")
    }

    @Test("A long usual time reads in hours and minutes")
    func longUsualTime() throws {
        let (container, commute) = try makeCommute()
        defer { withExtendedLifetime(container) {} }
        commute.routes = [Route(
            rank: 0, encodedPolyline: "", typicalDurationSeconds: 95 * 60, direction: .originToDestination
        )]
        let row = CarPlayCommuteRow(commute: commute, location: location(east: 0), now: Date())
        #expect(row.detail == "Home \u{2192} Work, about 1 hr 35 min")
    }

    @Test("Halfway between with no schedule: the car asks which way")
    func asksWhenAmbiguous() throws {
        let (container, commute) = try makeCommute()
        defer { withExtendedLifetime(container) {} }
        let row = CarPlayCommuteRow(commute: commute, location: location(east: 5_000), now: Date())
        guard case .ask(let choices) = row.tap else {
            Issue.record("expected a direction question")
            return
        }
        #expect(choices.map(\.title) == ["To Work", "To Home"])
        #expect(choices.map(\.direction) == [.originToDestination, .destinationToOrigin])
    }

    private func add(_ name: String, from: Double, to: Double, in container: ModelContainer) -> Commute {
        func place(_ name: String, _ east: Double) -> PinnedLocation {
            let point = DriveTestRoad.point(east: east)
            return PinnedLocation(name: name, latitude: point.latitude, longitude: point.longitude)
        }
        let commute = Commute(name: name, origin: place("\(name) start", from), destination: place("\(name) end", to))
        commute.createdAt = Date().addingTimeInterval(60)
        container.mainContext.insert(commute)
        return commute
    }

    @Test("Two commutes: the button starts the one the car is at an end of, not the oldest")
    func picksTheCommuteHere() throws {
        let (container, oldest) = try makeCommute()
        defer { withExtendedLifetime(container) {} }
        oldest.createdAt = Date()
        let gym = add("Gym", from: 40_000, to: 50_000, in: container)
        let context = container.mainContext
        #expect(CarPlayCommuteRow.first(in: context, location: location(east: 50_000))?.id == gym.id)
        #expect(CarPlayCommuteRow.first(in: context, location: location(east: 50_000))?.known?.title == "To Gym start")
        #expect(CarPlayCommuteRow.first(in: context, location: location(east: 25_000))?.id == oldest.id)
    }

    @Test("Two commutes from the same place: the one on its schedule starts, and with none the oldest")
    func picksByScheduleOrAge() throws {
        let (container, oldest) = try makeCommute()
        defer { withExtendedLifetime(container) {} }
        let gym = add("Gym", from: 0, to: 20_000, in: container)
        let context = container.mainContext
        let noon = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 6, day: 8, hour: 12)))
        #expect(CarPlayCommuteRow.first(in: context, location: location(east: 0), now: noon)?.id == oldest.id)
        gym.scheduleToDestDays = "2"
        gym.scheduleToDestStartHour = 11
        gym.scheduleToDestEndHour = 13
        #expect(CarPlayCommuteRow.first(in: context, location: location(east: 0), now: noon)?.id == gym.id)
        #expect(CarPlayCommuteRow.first(in: context, location: nil, now: noon)?.id == gym.id)
    }

    @Test("A commute that lost a place is skipped, and the next one starts")
    func skipsBrokenCommute() throws {
        let (container, oldest) = try makeCommute()
        defer { withExtendedLifetime(container) {} }
        oldest.createdAt = Date()
        oldest.destination = nil
        let gym = add("Gym", from: 0, to: 20_000, in: container)
        #expect(CarPlayCommuteRow.first(in: container.mainContext, location: nil)?.id == gym.id)
    }

    @Test("Places come in the order set on the phone, and the oldest first when none was set")
    func placesInOrder() throws {
        let (container, commute) = try makeCommute()
        defer { withExtendedLifetime(container) {} }
        let home = try #require(commute.origin), work = try #require(commute.destination)
        home.createdAt = Date()
        work.createdAt = Date().addingTimeInterval(60)
        #expect(CarPlayBrowser.places(in: container.mainContext).map(\.name) == ["Home", "Work"])
        home.sortOrder = 1
        #expect(CarPlayBrowser.places(in: container.mainContext).map(\.name) == ["Work", "Home"])
    }

    @Test("A commute whose place was deleted cannot be started")
    func missingPlace() throws {
        let (container, commute) = try makeCommute()
        defer { withExtendedLifetime(container) {} }
        commute.destination = nil
        #expect(CarPlayCommuteRow(commute: commute, location: nil, now: Date()).tap == .unavailable)
    }
}

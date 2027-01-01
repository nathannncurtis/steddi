import Testing
import Foundation
import CoreLocation
@testable import Steddi

@MainActor
private final class FakeActivity: LiveActivityHandle {
    var status: LiveActivityStatus = .running
    private let client: FakeActivityClient

    init(client: FakeActivityClient) { self.client = client }

    func update(_ state: NavigationAttributes.ContentState, staleDate: Date?) async {
        client.log.append("update")
        client.shown.append(state)
        client.staleDates.append(staleDate)
    }

    func end(_ state: NavigationAttributes.ContentState?, lingerSeconds: TimeInterval) async {
        client.log.append("end")
        client.ends.append((state, lingerSeconds))
        status = .ended
    }
}

@MainActor
private final class FakeActivityClient: LiveActivityClient {
    struct Refused: Error {}

    var isEnabled = true
    var refusesRequests = false
    var activities: [FakeActivity] = []
    var log: [String] = []
    var shown: [NavigationAttributes.ContentState] = []
    var staleDates: [Date?] = []
    var ends: [(state: NavigationAttributes.ContentState?, linger: TimeInterval)] = []

    var existing: [any LiveActivityHandle] { activities.filter { $0.status == .running } }

    func request(_ state: NavigationAttributes.ContentState, staleDate: Date?) throws -> any LiveActivityHandle {
        if refusesRequests { throw Refused() }
        log.append("request")
        shown.append(state)
        staleDates.append(staleDate)
        let activity = FakeActivity(client: self)
        activities.append(activity)
        return activity
    }

    func endAllBlocking(timeout: TimeInterval) { log.append("endAll") }
}

@MainActor
private final class Clock {
    var now = Date(timeIntervalSince1970: 1_750_000_000)
}

@Suite("LiveActivityService")
@MainActor
struct LiveActivityServiceTests {
    private let client = FakeActivityClient()
    private let clock = Clock()
    private let service: LiveActivityService
    private let engine = NavigationEngine()

    init() {
        let time = self.clock
        service = LiveActivityService(client: self.client, now: { time.now })
        engine.isNavigating = true
        engine.instruction = "Turn left onto Main St"
        engine.maneuverType = "arrow.turn.up.left"
        engine.stepDistance = "0.5 mi"
        engine.stepDistanceRaw = 805
        engine.etaMinutes = 12
        engine.distanceRemaining = "6.0 mi"
        engine.arrivalTime = "8:42 AM"
    }

    private func fix(at date: Date) {
        engine.navPose = NavPose(
            snappedCoordinate: CLLocationCoordinate2D(latitude: 40, longitude: -100),
            segmentIndex: 0, t: 0, distanceAlongRoute: 0,
            segmentBearingDegrees: 0, speedMPS: 10, fixTimestamp: date
        )
    }

    // MARK: - Ordering

    @Test("An update applies in a live session (before any end)")
    func updateAppliesWhileLive() async {
        service.startActivity(destinationName: "Office", engine: engine)
        engine.instruction = "Turn right"
        service.updateActivity(engine: engine)
        await service.drain()
        #expect(client.log == ["request", "update"])

        service.endActivity(reason: .cancelled)
        await service.drain()
        #expect(client.log == ["request", "update", "end"])
    }

    @Test("App back by itself with the phone locked: the drive goes on with the card that is still up")
    func leftoverIsAdopted() async {
        client.activities = [FakeActivity(client: client), FakeActivity(client: client)]
        client.refusesRequests = true
        service.adoptLeftover()
        service.startActivity(destinationName: "Office", engine: engine)
        await service.drain()
        #expect(client.log == ["end", "update"])
        #expect(client.existing.count == 1)
        #expect(client.shown.last?.instruction == "Turn left onto Main St")
    }

    @Test("An update submitted AFTER an end is dropped — never resurrects the activity")
    func lateUpdateAfterEndIsDropped() async {
        service.startActivity(destinationName: "Office", engine: engine)
        service.endActivity(reason: .cancelled)
        engine.instruction = "Turn right"
        service.updateActivity(engine: engine)
        await service.drain()

        #expect(client.log == ["request", "end"])
        #expect(service.sessionEnded)
    }

    @Test("No update ever lands after the end")
    func noUpdateLandsAfterEnd() async {
        service.startActivity(destinationName: "Office", engine: engine)
        for turn in ["u1", "u2"] {
            engine.instruction = turn
            service.updateActivity(engine: engine)
        }
        service.endActivity(reason: .cancelled)
        for turn in ["u3", "u4"] {
            engine.instruction = turn
            service.updateActivity(engine: engine)
        }
        await service.drain()

        #expect(client.log.last == "end")
        #expect(!client.shown.contains { ["u3", "u4"].contains($0.instruction) })
    }

    // MARK: - One activity per drive

    @Test("The next trip leg updates the activity, since a locked phone cannot start one")
    func legChangeKeepsActivity() async {
        service.startActivity(
            destinationName: "Bakery", engine: engine,
            tripContext: TripActivityContext(tripName: "Errands", legIndex: 1, totalLegs: 2)
        )
        client.refusesRequests = true
        service.holdForNextLeg(nextStop: "Library")
        service.startActivity(
            destinationName: "Library", engine: engine,
            tripContext: TripActivityContext(tripName: "Errands", legIndex: 2, totalLegs: 2)
        )
        await service.drain()

        #expect(client.log == ["request", "update", "update"])
        #expect(client.shown.map(\.destinationName) == ["Bakery", "Bakery", "Library"])
        #expect(client.shown[1].phase == .stopReached)
        #expect(client.shown.last?.legIndex == 2)
        #expect(client.shown.last?.nextStopName == nil)
        #expect(client.shown[1].display(isStale: false).detail == "Next stop: Library")
        // Standing at a stop with nothing to update is not a fault.
        #expect(client.shown[1].display(isStale: true).headline == "Arrived at Bakery")

        // The next leg is already loaded while the car still stands at the stop.
        service.holdForNextLeg(nextStop: "Library")
        await service.drain()
        #expect(client.shown.last?.display(isStale: false).headline == "Arrived at Bakery")
    }

    @Test("Switching routes mid-drive leaves one activity")
    func routeSwitchReusesActivity() async {
        service.startActivity(destinationName: "Office", engine: engine)
        service.startActivity(destinationName: "Office", engine: engine)
        await service.drain()
        #expect(client.activities.count == 1)
        #expect(!client.log.contains("end"))
    }

    @Test("Starting clears activities left by an earlier run")
    func startEndsLeftovers() async {
        let leftover = FakeActivity(client: client)
        client.activities = [leftover]
        service.startActivity(destinationName: "Office", engine: engine)
        await service.drain()
        #expect(leftover.status == .ended)
        #expect(client.existing.count == 1)
    }

    @Test("A drive started with the phone locked shows up when the app is opened")
    func refusedStartIsRetried() async {
        client.refusesRequests = true
        service.startActivity(destinationName: "Office", engine: engine)
        #expect(client.activities.isEmpty)

        client.refusesRequests = false
        engine.instruction = "Turn right"
        service.updateActivity(engine: engine)
        service.restoreIfNeeded()
        #expect(client.shown.map(\.instruction) == ["Turn right"])
    }

    @Test("An activity the driver swiped away is not brought back")
    func dismissedStaysAway() {
        service.startActivity(destinationName: "Office", engine: engine)
        client.activities[0].status = .dismissed
        service.restoreIfNeeded()
        service.startActivity(destinationName: "Office", engine: engine)
        #expect(client.activities.count == 1)
    }

    // MARK: - Ending

    @Test("Ending halfway clears at once and never says arrived")
    func cancelledEnd() async {
        service.startActivity(destinationName: "Office", engine: engine)
        service.endActivity(reason: .cancelled)
        await service.drain()
        #expect(client.ends.count == 1)
        #expect(client.ends[0].state == nil)
        #expect(client.ends[0].linger == 0)
    }

    @Test("Ending after arrival lingers on the arrival")
    func arrivedEnd() async {
        service.startActivity(destinationName: "Office", engine: engine)
        engine.hasArrived = true
        service.updateActivity(engine: engine)
        service.endActivity(reason: .arrived)
        await service.drain()
        #expect(client.ends.last?.state?.phase == .arrived)
        #expect(client.ends.last?.linger == LiveActivityService.arrivalLinger)
    }

    @Test("Arriving with the phone locked: the arrival takes itself down, with no later call from the app")
    func arrivalEndsAtOnce() async {
        service.startActivity(destinationName: "Office", engine: engine)
        engine.hasArrived = true
        service.updateActivity(engine: engine)
        await service.drain()
        #expect(client.log == ["request", "end"])
        #expect(client.ends.last?.state?.phase == .arrived)
        #expect(client.ends.last?.linger == LiveActivityService.arrivalLinger)

        service.endActivity(reason: .arrived)
        service.restoreIfNeeded()
        await service.drain()
        #expect(client.log == ["request", "end"])
    }

    // MARK: - Pacing and staleness

    @Test("A minute of unchanged ticks without a new fix pushes nothing")
    func identicalTicksAreDropped() async {
        fix(at: clock.now)
        service.startActivity(destinationName: "Office", engine: engine)
        for _ in 0..<60 {
            clock.now += 1
            service.updateActivity(engine: engine)
        }
        await service.drain()
        #expect(client.log == ["request"])
    }

    @Test("Countdown text waits, a new maneuver does not")
    func maneuverIsImmediate() async {
        service.startActivity(destinationName: "Office", engine: engine)
        clock.now += 1
        engine.stepDistanceRaw = 640
        service.updateActivity(engine: engine)
        await service.drain()
        #expect(client.log == ["request"])

        engine.instruction = "Turn right onto Oak Ave"
        service.updateActivity(engine: engine)
        await service.drain()
        #expect(client.log == ["request", "update"])

        clock.now += LiveActivityService.minimumTextInterval
        engine.stepDistanceRaw = 320
        service.updateActivity(engine: engine)
        await service.drain()
        #expect(client.log == ["request", "update", "update"])
    }

    @Test("Waiting at a light keeps the activity current")
    func redLightRenewsStaleDate() async throws {
        fix(at: clock.now)
        service.startActivity(destinationName: "Office", engine: engine)
        for _ in 0..<120 {
            clock.now += 1
            fix(at: clock.now)
            service.updateActivity(engine: engine)
        }
        await service.drain()
        let last = try #require(client.staleDates.last ?? nil)
        #expect(last > clock.now)
        #expect(client.log.count < 10)
    }

    @Test("Without new fixes the stale date stays with the last one")
    func lostSignalGoesStale() async throws {
        let lastFix = clock.now
        fix(at: lastFix)
        service.startActivity(destinationName: "Office", engine: engine)
        clock.now += 300
        engine.instruction = "Turn right"
        service.updateActivity(engine: engine)
        await service.drain()
        let last = try #require(client.staleDates.last ?? nil)
        #expect(last == lastFix.addingTimeInterval(LiveActivityService.staleAfter))
    }

    @Test("In a tunnel the card says so after 10 seconds and stays fresh while the app runs")
    func tunnel() async throws {
        let time = clock
        let engine = NavigationEngine(speech: RecordingSpeech(), clock: { time.now })
        defer { engine.stopNavigation() }
        let route = (0...20).map { DriveTestRoad.point(east: Double($0) * 100) }
        engine.startNavigation(polyline: route, steps: [
            NavStep(instruction: "", distance: 2_000, coordinate: route[0], maneuverSymbol: "arrow.up"),
            NavStep(instruction: "", distance: 0, coordinate: route[20], maneuverSymbol: "flag.fill")
        ])
        engine.updateLocation(DriveTestRoad.fix(east: 50, at: clock.now))
        service.startActivity(destinationName: "Office", engine: engine)
        for _ in 0..<90 {
            clock.now += 1
            engine.updateSignal()
            service.updateActivity(engine: engine)
            await service.drain()
            if clock.now.timeIntervalSince1970 == 1_750_000_009 {
                #expect(client.shown.last?.gps == nil)
            }
        }
        #expect(client.shown.last?.gps == .lost)
        let stale = try #require(client.staleDates.last ?? nil)
        #expect(stale.timeIntervalSince(clock.now) > 30)
        #expect(client.log.count < 10)

        clock.now += 1
        engine.updateLocation(DriveTestRoad.fix(east: 400, at: clock.now))
        service.updateActivity(engine: engine)
        await service.drain()
        #expect(client.shown.last?.gps == nil)
    }
}

@Suite("Live Activity wording")
struct LiveActivityDisplayTests {
    private func state(_ phase: NavigationAttributes.Phase) -> NavigationAttributes.ContentState {
        NavigationAttributes.ContentState(
            phase: phase, destinationName: "Office", instruction: "Turn left",
            stepDistance: "0.5 mi", maneuverSymbol: "arrow.turn.up.left", nextManeuverSymbol: "",
            etaMinutes: 12, distanceRemaining: "6.0 mi", arrivalTime: "8:42 AM", roadName: ""
        )
    }

    @Test("Content without the optional fields still decodes, and they survive a round trip")
    func optionalFields() throws {
        let bare = try JSONEncoder().encode(state(.navigating))
        let keys = try #require(JSONSerialization.jsonObject(with: bare) as? [String: Any]).keys
        #expect(!keys.contains("usualDeltaMinutes") && !keys.contains("suggestion") && !keys.contains("quiet"))
        #expect(try JSONDecoder().decode(NavigationAttributes.ContentState.self, from: bare) == state(.navigating))

        var full = state(.navigating)
        full.usualDeltaMinutes = 6
        full.suggestion = NavigationAttributes.Suggestion(
            routeName: "Canyon Road", minutesSaved: 8, expiresAt: Date(timeIntervalSince1970: 1_750_000_000)
        )
        full.quiet = true
        let data = try JSONEncoder().encode(full)
        #expect(try JSONDecoder().decode(NavigationAttributes.ContentState.self, from: data) == full)
    }

    @Test("Without a signal the card drops the distances, and a stopped app still says so itself")
    func lostSignal() {
        var lost = state(.navigating)
        lost.gps = .lost
        let shown = lost.display(isStale: false)
        #expect(shown.headline == "GPS signal lost" && shown.detail == "Turn left" && shown.compact == "No GPS")
        #expect(shown.symbol == state(.navigating).display(isStale: false).symbol)
        #expect(lost.display(isStale: true) == state(.navigating).display(isStale: true))
    }

    @Test("Minutes never read as meters")
    func units() {
        #expect(state(.navigating).display(isStale: false).duration == "12 min")
        #expect(NavigationAttributes.ContentState.duration(minutes: 60) == "1 hr")
        #expect(NavigationAttributes.ContentState.duration(minutes: 95) == "1 hr 35 min")
    }

    @Test("Off the route the card says what the driving screen says")
    func offRouteText() {
        var offRoute = state(.offRoute)
        offRoute.isRerouting = true
        offRoute.offRouteText = NavDisplay.offRouteText(.rerouting, isWrongWay: false)
        #expect(offRoute.display(isStale: false).detail == "Finding a new way")
        offRoute.isRerouting = false
        offRoute.offRouteText = NavDisplay.offRouteText(.offRoute, isWrongWay: false)
        #expect(offRoute.display(isStale: false).detail == "Follow the road for now")
    }

    @Test("At a stop of a trip the card names the stop")
    func stopReached() {
        let display = state(.stopReached).display(isStale: false)
        #expect(display.headline == "Arrived at Office" && display.compact == "Arrived")
        #expect(state(.navigating).display(isStale: true).compact == "Stopped")
    }

    @Test("A stale or off-route drive shows no turn, distance or ETA", arguments: [true, false])
    func untrustedStates(isStale: Bool) {
        let display = state(isStale ? .navigating : .offRoute).display(isStale: isStale)
        #expect(display.headline == (isStale ? "Not updating" : "Off route"))
        #expect(!display.detail.contains("Finding"))
        #expect(display.symbol != "arrow.turn.up.left")
        #expect(display.duration == nil && display.distance == nil && display.arrival == nil)
    }

    @Test("While a new route is looked for the Lock Screen says Rerouting")
    func rerouting() {
        var looking = state(.offRoute)
        looking.isRerouting = true
        let display = looking.display(isStale: false)
        #expect(display.headline == "Rerouting" && display.detail == "Finding a new way")
    }

    @Test("Arrival has no zero minutes or empty arrival line")
    func arrived() {
        let display = state(.arrived).display(isStale: true)
        #expect(display.headline == "You have arrived")
        #expect(display.duration == nil && display.arrival == nil)
    }

    @Test("Close distances move in steps a slow refresh can keep up with")
    func glanceDistance() {
        #expect(LiveActivityService.glanceDistance(meters: 104, unit: .miles) == "350 ft")
        #expect(LiveActivityService.glanceDistance(meters: 104, unit: .kilometers) == "100 m")
        #expect(LiveActivityService.glanceDistance(meters: 805, unit: .miles) == "0.5 mi")
        #expect(LiveActivityService.glanceDistance(meters: 5, unit: .miles) == "50 ft")
        #expect(LiveActivityService.glanceDistance(meters: 0, unit: .kilometers) == "10 m")
    }

    @Test("The distance to the turn is the one on the driving screen", arguments: [170.0, 200, 290, 700, 4_000])
    func sameAsDrivingScreen(meters: Double) {
        for unit in [MeasurementUnit.miles, .kilometers] {
            #expect(LiveActivityService.glanceDistance(meters: meters, unit: unit) == unit.formatManeuverDistance(meters: meters))
        }
    }
}

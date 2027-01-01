import ActivityKit
import Foundation
import WidgetKit

/// Trip context attached to a navigation Live Activity, for "Stop 2 of 5".
struct TripActivityContext {
    let tripName: String
    let legIndex: Int    // 1-based
    let totalLegs: Int
}

enum LiveActivityStatus {
    /// On screen, including when the system has marked its content stale.
    case running
    /// Ended by the app or by the system's time limit.
    case ended
    /// Swiped away by the user.
    case dismissed
}

@MainActor
protocol LiveActivityHandle: AnyObject {
    var status: LiveActivityStatus { get }
    func update(_ state: NavigationAttributes.ContentState, staleDate: Date?) async
    func end(_ state: NavigationAttributes.ContentState?, lingerSeconds: TimeInterval) async
}

@MainActor
protocol LiveActivityClient: AnyObject {
    var isEnabled: Bool { get }
    var existing: [any LiveActivityHandle] { get }
    func request(_ state: NavigationAttributes.ContentState, staleDate: Date?) throws -> any LiveActivityHandle
    func endAllBlocking(timeout: TimeInterval)
}

/// Owns the one navigation Live Activity: started with a drive, kept across trip legs and
/// route switches, ended with the drive.
@MainActor
final class LiveActivityService {
    static let shared = LiveActivityService(client: ActivityKitClient())

    enum EndReason {
        case arrived
        case cancelled
    }

    private struct Push {
        let state: NavigationAttributes.ContentState
        let staleDate: Date
        let at: Date
    }

    nonisolated static let staleAfter: TimeInterval = 60
    /// Half a mile.
    nonisolated static let nearTurnMeters = 805.0
    /// An arrival stays true for as long as the card is up.
    nonisolated static let arrivedStaleAfter: TimeInterval = 11 * 60
    nonisolated static let minimumTextInterval: TimeInterval = 5
    nonisolated static let staleRenewal: TimeInterval = 20
    nonisolated static let arrivalLinger: TimeInterval = 5 * 60

    private let client: any LiveActivityClient
    private let now: () -> Date

    private var activity: (any LiveActivityHandle)?
    private var isSessionActive = false
    private var destinationName = ""
    private var tripContext: TripActivityContext?
    private var reachedStop: String?
    private var latest: (state: NavigationAttributes.ContentState, staleDate: Date)?
    private var lastPush: Push?

    /// ActivityKit calls run one at a time in submission order.
    private var lifecycleTail: Task<Void, Never>?
    private var accentObserver: NSObjectProtocol?

    var sessionEnded: Bool { !isSessionActive }

    init(
        client: any LiveActivityClient,
        now: @escaping () -> Date = { Date() }
    ) {
        self.client = client
        self.now = now
        Self.mirrorAccentToAppGroup()
        accentObserver = NotificationCenter.default.addObserver(
            forName: .steddiAccentColorChanged,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { LiveActivityService.mirrorAccentToAppGroup() }
        }
    }

    deinit {
        if let accentObserver {
            NotificationCenter.default.removeObserver(accentObserver)
        }
    }

    /// The extensions cannot read the app's own defaults, so the accent is copied to the App Group.
    static func mirrorAccentToAppGroup() {
        let shared = UserDefaults(suiteName: "group.to.nathancurtis.steddi")
        let accent = SteddiTheme.currentAccentOption.rawValue
        guard shared?.string(forKey: "accentColor") != accent else { return }
        shared?.set(accent, forKey: "accentColor")
        WidgetCenter.shared.reloadAllTimelines()
    }

    // MARK: - Session

    /// Show the drive. An activity that is already up is updated in place, because iOS refuses
    /// to start a new one while the phone is locked.
    func startActivity(
        destinationName: String,
        engine: NavigationEngine? = nil,
        tripContext: TripActivityContext? = nil
    ) {
        self.destinationName = destinationName
        self.tripContext = tripContext
        let isSameDrive = isSessionActive
        isSessionActive = true
        Self.mirrorAccentToAppGroup()

        let state = makeState(engine: engine, isOffRoute: false)
        let staleDate = now().addingTimeInterval(Self.staleAfter)
        latest = (state, staleDate)

        switch activity?.status {
        case .running:
            push(state, staleDate: staleDate)
        case .dismissed where isSameDrive:
            break
        default:
            requestActivity()
        }
    }

    /// Call on every accepted fix, and every second while none comes in; redundant pushes are dropped here.
    func updateActivity(engine: NavigationEngine, isOffRoute: Bool = false, usualDeltaMinutes: Int? = nil) {
        guard isSessionActive, engine.isNavigating else { return }

        var state = makeState(engine: engine, isOffRoute: isOffRoute)
        state.usualDeltaMinutes = usualDeltaMinutes
        state.gps = gpsNotice(engine)
        var staleDate = engine.navPose?.fixTimestamp.addingTimeInterval(Self.staleAfter)
            ?? latest?.staleDate
            ?? now().addingTimeInterval(Self.staleAfter)
        // The card knows the signal is gone, so it goes stale only when the app itself stops.
        if state.gps != nil { staleDate = now().addingTimeInterval(Self.staleAfter) }
        latest = (state, staleDate)

        // iOS suspends the app soon after an arrival with the phone locked, so nothing could take it down later.
        if engine.hasArrived {
            endActivity(reason: .arrived)
            return
        }

        guard activity != nil, shouldPush(state, staleDate: staleDate) else { return }
        push(state, staleDate: staleDate)
    }

    /// The car has parked, but it may still drive on. The card says so until the drive ends.
    func holdArrived(engine: NavigationEngine) {
        guard isSessionActive else { return }
        let state = makeState(engine: engine, isOffRoute: false)
        let staleDate = now().addingTimeInterval(Self.arrivedStaleAfter)
        latest = (state, staleDate)
        if activity != nil { push(state, staleDate: staleDate) }
    }

    /// A trip stop was reached. The activity stays up, since the next leg could not start another
    /// one with the phone locked.
    func holdForNextLeg(nextStop: String?) {
        guard isSessionActive, var state = latest?.state else { return }
        state.phase = .stopReached
        state.nextStopName = nextStop
        // While the car waits at a stop, the card may already be about the next one.
        if state.destinationName != nextStop { reachedStop = state.destinationName }
        state.destinationName = reachedStop ?? state.destinationName
        let staleDate = now().addingTimeInterval(Self.staleAfter)
        latest = (state, staleDate)
        if activity != nil { push(state, staleDate: staleDate) }
    }

    /// Only an arrival says so and lingers; a cancelled drive clears at once.
    func endActivity(reason: EndReason) {
        isSessionActive = false
        tripContext = nil
        reachedStop = nil
        lastPush = nil
        let final = latest?.state
        latest = nil
        guard let ending = activity else { return }
        activity = nil

        switch reason {
        case .arrived:
            let state = final.map { shown in
                var arrived = shown
                arrived.phase = .arrived
                return arrived
            }
            enqueue { await ending.end(state, lingerSeconds: Self.arrivalLinger) }
        case .cancelled:
            enqueue { await ending.end(nil, lingerSeconds: 0) }
        }
    }

    /// Call when the phone app becomes active. Shows the drive if it began while the phone was
    /// locked or outlived the system limit. One the user swiped away stays away.
    func restoreIfNeeded() {
        guard isSessionActive, latest != nil else { return }
        if let activity, activity.status != .ended { return }
        requestActivity()
    }

    /// The card a closed app left behind, kept for the drive about to be picked up: with the phone
    /// locked a new one could not be shown.
    func adoptLeftover() {
        guard activity == nil else { return }
        let existing = client.existing
        activity = existing.first { $0.status == .running }
        endLeftovers(existing.filter { $0 !== activity })
    }

    /// End everything on screen that no running drive owns.
    func cleanupOrphanedActivities() {
        isSessionActive = false
        activity = nil
        latest = nil
        lastPush = nil
        endLeftovers(client.existing)
    }

    /// Termination path only: blocks briefly so the end request lands before the process dies.
    func endActivityImmediately() {
        isSessionActive = false
        activity = nil
        client.endAllBlocking(timeout: 2)
    }

    // MARK: - Pushing

    private func requestActivity() {
        activity = nil
        lastPush = nil
        guard client.isEnabled, let latest else { return }
        let leftovers = client.existing
        do {
            activity = try client.request(latest.state, staleDate: latest.staleDate)
            lastPush = Push(state: latest.state, staleDate: latest.staleDate, at: now())
        } catch {
            print("[STEDDI] Failed to start Live Activity: \(error)")
        }
        endLeftovers(leftovers)
    }

    private func endLeftovers(_ leftovers: [any LiveActivityHandle]) {
        for leftover in leftovers {
            enqueue { await leftover.end(nil, lingerSeconds: 0) }
        }
    }

    /// A new maneuver or phase goes out at once. Countdown text waits its turn, and unchanged text
    /// goes out only to keep a drive stopped at a light from turning stale.
    private func shouldPush(_ state: NavigationAttributes.ContentState, staleDate: Date) -> Bool {
        guard let lastPush else { return true }
        let old = lastPush.state
        if state.phase != old.phase
            || state.gps != old.gps
            || state.isRerouting != old.isRerouting
            || state.instruction != old.instruction
            || state.maneuverSymbol != old.maneuverSymbol
            || state.destinationName != old.destinationName
            || state.legIndex != old.legIndex
            || state.offRouteText != old.offRouteText
            || state.isTurnNear != old.isTurnNear {
            return true
        }
        if state != old, now().timeIntervalSince(lastPush.at) >= Self.minimumTextInterval {
            return true
        }
        return staleDate.timeIntervalSince(lastPush.staleDate) >= Self.staleRenewal
    }

    private func push(_ state: NavigationAttributes.ContentState, staleDate: Date) {
        lastPush = Push(state: state, staleDate: staleDate, at: now())
        enqueue { [weak self] in
            guard let activity = self?.activity, activity.status == .running else { return }
            await activity.update(state, staleDate: staleDate)
        }
    }

    private func enqueue(_ op: @escaping @MainActor () async -> Void) {
        let previous = lifecycleTail
        lifecycleTail = Task { @MainActor in
            await previous?.value
            await op()
        }
    }

    /// Returns once every call submitted so far has finished.
    func drain() async {
        await lifecycleTail?.value
    }

    // MARK: - Content

    private func gpsNotice(_ engine: NavigationEngine) -> NavigationAttributes.GPSNotice? {
        switch engine.signal {
        case .waiting: return .waiting
        case .lost: return engine.secondsWithoutFix(now: now()) >= GPSSignal.lockScreenSeconds ? .lost : nil
        case .good, .weak: return nil
        }
    }

    private func makeState(engine: NavigationEngine?, isOffRoute: Bool) -> NavigationAttributes.ContentState {
        var state = NavigationAttributes.ContentState(
            phase: .navigating,
            destinationName: destinationName,
            instruction: "Starting navigation",
            stepDistance: "",
            maneuverSymbol: "arrow.up",
            nextManeuverSymbol: "",
            etaMinutes: 0,
            distanceRemaining: "",
            arrivalTime: "",
            roadName: "",
            tripName: tripContext?.tripName,
            legIndex: tripContext?.legIndex,
            totalLegs: tripContext?.totalLegs
        )
        guard let engine else { return state }

        if engine.hasArrived {
            state.phase = .arrived
        } else if isOffRoute {
            state.phase = .offRoute
            state.offRouteText = NavDisplay.offRouteText(engine.guidanceState, isWrongWay: engine.isWrongWay)
            state.isRerouting = engine.guidanceState == .rerouting
        }
        if !engine.instruction.isEmpty { state.instruction = engine.instruction }
        if !engine.stepDistance.isEmpty {
            state.stepDistance = Self.glanceDistance(meters: engine.stepDistanceRaw)
            if engine.stepDistanceRaw <= Self.nearTurnMeters { state.isTurnNear = true }
        }
        state.maneuverSymbol = engine.maneuverType
        state.nextManeuverSymbol = engine.followOnManeuverSymbol
        state.roadName = engine.roadName

        // Until the first fix the engine has no live estimate, so the route's own stands in.
        let hasLiveEstimate = engine.etaMinutes > 0 || engine.hasArrived
        if hasLiveEstimate {
            state.etaMinutes = engine.etaMinutes
            let isLastStretch = engine.upcomingManeuvers.count == 1 && !state.stepDistance.isEmpty
            state.distanceRemaining = isLastStretch ? state.stepDistance : engine.distanceRemaining
            state.arrivalTime = engine.arrivalTime
        } else {
            let seconds = engine.originalExpectedTravelTime
            if seconds > 0 {
                state.etaMinutes = NavigationEngine.minutesLeft(until: now().addingTimeInterval(seconds), now: now())
                state.arrivalTime = NavigationEngine.formatArrivalTime(
                    seconds, now: now(), there: engine.destinationZone
                )
            }
            if engine.totalRouteDistance > 0 {
                state.distanceRemaining = NavigationEngine.formatDistance(engine.totalRouteDistance)
            }
        }
        return state
    }

    /// The driving screen's distance to the turn, but never closer than 50 ft or 10 m: iOS limits how
    /// often this refreshes, so the last few feet would always be out of date.
    nonisolated static func glanceDistance(meters: Double, unit: MeasurementUnit = .current) -> String {
        let feet = meters * 3.28084
        if unit == .miles, feet < 100 { return feet < 75 ? "50 ft" : "100 ft" }
        return unit.formatManeuverDistance(meters: max(meters, 10))
    }
}

// MARK: - ActivityKit

@MainActor
private final class ActivityKitHandle: LiveActivityHandle {
    private let activity: Activity<NavigationAttributes>

    init(_ activity: Activity<NavigationAttributes>) {
        self.activity = activity
    }

    var status: LiveActivityStatus {
        switch activity.activityState {
        case .dismissed: return .dismissed
        case .ended: return .ended
        default: return .running
        }
    }

    func update(_ state: NavigationAttributes.ContentState, staleDate: Date?) async {
        await activity.update(ActivityContent(state: state, staleDate: staleDate))
    }

    func end(_ state: NavigationAttributes.ContentState?, lingerSeconds: TimeInterval) async {
        let content = state.map { ActivityContent(state: $0, staleDate: nil) }
        let policy: ActivityUIDismissalPolicy = lingerSeconds > 0
            ? .after(Date().addingTimeInterval(lingerSeconds))
            : .immediate
        await activity.end(content, dismissalPolicy: policy)
    }
}

@MainActor
private final class ActivityKitClient: LiveActivityClient {
    var isEnabled: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    var existing: [any LiveActivityHandle] {
        Activity<NavigationAttributes>.activities.map { ActivityKitHandle($0) }
    }

    func request(_ state: NavigationAttributes.ContentState, staleDate: Date?) throws -> any LiveActivityHandle {
        ActivityKitHandle(try Activity.request(
            attributes: NavigationAttributes(),
            content: ActivityContent(state: state, staleDate: staleDate),
            pushType: nil
        ))
    }

    func endAllBlocking(timeout: TimeInterval) {
        let activities = Activity<NavigationAttributes>.activities
        guard !activities.isEmpty else { return }
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            for activity in activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + timeout)
    }
}

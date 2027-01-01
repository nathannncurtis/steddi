import Foundation
import CoreLocation
import MapKit
import WidgetKit
import SwiftData

/// Shared single source of truth for navigation state.
/// Both the phone UI and CarPlay read from this object.
@Observable
@MainActor
final class NavigationStateManager {

    static let shared = NavigationStateManager()

    // MARK: - Navigation State

    var isNavigating: Bool = false
    var isCarPlayActive: Bool = false
    /// The phone draws the map because something else covers it in the car.
    var phoneHasMap = false
    /// The car shows the map, so the phone lists the turns.
    var carHasMap: Bool { isCarPlayActive && !phoneHasMap }

    /// Monotonic counter bumped on every `startObserving` call. CarPlay watches
    /// this to detect a *new* navigation session even when `isNavigating` never
    /// dips to false between sessions — e.g. a continuous-mode trip where one
    /// leg arrives and the next starts in the same main-actor turn, so the
    /// 1 Hz CarPlay sampler can never observe the transient false. Without this,
    /// CarPlay would only re-present nav on a false->true `isNavigating` edge and
    /// would stay on the idle map for every leg after the first.
    private(set) var sessionGeneration: Int = 0

    var instruction: String = ""
    var stepDistance: String = ""
    var stepDistanceRaw: Double = 0
    var etaMinutes: Int = 0
    var distanceRemaining: String = ""
    var arrivalTime: String = ""
    var roadName: String = ""
    var maneuverType: String = "arrow.up"

    var followOnInstruction: String = ""
    var followOnManeuverSymbol: String = ""

    var currentSpeedMph: Double = 0
    var speedLimitMph: Double? = nil
    var headingDegrees: Double? = nil
    var currentCoordinate: CLLocationCoordinate2D? = nil
    /// Engine-snapped navigation pose — CarPlay reads the same projection the
    /// phone renders instead of the raw GPS coordinate.
    var currentPose: NavPose? = nil
    var distanceRemainingMeters: Double = 0
    var etaSeconds: TimeInterval = 0

    var hasArrived: Bool = false

    var activeCommute: Commute? = nil
    var activeDirection: CommuteDirection? = nil

    /// Active multi-stop trip, when the session is a trip leg. CarPlay and
    /// the Live Activity read leg context (leg N of M, next stop) from here
    /// instead of reaching into HomeView state.
    var activeTrip: Trip? = nil

    @ObservationIgnored var answeredCameras = AnsweredCameras()

    /// The currently surfaced reroute suggestion, as a `Sendable` VALUE snapshot —
    /// NOT a live `@Model Route`. The reroute card (SteddiNavOverlay /
    /// PhoneCompanionView) renders for up to ~30s and re-reads this on EVERY
    /// SwiftUI render pass; if it held a live `@Model` and the commute/route were
    /// deleted mid-display (CommuteDetailView delete, Settings "delete all data",
    /// another device/CarPlay), the next render dereferencing a stored property of
    /// the deleted model would trap and crash mid-drive. Holding a detached value
    /// snapshot (route id + display name + savings) means the card touches only
    /// value-type fields and never a `@Model`. The switch action re-resolves the
    /// live `Route` by `routeID` at tap time via `fetchLiveRoute` (which safely
    /// returns nil if deleted), so a stale id can't crash the switch either.
    /// Mirrors the `RerouteSnapshot`/`RerouteCandidate` detachment pattern.
    var rerouteSuggestion: RerouteSuggestionSnapshot? = nil {
        didSet {
            if rerouteSuggestion != oldValue { scheduleSuggestionExpiry() }
        }
    }

    /// The offered route the driver has taken, while the way over to it is looked up.
    private(set) var switchingRouteID: UUID?

    /// A road offered for the first time on this drive.
    @ObservationIgnored
    var onFirstOffer: ((RerouteSuggestionSnapshot) -> Void)?
    /// False while no screen the driver can see would show the offer.
    @ObservationIgnored
    var isOfferInView: () -> Bool = { true }
    @ObservationIgnored
    var clock: () -> Date = Date.init
    @ObservationIgnored
    var stays = RouteStays()

    /// An offer that is shown only while the road leaves room for a question.
    private struct HeldOffer {
        let suggestion: RerouteSuggestionSnapshot
        var gate = RouteOfferGate()
        /// Time on screen it has left.
        var timeLeft: Duration
    }

    @ObservationIgnored
    private var heldOffer: HeldOffer?

    /// What the driver has been asked on this drive, and answered.
    private struct OfferMemory {
        /// When each road was last offered.
        var offered: [UUID: Date] = [:]
        /// The saving each road was turned down at.
        var declined: [UUID: TimeInterval] = [:]
        var unanswered: [UUID: Int] = [:]
    }

    @ObservationIgnored
    private var offerMemory = OfferMemory()
    @ObservationIgnored
    private var activeWay: RouteStays.Way?

    @ObservationIgnored
    private var isOfferTouched = false
    @ObservationIgnored
    private var wasOfferTouched = false

    /// A reroute found on the phone is being checked against live traffic; one answer at a time.
    @ObservationIgnored
    var holdsSuggestions = false {
        didSet { if holdsSuggestions { withdrawOffer() } }
    }

    /// When the waiting suggestion ends, for every screen that shows it. Far off while the car is still parked.
    private(set) var suggestionExpiresAt: Date?

    @ObservationIgnored
    var suggestionLifetime: Duration = .seconds(RerouteCardView.displaySeconds)
    @ObservationIgnored
    private(set) var suggestionExpiryTask: Task<Void, Never>?
    /// A faster route found this long ago is checked again before the driver is asked.
    private static let oldOfferSeconds: TimeInterval = 180
    @ObservationIgnored
    private var offerWaitingSince: Date?
    @ObservationIgnored
    private var reroutePause: Task<Void, Never>?

    /// The id of the route the driver is actually navigating, set at session
    /// start. The reroute loop excludes THIS route from candidates by identity
    /// (not by rank), so after `switchToRoute` lands the driver on a fallback
    /// (rank > 0) the loop never re-suggests the route already being driven and
    /// CAN re-offer the preferred (rank 0) route if it becomes faster again.
    /// nil for non-commute sessions (search nav), which run no reroute loop.
    @ObservationIgnored
    private var activeRouteID: UUID?

    /// Reroute candidate inputs captured as a `Sendable` value snapshot at
    /// `startObserving` time, while the @Model graph is guaranteed valid. The
    /// reroute loop iterates THIS — never the live `commute.routes` relationship —
    /// so a mid-drive deletion of the commute/route (on a session that never tore
    /// down, e.g. CarPlay-only) can't trap the loop on an invalidated model after
    /// a suspension. Cleared at session end.
    @ObservationIgnored
    private var rerouteInputs: RerouteSnapshot?

    /// The SwiftData context the active commute lives in, captured at session
    /// start. Used to re-fetch the winning route by id (via a predicate fetch that
    /// safely returns nil if deleted) when surfacing a suggestion, instead of
    /// dereferencing a possibly-stale `@Model` handle. Cleared at session end.
    @ObservationIgnored
    private var rerouteModelContext: ModelContext?

    /// The route the driver was navigating when the off-route RECOVERY engine
    /// last committed a rejoin splice, plus when. After a splice the engine is
    /// restarted onto combined detour+tail geometry but the reroute loop's
    /// candidate snapshot and `activeRouteID` still reflect the pre-splice
    /// session, so the loop — now measuring the active baseline along the new
    /// spliced geometry while its candidate set still holds the alternates — can
    /// pop a "faster route" card seconds after the app just announced and committed
    /// the recovery, contradicting itself. While inside the recovery cooldown the
    /// loop suppresses reroute suggestions entirely so it never contests the
    /// recovery it just performed; the abandoned route id is recorded so the
    /// suppression is attributable (and unit-testable) and survives into the
    /// `Sendable` snapshot the nonisolated loop reads. Set by
    /// `suppressRerouteAfterRecovery`; cleared at session start/end.
    @ObservationIgnored
    private var recoveryAbandonedRouteID: UUID?
    @ObservationIgnored
    private var recoverySplicedAt: Date?

    /// How long the reroute loop is suppressed after a recovery splice, so it
    /// doesn't immediately contest the recovery it just committed. Generous enough
    /// to outlast the spliced detour itself (after which the driver is back on the
    /// saved corridor and the loop's baseline is meaningful again).
    private static let rerouteRecoveryCooldown: TimeInterval = 300 // 5 min

    /// How much more than at the "Stay" a declined road has to save before it is offered again.
    private static let rerouteResuggestMargin: TimeInterval = 120 // 2 min
    /// A road whose offer ran out this often, seen and untouched, counts as declined.
    private static let unansweredOffersBeforeStay = 2
    /// An offer whose time is up still takes a tap for this long.
    static let offerGraceSeconds = 0.6
    private static let longestTouchSeconds = 5.0

    /// Reroute-loop cadence. The FIRST evaluation runs after only the short
    /// settle delay (let GPS/EWMA warm up) so a faster alternate that exists
    /// from departure surfaces promptly instead of being silenced for the whole
    /// first leg; subsequent evaluations use the full steady interval to avoid
    /// spamming the network/UI. `var` (not `let`) so tests can shrink the delays
    /// and assert an evaluation lands well before 5 minutes.
    static var rerouteInitialDelay: Duration = .seconds(30)
    static var rerouteSteadyInterval: Duration = .seconds(300)

    /// Short retry interval used while the prompt-first evaluation still hasn't
    /// completed a full candidate comparison — e.g. no GPS fix yet at the initial
    /// delay, or the baseline ETA fetch threw (transient OSRM 429/timeout). Without
    /// this the loop would fall straight to the 5-minute steady cadence after a
    /// single early bail, defeating the prompt-first design on exactly the short
    /// commute it exists for. We keep retrying on this short interval until the
    /// first real evaluation lands, THEN settle to the steady interval. `var` so
    /// tests can shrink it.
    static var rerouteRetryInterval: Duration = .seconds(15)

    /// Test-only instrumentation: counts how many times the reroute loop has
    /// woken from its sleep and reached the candidate-evaluation phase. Lets a
    /// test confirm the FIRST evaluation happens promptly after nav starts
    /// (well before the 5-minute steady interval) rather than being gated behind
    /// the first sleep. Not used by production logic.
    @ObservationIgnored
    private(set) var rerouteEvaluationCount: Int = 0

    /// The active navigation engine — shared so CarPlay can read the same state
    var activeEngine: NavigationEngine? = nil
    /// Route coordinates for map rendering
    var activeRouteCoords: [CLLocationCoordinate2D] = []

    // MARK: - Task Storage

    private var pollingTask: Task<Void, Never>?
    private var rerouteTask: Task<Void, Never>?

    // MARK: - Widget Shared Defaults

    private static let widgetSuiteName = "group.to.nathancurtis.steddi"
    private static let widgetKind = "CommuteETAWidget"

    // App Group keys the widget extension reads. Kept in sync with
    // SteddiWidget/CommuteETAWidget.swift (WidgetKeys).
    static let kCommuteName = "widget.commuteName"
    static let kDestinationName = "widget.destinationName"
    static let kDestinationZone = "widget.destinationZone"
    static let kIsNavigating = "widget.isNavigating"
    static let kETAMinutes = "widget.etaMinutes"
    /// Epoch seconds when `widget.etaMinutes` was last computed — lets the widget
    /// show how fresh an idle ETA is instead of presenting a stale number as live.
    static let kETAUpdatedAt = "widget.etaUpdatedAt"
    static let kETAIsSaved = "widget.etaIsSaved"
    static let kLeavingFrom = "widget.leavingFrom"
    static let kLeavingUntil = "widget.leavingUntil"

    @ObservationIgnored
    private let widgetDefaults = UserDefaults(suiteName: NavigationStateManager.widgetSuiteName)

    /// Last ETA (minutes) pushed to the widget timeline, so per-tick syncs only
    /// reload the widget when the displayed minute actually changes. The polling
    /// task ticks twice a second; the widget shows whole minutes, so reloading
    /// on every tick would be ~120x wasted timeline reloads with no visible
    /// change. Reset to nil at session start/end.
    @ObservationIgnored
    private var lastWidgetETAMinutes: Int?

    /// Wall-clock time of the last `reloadTimelines` forced during an active
    /// drive's per-minute sync. WidgetKit budgets app-initiated timeline reloads
    /// (only a few dozen/day); a 40-60 min commute that reloaded on every
    /// whole-minute ETA tick could alone consume the whole day's budget, after
    /// which even the idle "next commute" widget stops refreshing. So during
    /// active nav we coarsen the forced reload to at most one per
    /// `liveReloadMinInterval` — the App Group defaults are still rewritten every
    /// minute (so the widget shows fresh data whenever iOS refreshes it on its
    /// own ~15-min timeline cadence), we just stop *forcing* a reload each minute.
    /// The live ETA is already surfaced minute-by-minute by the phone UI / Live
    /// Activity / CarPlay, so the home-screen widget doesn't need it. Session
    /// start, arrival, and end still force an immediate reload (those go through
    /// writeWidgetSession / the arrival branch / clearWidgetSession). Reset at
    /// session start/end.
    @ObservationIgnored
    private var lastWidgetReloadAt: Date?

    /// Whether the one-time arrival-linger reload has already fired this session.
    /// On the hasArrived transition we clear the live ETA + flip the session idle
    /// in the App Group, but writing defaults alone doesn't re-render the
    /// extension — so we force exactly one reloadTimelines to retire the live
    /// pill and drop the stale near-arrival ETA promptly (the per-minute reload
    /// path below is gated on !hasArrived, so it never pushes this correction).
    /// One-shot so the 2 Hz linger polling can't spam reloads. Reset at
    /// session start/end.
    @ObservationIgnored
    private var didReloadOnArrival = false

    /// Minimum spacing between drive-time forced widget reloads. Coarse enough
    /// that a long commute spends a handful of reloads, not one per minute.
    static let liveReloadMinInterval: TimeInterval = 180 // 3 min

    // MARK: - Observation

    func startObserving(
        engine: NavigationEngine,
        commute: Commute? = nil,
        direction: CommuteDirection? = nil,
        trip: Trip? = nil,
        destinationName: String? = nil,
        routeID: UUID? = nil,
        continuesDrive: Bool = false
    ) {
        let asked = offerMemory
        stopObserving()
        if continuesDrive { offerMemory = asked }

        isNavigating = true
        // New session — bump the generation so CarPlay re-presents nav even when
        // isNavigating didn't observably dip to false (continuous trip legs).
        sessionGeneration &+= 1
        // Fresh session starts a fresh reroute-cadence count.
        rerouteEvaluationCount = 0
        activeEngine = engine
        activeCommute = commute
        activeDirection = direction
        activeTrip = trip
        // Identity of the route actually being driven, so the reroute loop can
        // exclude it (and only it) from candidates regardless of its rank.
        activeRouteID = routeID

        // Capture the reroute inputs NOW, while the @Model graph is valid, into a
        // Sendable value snapshot the loop iterates instead of the live
        // relationship — so a mid-drive deletion can never trap the loop. Also
        // capture the context to re-fetch the winning route by id later.
        if let commute, let direction {
            rerouteInputs = Self.rerouteSnapshot(
                commute: commute,
                direction: direction,
                excludingRouteID: routeID
            )
            rerouteModelContext = commute.modelContext
            if rerouteInputs != nil {
                let way = RouteStays.Way(
                    commuteID: commute.id, direction: direction,
                    order: commute.drivableRoutes(for: direction).map(\.id)
                )
                activeWay = way
                if let routeID { stays.forget(routeID, way: way) }
            }
        } else {
            rerouteInputs = nil
            rerouteModelContext = nil
        }
        if let routeID { offerMemory.declined[routeID] = nil }

        writeWidgetSession(commute: commute, direction: direction, destinationName: destinationName)

        // Store route coords for CarPlay map rendering
        activeRouteCoords = engine.routePolylineCoordinates

        // Polling task — copies engine state to manager properties (for CarPlay to read)
        pollingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let engine = self.activeEngine else { break }
                guard engine.isNavigating else { break }

                self.syncFromEngine(engine)

                if engine.hasArrived {
                    self.hasArrived = true
                    break
                }

                try? await Task.sleep(for: .milliseconds(500))
            }
        }

        // Reroute engine - periodic fallback check.
        //
        // Cadence: evaluate PROMPTLY after nav starts, then settle into the
        // steady 5-minute interval. The loop sleeps at the END of each cycle —
        // never before the first evaluation — so a faster alternate that exists
        // from departure (the moment it's most valuable, and the only moment a
        // short commute may have) can surface without being silenced for the
        // whole first leg. The first sleep is shortened to let GPS/EWMA settle
        // and a valid currentCoordinate appear; subsequent sleeps use the full
        // interval to avoid spamming the network/UI.
        //
        // The prompt-first budget is NOT consumed by a cycle that bails before a
        // real comparison: if the first cycle can't run a full evaluation (no GPS
        // fix yet at the initial delay, or the baseline ETA fetch throws on a
        // transient OSRM 429/timeout), the loop retries on the SHORT retry
        // interval rather than dropping to the 5-minute steady cadence — which
        // would silently kill the feature for a short commute. Only once the first
        // full candidate evaluation has landed (baseline fetched) does it settle
        // to the steady interval.
        if commute != nil, direction != nil {
            rerouteTask = Task { @MainActor [weak self] in
                let directionsService = DirectionsService()
                let initialDelay = Self.rerouteInitialDelay
                let retryInterval = Self.rerouteRetryInterval
                let steadyInterval = Self.rerouteSteadyInterval
                // Has a full candidate evaluation (successful baseline fetch) run
                // yet? Until it has, the loop stays on the prompt-first cadence.
                var firstEvaluationLanded = false
                var isFirstCycle = true

                while !Task.isCancelled {
                    guard let self else { break }
                    guard !self.hasArrived else { break }

                    // Short settle delay before the FIRST attempt (let GPS / EWMA
                    // warm up). While the first full evaluation still hasn't
                    // landed, retry on the short interval; only settle to the full
                    // steady interval once it has.
                    let delay: Duration
                    if isFirstCycle {
                        delay = initialDelay
                    } else if firstEvaluationLanded {
                        delay = steadyInterval
                    } else {
                        delay = retryInterval
                    }
                    isFirstCycle = false
                    let pause = Task { _ = try? await Task.sleep(for: delay) }
                    self.reroutePause = pause
                    await withTaskCancellationHandler { await pause.value } onCancel: { pause.cancel() }
                    guard !Task.isCancelled else { break }
                    guard !self.hasArrived else { break }

                    // Reached the evaluation phase for this cycle. Record it
                    // (test instrumentation) BEFORE the suppression/engine
                    // guards so the count reflects loop cadence, not whether a
                    // suggestion is currently pending.
                    self.rerouteEvaluationCount += 1

                    guard self.mayOffer else { continue }

                    guard let engine = self.activeEngine,
                          engine.isNavigating, !engine.isOffRoute,
                          let currentCoord = engine.currentCoordinate else { continue }

                    // Use the Sendable snapshot captured at session start — NEVER
                    // the live `commute.routes` relationship. The commute/route
                    // @Models can be deleted mid-drive (CommuteListView/DetailView
                    // delete, Settings "delete all data") on a session that never
                    // tore down (e.g. a CarPlay-only drive with no HomeView
                    // observer). Even reading a cascade-deleted route's `isDeleted`
                    // off the cached relationship traps once its backing data is
                    // gone, so the loop must not touch the graph at all here.
                    guard let snapshot = self.rerouteInputs,
                          !snapshot.candidates.isEmpty else { continue }

                    let activePolyline = engine.routePolylineCoordinates
                    guard activePolyline.count >= 2 else { continue }

                    // Comparability — the crux of the reroute decision. Both
                    // numbers below MUST be path-aware ETAs that follow their own
                    // route's geometry. Every route in a commute shares the same
                    // origin/destination, so a plain point-to-point ETA collapses
                    // them all to the SAME value (the open-road shortest path),
                    // making savings ~0 forever and the feature dead. So compute
                    // the active route's REMAINING ETA along the part of its own
                    // polyline still ahead of the driver, and each candidate's
                    // ETA along the candidate's polyline — they share an endpoint
                    // but differ by path, so a genuinely faster route shows real
                    // savings while an equal/slower one shows none.
                    //
                    // Slice the active remainder at the driver's already-traversed
                    // arc length (the projector computes it with continuity), NOT
                    // a hint-free global nearest-segment scan: on a self-crossing /
                    // out-and-back active route the globally-nearest segment can be
                    // a wrong crossing, which would start the baseline remainder at
                    // the wrong place and bias the savings. `activePolyline` is the
                    // projector's own polyline, so its arc length lines up here.
                    let remainingPolyline = DirectionsService.remainingPolyline(
                        of: activePolyline,
                        from: currentCoord,
                        distanceAlongRoute: engine.navPose?.distanceAlongRoute
                    )
                    let baseline: RouteETA
                    do {
                        baseline = try await directionsService.fetchPathAwareETA(
                            from: currentCoord,
                            along: PolylineEncoder.encode(remainingPolyline, precision: 6)
                        )
                    } catch {
                        // Couldn't get a comparable baseline this cycle — skip
                        // rather than fall back to a non-path-aware estimate and
                        // compare incomparable numbers. The prompt-first budget is
                        // NOT spent (firstEvaluationLanded stays false), so the next
                        // cycle retries on the short interval instead of the steady
                        // one — a single transient fetch failure can't push the
                        // first real evaluation out to ~5 min on a short commute.
                        continue
                    }
                    // First full candidate comparison reached — from here the loop
                    // may settle to the steady interval.
                    firstEvaluationLanded = true
                    // The fetch awaited; bail if the session changed underneath.
                    guard !Task.isCancelled,
                          let liveEngine = self.activeEngine,
                          liveEngine === engine,
                          liveEngine.isNavigating,
                          !self.hasArrived else { break }

                    // Snapshot the "Stay" suppression state HERE, on the main
                    // actor, into a Sendable value — BEFORE bestReroute's awaits.
                    // bestReroute then evaluates the cooldown purely from this
                    // snapshot. Reading the @MainActor suppression fields from
                    // inside the nonisolated post-await continuation (as the old
                    // closure did) raced a concurrent decline writing them.
                    let suppression = self.rerouteSuppressionSnapshot()

                    // Evaluate candidates over the Sendable snapshot — never the
                    // @Models — so the network awaits inside `bestReroute` can't
                    // touch a model invalidated by a concurrent delete. The result
                    // is the WINNING candidate's id, mapped back to a live Route
                    // below under a fresh liveness gate.
                    let bestRerouteResult = await Self.bestReroute(
                        candidates: snapshot.candidates,
                        currentCoord: currentCoord,
                        baseline: baseline,
                        basePercentage: snapshot.thresholdPercentage,
                        hardMinuteFloor: snapshot.hardMinuteFloor,
                        suppression: suppression,
                        fetchETA: { coord, polyline in
                            try await directionsService.fetchPathAwareETA(from: coord, along: polyline)
                        }
                    )

                    // Final guard: only surface the suggestion if the same session
                    // is still live after all the awaits above, AND the winning
                    // route still exists. The commute/route may have been deleted
                    // during the candidate fetches, so re-resolve the winner by id
                    // with a fresh predicate fetch (which safely returns nil if the
                    // route was deleted) instead of dereferencing a stale @Model —
                    // the suggestion's `route` is handed to switchToRoute, which
                    // needs a valid @Model, so a stale handle would crash on switch.
                    if let result = bestRerouteResult,
                       !Task.isCancelled,
                       let liveEngine = self.activeEngine,
                       liveEngine === engine,
                       liveEngine.isNavigating,
                       !self.hasArrived, self.mayOffer, !liveEngine.isOffRoute,
                       let liveRoute = Self.fetchLiveRoute(id: result.routeID, in: self.rerouteModelContext) {
                        // Capture a Sendable VALUE snapshot NOW, while `liveRoute`
                        // is valid — including its display `name`. The card reads
                        // only this snapshot for the whole ~30s display window, so a
                        // mid-display deletion of the route can't trap a render. The
                        // live @Model is re-resolved by `routeID` at switch-tap time.
                        let line = snapshot.candidates.first { $0.id == result.routeID }
                            .map { PolylineEncoder.decode($0.encodedPolyline, precision: 6) } ?? []
                        self.offer(RerouteSuggestionSnapshot(
                            routeID: result.routeID,
                            routeName: liveRoute.offerName,
                            savingsMinutes: result.savingsMinutes,
                            savingsPercentage: result.savingsPercentage,
                            live: RerouteSuggestionSnapshot.LiveTimes(
                                offered: result.seconds, current: baseline.duration, measuredAt: self.clock()
                            ),
                            splitAlong: RouteOfferGate.splitAlong(
                                of: activePolyline, from: line,
                                after: liveEngine.navPose?.distanceAlongRoute ?? 0
                            )
                        ))
                    }
                }
            }
        }
    }

    // MARK: - Reroute Snapshot (cross-await safety)

    /// A plain, `Sendable` VALUE snapshot of a surfaced reroute suggestion — what
    /// the reroute card draws and what the switch/dismiss actions need, with NO
    /// reference to the live `@Model Route`. Captured at set time (while the route
    /// model is valid) so the long-lived card can render for ~30s reading only
    /// value-type fields; a mid-display deletion of the commute/route can never
    /// trap a render. The `routeID` is re-resolved to a live `Route` only at
    /// switch-tap time (via `fetchLiveRoute`), so even a deleted suggestion
    /// dismisses gracefully instead of crashing.
    struct RerouteSuggestionSnapshot: Sendable, Equatable {
        let routeID: UUID
        /// Display name captured at set time. Optional to mirror `Route.name`; the
        /// card falls back to a generic label when nil.
        let routeName: String?
        let savingsMinutes: Double
        let savingsPercentage: Double
        var live: LiveTimes?
        /// Distance along the driven route at which the offered one leaves it.
        var splitAlong: Double?

        /// The name to say or show, nil when the route has none.
        var roadName: String? {
            routeName.map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
        }

        /// Live times from the car to the destination, and when they were taken.
        struct LiveTimes: Sendable, Equatable {
            let offered: TimeInterval
            let current: TimeInterval
            let measuredAt: Date
        }
    }

    /// A plain, `Sendable` snapshot of one candidate route the reroute decision
    /// needs — its identity and the geometry to fetch a path-aware ETA along.
    /// Decoupled from the `@Model Route` so the async ETA fetches never re-touch a
    /// model that a concurrent mid-drive delete may have invalidated.
    struct RerouteCandidate: Sendable {
        let id: UUID
        let encodedPolyline: String
        var zones: [ZoneSnapshot] = []
    }

    /// Everything the reroute decision reads off the `@Model Commute`/`Route`
    /// graph, captured as `Sendable` value types so it can cross the loop's
    /// `await` points safely. Built on the main actor while the models are valid.
    struct RerouteSnapshot: Sendable {
        let thresholdPercentage: Double
        let hardMinuteFloor: Int?
        let candidates: [RerouteCandidate]
    }

    /// The roads that are not to be offered now, as a value the reroute loop can read across its
    /// awaits while the driver answers on the main actor.
    struct RerouteSuppression: Sendable {
        /// The saving each road was turned down at on this drive.
        let declined: [UUID: TimeInterval]
        /// The saving each road turned down day after day has to reach first.
        let quieted: [UUID: TimeInterval]
        /// The route abandoned at the last recovery splice, and when the splice
        /// committed. While inside the recovery cooldown the loop suppresses ALL
        /// reroute suggestions so it doesn't contest the recovery it just performed.
        let recoveryAbandonedRouteID: UUID?
        let recoverySplicedAt: Date?

        /// Nothing declined or recovered — suppresses nothing.
        static let none = RerouteSuppression(
            declined: [:],
            quieted: [:],
            recoveryAbandonedRouteID: nil,
            recoverySplicedAt: nil
        )

        /// Whether the reroute loop is inside the post-recovery cooldown at `now`.
        /// A recently committed splice suppresses ALL reroute suggestions for the
        /// cooldown window so the loop never pops a "faster route" card contesting
        /// the recovery it just performed (the active baseline is measured along
        /// the fresh spliced geometry while the candidate snapshot is still the
        /// pre-splice one, so its comparison is not yet meaningful).
        func isWithinRecoveryCooldown(now: Date) -> Bool {
            guard let recoverySplicedAt else { return false }
            return now.timeIntervalSince(recoverySplicedAt) < NavigationStateManager.rerouteRecoveryCooldown
        }

        /// Whether a candidate is suppressed at evaluation time `now`. Suppressed
        /// when EITHER:
        /// - a recovery splice committed within the recovery cooldown (suppresses
        ///   every candidate — including the abandoned route the splice rejoins —
        ///   so the loop doesn't fight the recovery), OR
        /// - this same route was declined on this drive, unless it now saves a material margin more, OR
        /// - it was declined on enough days, unless it saves far more than it ever did.
        /// Pure (no actor access) — safe to call from the nonisolated loop.
        func isSuppressed(routeID: UUID, savingsSeconds: TimeInterval, now: Date) -> Bool {
            if isWithinRecoveryCooldown(now: now) { return true }
            if let quiet = quieted[routeID], savingsSeconds < quiet { return true }
            guard let refused = declined[routeID] else { return false }
            return savingsSeconds < refused + NavigationStateManager.rerouteResuggestMargin
        }
    }

    /// Whether a SwiftData `@Model` is still valid to read. A deleted model has a
    /// nil `modelContext` (and/or `isDeleted == true`); reading its persisted
    /// properties after deletion traps. Mirrors the `condition.modelContext`
    /// liveness checks in RoadConditionService / SpeedCameraService.
    private static func isLive(_ commute: Commute) -> Bool {
        !commute.isDeleted && commute.modelContext != nil
    }

    /// Build a `Sendable` snapshot of the reroute inputs from the live commute,
    /// excluding the route currently being driven (by identity, not rank — see the
    /// `activeRouteID` doc). Captured once at session start (`startObserving`),
    /// while the @Model graph is valid, so the long-lived reroute loop iterates the
    /// value snapshot and never re-touches the relationship. Returns nil if the
    /// commute is already gone.
    static func rerouteSnapshot(
        commute: Commute,
        direction: CommuteDirection,
        excludingRouteID activeRouteID: UUID?
    ) -> RerouteSnapshot? {
        guard isLive(commute), let context = commute.modelContext else { return nil }
        let candidates = commute.drivableRoutes(for: direction)
            .filter { !$0.isDeleted && $0.modelContext != nil && $0.id != activeRouteID }
            .map {
                RerouteCandidate(
                    id: $0.id, encodedPolyline: $0.encodedPolyline,
                    zones: ZoneAvoidanceService(in: context, route: $0).zones
                )
            }
        return RerouteSnapshot(
            thresholdPercentage: commute.thresholdPercentage,
            hardMinuteFloor: commute.hardMinuteFloor,
            candidates: candidates
        )
    }

    /// Re-resolve a candidate route by id with a fresh predicate fetch, after the
    /// candidate-fetch awaits. A predicate fetch on the context safely returns an
    /// empty result if the route was deleted mid-drive — unlike dereferencing a
    /// cached @Model handle, which traps once its backing data is gone. Returns
    /// nil if the context is unavailable or the route no longer exists, so the
    /// loop never surfaces a suggestion pointing at an invalidated @Model
    /// (switchToRoute would otherwise crash on it). MainActor-isolated: the fetch
    /// runs on the context's main-actor executor.
    static func fetchLiveRoute(id: UUID, in context: ModelContext?) -> Route? {
        guard let context else { return nil }
        var descriptor = FetchDescriptor<Route>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }

    // MARK: - Reroute Candidate Evaluation

    /// Pick the best reroute suggestion among `candidates`, comparing every ETA
    /// SYMMETRICALLY: each side is "time from where I am NOW to the destination
    /// via route X."
    ///
    /// The crux is that the active route's baseline (`remainingETASeconds`) is
    /// measured along only the geometry still AHEAD of the driver, so each
    /// candidate must be measured the same way — trim the candidate's polyline to
    /// the portion ahead of `currentCoord` (`DirectionsService.remainingPolyline`)
    /// before fetching its path-aware ETA. Passing the candidate's FULL saved
    /// polyline (which begins at the commute origin) would instead measure
    /// "drive BACK to the origin, then the whole candidate," systematically
    /// inflating every candidate's ETA mid-drive and making real savings look
    /// negative — the asymmetry that silently killed the feature after the first
    /// few minutes of any drive. With both sides trimmed-from-current-position,
    /// a genuinely faster alternative shows real savings and an equal route shows
    /// ~0.
    ///
    /// The active route's baseline carries its measurement basis (`isPathAware`),
    /// and each candidate's fetched ETA carries its own. A candidate is only
    /// compared when its basis MATCHES the baseline's: if either side fell back
    /// to a direct (open-road) estimate while the other stayed path-aware, the
    /// two numbers are incomparable (the direct estimate is generally shorter
    /// than the committed path), so comparing them would manufacture phantom
    /// "faster route" savings. Mismatched candidates are skipped this cycle
    /// rather than compared across bases — exactly the symmetry guarantee the
    /// main via-route path already upholds, now extended to the fallback.
    ///
    /// Pure and dependency-injected (`fetchETA`, plus a value `suppression`
    /// snapshot) so the symmetric-comparison contract is unit-testable without a
    /// live engine or network. Candidate exclusion (the active route) is the
    /// caller's job.
    ///
    /// Operates on `Sendable` `RerouteCandidate` value snapshots (id + encoded
    /// polyline), never the `@Model Route`, so the network `fetchETA` awaits
    /// inside this loop can't re-touch a model invalidated by a concurrent
    /// mid-drive delete. Returns the WINNING candidate's id; the caller maps it
    /// back to a still-live `Route` under a fresh liveness gate.
    ///
    /// Suppression ("Stay" cooldown) is evaluated against the `Sendable`
    /// `suppression` value snapshot captured on the main actor before this loop
    /// runs — NEVER by reaching back into the `@MainActor` suppression fields
    /// from this nonisolated continuation, which would race a concurrent decline
    /// after the ETA `await`. `now` is injectable for tests.
    nonisolated static func bestReroute(
        candidates: [RerouteCandidate],
        currentCoord: CLLocationCoordinate2D,
        baseline: RouteETA,
        basePercentage: Double,
        hardMinuteFloor: Int?,
        suppression: RerouteSuppression,
        now: Date = Date(),
        fetchETA: (CLLocationCoordinate2D, String) async throws -> RouteETA
    ) async -> (routeID: UUID, savingsMinutes: Double, savingsPercentage: Double, seconds: TimeInterval)? {
        let remainingETASeconds = baseline.duration
        var bestSuggestion: (routeID: UUID, savingsMinutes: Double, savingsPercentage: Double, seconds: TimeInterval)?
        var bestSavings: TimeInterval = 0

        for candidate in candidates {
            // Trim the candidate to the part AHEAD of the driver — symmetric with
            // the active route's remaining ETA, so both numbers measure the same
            // origin (current position) to the same destination, differing only
            // by path.
            let candidateCoords = PolylineEncoder.decode(candidate.encodedPolyline, precision: 6)
            guard candidateCoords.count >= 2 else { continue }
            let candidateRemaining = DirectionsService.remainingPolyline(
                of: candidateCoords,
                from: currentCoord
            )
            guard candidate.zones.isEmpty || ZoneAvoidanceService(zones: candidate.zones).validate(
                ZoneCandidate(coordinates: candidateRemaining, duration: remainingETASeconds),
                timing: .departing([now])
            ).isValid else { continue }

            let candidateETA: RouteETA
            do {
                candidateETA = try await fetchETA(
                    currentCoord,
                    PolylineEncoder.encode(candidateRemaining, precision: 6)
                )
            } catch {
                continue
            }

            // Comparability gate: only compare ETAs measured on the SAME basis.
            // A path-aware baseline vs. a direct-fallback candidate (or vice
            // versa) would yield phantom savings, so skip the candidate rather
            // than compare incomparable numbers.
            guard candidateETA.isPathAware == baseline.isPathAware else { continue }

            let decision = RerouteEngine.evaluate(
                remainingETASeconds: remainingETASeconds,
                fallbackETASeconds: candidateETA.duration,
                basePercentage: basePercentage,
                hardMinuteFloor: hardMinuteFloor
            )

            // Don't re-surface a route the driver declined ("Stay") until it
            // becomes materially faster than rejected.
            // Evaluated against the main-actor-captured snapshot, not the live
            // @MainActor fields — so this off-actor read can't race a decline.
            if suppression.isSuppressed(routeID: candidate.id, savingsSeconds: decision.savingsSeconds, now: now) {
                continue
            }

            if decision.shouldReroute, decision.savingsSeconds > bestSavings {
                bestSavings = decision.savingsSeconds
                bestSuggestion = (
                    routeID: candidate.id,
                    savingsMinutes: decision.savingsMinutes,
                    savingsPercentage: remainingETASeconds > 0 ? decision.savingsSeconds / remainingETASeconds : 0,
                    seconds: candidateETA.duration
                )
            }
        }

        return bestSuggestion
    }

    /// Copy one tick of engine state into the manager's published properties.
    /// CarPlay reads these instead of touching the engine directly.
    ///
    /// `now` and `reload` are injectable for tests (the production polling task
    /// calls `syncFromEngine(engine)` with the live clock and `WidgetCenter`).
    /// The `reload` sink lets a test count how often the timeline is actually
    /// reloaded across a simulated multi-minute drive.
    func syncFromEngine(
        _ engine: NavigationEngine,
        now: Date = Date(),
        reload: (String) -> Void = { WidgetCenter.shared.reloadTimelines(ofKind: $0) }
    ) {
        instruction = engine.instruction
        stepDistance = engine.stepDistance
        stepDistanceRaw = engine.stepDistanceRaw
        etaMinutes = engine.etaMinutes
        distanceRemaining = engine.distanceRemaining
        arrivalTime = engine.arrivalTime
        roadName = engine.roadName
        maneuverType = engine.maneuverType
        followOnInstruction = engine.followOnInstruction
        followOnManeuverSymbol = engine.followOnManeuverSymbol
        currentSpeedMph = engine.currentSpeedMph
        speedLimitMph = engine.speedLimitMph
        headingDegrees = engine.headingDegrees
        currentCoordinate = engine.currentCoordinate
        currentPose = engine.navPose
        distanceRemainingMeters = engine.distanceRemainingMeters
        etaSeconds = engine.etaSeconds

        // Write to shared App Group for widget and refresh its timeline when the
        // displayed minute changes. Without the reload the widget keeps showing
        // the ETA captured at session start; writing the defaults alone doesn't
        // re-render the extension.
        //
        // The live ETA is also the freshest real commute ETA the app computes,
        // so persist it (with a timestamp) as the "last known" value the widget
        // shows when idle — that's the whole point of a commute-ETA widget.
        //
        // FRESHNESS STAMP (kIsNavigating + kETAMinutes + kETAUpdatedAt): the
        // widget treats a `navigating` entry whose `kETAUpdatedAt` has aged past
        // its staleness window as a dead OOM/watchdog kill and retires the live
        // pill (CommuteETAWidget.isLiveNavigating). That defense rests on a live
        // session restamping freshness on a tight cadence. The DISPLAYED minute
        // does NOT change on a tight cadence, though — in stop-and-go traffic, a
        // long light, or any stall the integer ETA can hold for many minutes — so
        // gating the stamp on a minute change let the stamp go stale mid-drive and
        // the widget wrongly retired a live pill on a stalled-but-live drive.
        // Restamp the freshness keys on EVERY active-nav tick (a cheap App Group
        // write, ~2 Hz), independent of the displayed minute. A genuine OOM kill
        // still goes stale because there is no writer at all after it.
        //
        // We do NOT force a `reloadTimelines` on every tick: a long commute would
        // fire ~40-60 app-initiated reloads and can blow through WidgetKit's daily
        // reload budget, after which even the idle widget stops updating. The live
        // minute-by-minute ETA is already surfaced by the phone UI / Live Activity
        // / CarPlay, so the home-screen widget doesn't need a per-minute push.
        // Instead, force a reload only on a whole-minute change, throttled to at
        // most once per `liveReloadMinInterval` (session start, arrival, and end
        // still force immediate reloads via their own paths).
        if engine.isNavigating && engine.hasArrived {
            // Commute arrival linger: the engine latches hasArrived but keeps
            // isNavigating true (the "You have arrived" / manual-End flow), with
            // etaMinutes zeroed. Writing kIsNavigating=true + etaMinutes=0 here
            // would render a phantom live "Navigating / No ETA yet" card for the
            // whole linger. Mark the session idle so the widget stops presenting
            // it as a live drive; clearWidgetSession runs the full reset at End.
            //
            // Done once: the time of the drive back is written here next and has to stay.
            //
            // Also drop the LAST live write — the near-arrival remaining ETA
            // (~1-2 min) plus its fresh stamp. With kIsNavigating now false the
            // widget falls through to the idle "Next Commute" reading, where a
            // recent stamp keeps isStale false; left untouched, the finished
            // drive's terminal minutes masquerade as the upcoming-commute ETA
            // for the whole linger (and up to 30 min after). Zero the ETA
            // (renders "No ETA yet") and drop the stamp so the normal idle-ETA
            // refresh repopulates a real pre-drive value — the same reset
            // clearWidgetSession applies at End, applied here at arrival.
            // Push the correction once on the hasArrived transition: the
            // per-minute reload below is gated on !hasArrived so it never fires
            // during the linger, and without a forced reload the retired pill +
            // cleared ETA wouldn't reach the widget until iOS's own ~15-min
            // refresh. One-shot so the ~2 Hz linger polling can't spam reloads.
            if !didReloadOnArrival {
                didReloadOnArrival = true
                widgetDefaults?.set(false, forKey: Self.kIsNavigating)
                widgetDefaults?.set(0, forKey: Self.kETAMinutes)
                widgetDefaults?.removeObject(forKey: Self.kETAUpdatedAt)
                reload(Self.widgetKind)
            }
        } else {
            widgetDefaults?.set(engine.isNavigating, forKey: Self.kIsNavigating)
            // While actively navigating, keep the freshness stamp current every
            // tick (cheap defaults write) so a stalled-but-live drive stays live.
            if engine.isNavigating {
                widgetDefaults?.set(engine.etaMinutes, forKey: Self.kETAMinutes)
                widgetDefaults?.set(engine.destinationZone?.identifier, forKey: Self.kDestinationZone)
                widgetDefaults?.set(now.timeIntervalSince1970, forKey: Self.kETAUpdatedAt)
            }
        }

        // Force a throttled reload only when the displayed whole-minute ETA
        // changes — the only thing a reload would make visibly different.
        if engine.isNavigating && !engine.hasArrived && engine.etaMinutes != lastWidgetETAMinutes {
            lastWidgetETAMinutes = engine.etaMinutes

            // Throttle drive-time forced reloads to a coarse cadence. First
            // minute-change of a session (lastWidgetReloadAt nil) reloads
            // immediately so the widget reflects the live drive promptly; after
            // that, only once per interval.
            let dueForReload = lastWidgetReloadAt.map {
                now.timeIntervalSince($0) >= Self.liveReloadMinInterval
            } ?? true
            if dueForReload {
                lastWidgetReloadAt = now
                reload(Self.widgetKind)
            }
        }
    }

    // MARK: - Offers

    private var mayOffer: Bool {
        rerouteSuggestion == nil && heldOffer == nil && switchingRouteID == nil && !holdsSuggestions
    }

    /// Asks about a faster route at the next moment that leaves room for a question.
    func offer(_ suggestion: RerouteSuggestionSnapshot) {
        guard mayOffer else { return }
        heldOffer = HeldOffer(suggestion: suggestion, timeLeft: suggestionLifetime)
        tendOffer()
    }

    /// Shows, hides or drops the waiting offer as the drive goes on.
    func tendOffer() {
        guard var held = heldOffer, switchingRouteID == nil, let engine = activeEngine else { return }
        let now = clock()
        let moment = RouteOfferGate.Moment(
            engine: engine, splitAlong: held.suggestion.splitAlong, isInView: isOfferInView()
        )
        let isShown = rerouteSuggestion != nil
        let verdict = held.gate.update(moment, isShown: isShown, now: now)
        switch verdict {
        case .show:
            heldOffer = held
            guard !isShown else { return }
            let isFirst = offerMemory.offered[held.suggestion.routeID] == nil
            offerMemory.offered[held.suggestion.routeID] = now
            rerouteSuggestion = held.suggestion
            if isFirst { onFirstOffer?(held.suggestion) }
        case .hide:
            if let suggestionExpiresAt, suggestionExpiresAt != .distantFuture {
                let left = suggestionExpiresAt.timeIntervalSince(now)
                guard left > 0 else {
                    expireRerouteSuggestion()
                    return
                }
                held.timeLeft = .seconds(left)
            }
            heldOffer = held
            if isShown { rerouteSuggestion = nil }
        case .drop:
            withdrawOffer()
        }
    }

    /// The offer no longer holds. That is no answer from the driver, so nothing is remembered.
    func withdrawOffer() {
        switchingRouteID = nil
        heldOffer = nil
        offerWaitingSince = nil
        if rerouteSuggestion != nil { rerouteSuggestion = nil }
    }

    /// The driver DELIBERATELY tapped "Stay", which holds for the rest of the drive. UI calls this
    /// instead of setting `rerouteSuggestion = nil`, so the decline is recorded.
    func dismissRerouteSuggestion() {
        if let suggestion = rerouteSuggestion {
            let savings = suggestion.savingsMinutes * 60
            offerMemory.declined[suggestion.routeID] = savings
            if let activeWay {
                stays.noteStay(on: suggestion.routeID, way: activeWay, savingsSeconds: savings, now: clock())
            }
        }
        withdrawOffer()
    }

    /// The offer's time on screen ran out. Once is a driver watching the road, not an answer; a
    /// second time, still untouched, counts as "Stay" for this drive.
    func expireRerouteSuggestion() {
        if let suggestion = rerouteSuggestion, !wasOfferTouched {
            let count = (offerMemory.unanswered[suggestion.routeID] ?? 0) + 1
            offerMemory.unanswered[suggestion.routeID] = count
            if count >= Self.unansweredOffersBeforeStay {
                offerMemory.declined[suggestion.routeID] = suggestion.savingsMinutes * 60
            }
        }
        withdrawOffer()
    }

    /// The driver took the offer. It stays up, without running out, until the way over is known.
    func beginSwitching(to routeID: UUID) {
        switchingRouteID = routeID
        suggestionExpiryTask?.cancel()
    }

    /// A finger on the card keeps it up until it lifts, so the tap counts.
    func offerTouched(_ isDown: Bool) {
        isOfferTouched = isDown
        if isDown { wasOfferTouched = true }
    }

    /// Whether a route still saves enough to be taken, by the rule it was offered under.
    func isStillWorth(_ seconds: TimeInterval, insteadOf current: TimeInterval) -> Bool {
        RerouteEngine.evaluate(
            remainingETASeconds: current, fallbackETASeconds: seconds,
            basePercentage: rerouteInputs?.thresholdPercentage ?? RerouteDefaults.followsSettings,
            hardMinuteFloor: rerouteInputs?.hardMinuteFloor
        ).shouldReroute
    }

    /// With the phone locked no card is up to time out, and a waiting suggestion blocks later ones.
    private func scheduleSuggestionExpiry() {
        suggestionExpiryTask?.cancel()
        suggestionExpiryTask = nil
        isOfferTouched = false
        guard rerouteSuggestion != nil else {
            // An offer that only stepped aside keeps its age.
            if heldOffer == nil { offerWaitingSince = nil }
            suggestionExpiresAt = nil
            return
        }
        if let activeEngine, activeEngine.isNavigating, !activeEngine.isUnderWay {
            offerWaitingSince = offerWaitingSince ?? clock()
            suggestionExpiresAt = .distantFuture
            return
        }
        offerWaitingSince = nil
        let lifetime = heldOffer?.timeLeft ?? suggestionLifetime
        if heldOffer == nil || lifetime == suggestionLifetime { wasOfferTouched = false }
        suggestionExpiresAt = clock().addingTimeInterval(lifetime / Duration.seconds(1))
        suggestionExpiryTask = Task { [weak self] in
            try? await Task.sleep(for: lifetime + .seconds(Self.offerGraceSeconds))
            var held = 0.0
            while !Task.isCancelled, held < Self.longestTouchSeconds, self?.isOfferTouched == true {
                try? await Task.sleep(for: .milliseconds(100))
                held += 0.1
            }
            guard !Task.isCancelled else { return }
            self?.expireRerouteSuggestion()
        }
    }

    /// The car left its parking place. A driver still looking for the keys could not answer, so the
    /// time to do so starts now.
    func droveOff() {
        guard let offerWaitingSince, switchingRouteID == nil else { return }
        if clock().timeIntervalSince(offerWaitingSince) > Self.oldOfferSeconds {
            withdrawOffer()
            reroutePause?.cancel()
        } else {
            scheduleSuggestionExpiry()
        }
    }

    /// Capture the current "Stay" suppression state as a `Sendable` value so the
    /// nonisolated reroute loop can evaluate the cooldown across its `await`
    /// boundary WITHOUT reading the `@MainActor` suppression fields off-actor.
    /// Built on the main actor (these fields are main-actor-isolated), then
    /// handed to `bestReroute`. The race the snapshot closes: a driver tapping
    /// "Stay" (`dismissRerouteSuggestion`) writes these fields on the main actor
    /// at the same instant the post-ETA-fetch continuation reads them on a
    /// cooperative-pool thread.
    func rerouteSuppressionSnapshot() -> RerouteSuppression {
        RerouteSuppression(
            declined: offerMemory.declined,
            quieted: activeWay.map { stays.quieted(on: $0, now: clock()) } ?? [:],
            recoveryAbandonedRouteID: recoveryAbandonedRouteID,
            recoverySplicedAt: recoverySplicedAt
        )
    }

    /// The off-route recovery engine just committed a rejoin splice onto combined
    /// detour+saved-tail geometry. The reroute loop's candidate snapshot and
    /// `activeRouteID` still reflect the PRE-splice session, so without this it can
    /// immediately surface a "faster route" card — contesting the recovery it just
    /// announced and committed, the route the driver effectively abandoned by
    /// deviating. The drive session calls this right after a rejoin with the id
    /// of the route being driven (the abandoned saved route). It records the
    /// abandoned route id and the splice time so the reroute loop suppresses
    /// suggestions for a short cooldown (`rerouteRecoveryCooldown`) — mirroring the
    /// "Stay" dismissed-route suppression, but blanket for the recovery window.
    /// No-op when `routeID` is nil (the recovery wasn't on an identifiable saved
    /// route), since there's then no reroute loop to contest anyway.
    func suppressRerouteAfterRecovery(abandonedRouteID routeID: UUID?, at now: Date = Date()) {
        guard let routeID else { return }
        recoveryAbandonedRouteID = routeID
        recoverySplicedAt = now
    }

    /// Whether a candidate route is currently not to be offered.
    /// `internal` (not `private`) so the cooldown policy is unit-testable.
    /// Delegates to the same pure logic the reroute loop uses via its snapshot,
    /// so the live-state and snapshot paths can never drift.
    func isRerouteSuppressed(routeID: UUID, savingsSeconds: TimeInterval, now: Date = Date()) -> Bool {
        rerouteSuppressionSnapshot().isSuppressed(routeID: routeID, savingsSeconds: savingsSeconds, now: now)
    }

    private func clearDismissedReroute() {
        offerMemory = OfferMemory()
        activeWay = nil
        recoveryAbandonedRouteID = nil
        recoverySplicedAt = nil
    }

    func stopObserving() {
        pollingTask?.cancel()
        rerouteTask?.cancel()

        pollingTask = nil
        rerouteTask = nil

        if isNavigating {
            clearWidgetSession()
        }

        isNavigating = false
        instruction = ""
        stepDistance = ""
        stepDistanceRaw = 0
        etaMinutes = 0
        distanceRemaining = ""
        arrivalTime = ""
        roadName = ""
        maneuverType = "arrow.up"
        followOnInstruction = ""
        followOnManeuverSymbol = ""
        currentSpeedMph = 0
        speedLimitMph = nil
        headingDegrees = nil
        currentCoordinate = nil
        currentPose = nil
        distanceRemainingMeters = 0
        etaSeconds = 0
        hasArrived = false
        activeCommute = nil
        activeDirection = nil
        activeTrip = nil
        activeEngine = nil
        activeRouteCoords = []
        activeRouteID = nil
        rerouteInputs = nil
        rerouteModelContext = nil
        withdrawOffer()
        clearDismissedReroute()
    }

    // MARK: - Widget Session

    /// Write the session identity (commute + destination names) the widget
    /// renders alongside the per-tick ETA, then refresh its timeline.
    private func writeWidgetSession(commute: Commute?, direction: CommuteDirection?, destinationName: String?) {
        // New session — force the next sync to push a fresh ETA to the widget.
        lastWidgetETAMinutes = nil
        // New session — clear the drive-time reload throttle so the first
        // minute-change of the new drive forces an immediate reload (and this
        // session-start reload below seeds the cadence implicitly).
        lastWidgetReloadAt = nil
        // New session — re-arm the one-shot arrival reload for this drive's
        // eventual arrival linger.
        didReloadOnArrival = false
        let resolvedDestination = destinationName ?? Self.commuteEndpointName(commute: commute, direction: direction)

        if let commuteName = commute?.name {
            widgetDefaults?.set(commuteName, forKey: Self.kCommuteName)
        } else {
            // No commute (search nav) — fall back to the widget's default label
            widgetDefaults?.removeObject(forKey: Self.kCommuteName)
        }

        if let resolvedDestination {
            widgetDefaults?.set(resolvedDestination, forKey: Self.kDestinationName)
        } else {
            widgetDefaults?.removeObject(forKey: Self.kDestinationName)
        }

        widgetDefaults?.set(true, forKey: Self.kIsNavigating)
        WidgetCenter.shared.reloadTimelines(ofKind: Self.widgetKind)
    }

    /// Navigation ended. The last value synced to the widget was the just-ended
    /// drive's REMAINING ETA (near-arrival, ~1-2 min) — that's the time left on
    /// a finished drive, NOT the next commute's duration, so carrying it forward
    /// as the idle "Next Commute" ETA is wrong (and the fresh kETAUpdatedAt
    /// stamp keeps isStale false for 30 min, so it's presented as live). Clear
    /// the live ETA on drive end so the widget shows "No ETA yet" until the idle
    /// path (updateIdleCommuteETA / refreshIdleCommuteETA on next foreground or
    /// the background commute-check) repopulates a real pre-drive ETA for the
    /// NEXT commute. The destination/commute name are left in place as harmless
    /// labels that the next idle update overwrites.
    private func clearWidgetSession() {
        lastWidgetETAMinutes = nil
        lastWidgetReloadAt = nil
        didReloadOnArrival = false
        // Drop the terminal live ETA + its stamp (widget renders 0 as "No ETA
        // yet"); do NOT leave the finished drive's remaining minutes posing as
        // the upcoming commute's ETA. After an arrival they are gone already, and
        // what is there is the time of the drive back.
        if widgetDefaults?.bool(forKey: Self.kIsNavigating) == true {
            widgetDefaults?.set(0, forKey: Self.kETAMinutes)
            widgetDefaults?.removeObject(forKey: Self.kETAUpdatedAt)
        }
        widgetDefaults?.set(false, forKey: Self.kIsNavigating)
        WidgetCenter.shared.reloadTimelines(ofKind: Self.widgetKind)
    }

    /// Stale-session guard for launch. If the app was killed mid-drive (OOM /
    /// watchdog), the teardown paths that clear `kIsNavigating` never ran, so the
    /// App Group keeps `kIsNavigating == true` plus a near-arrival ETA with a
    /// recent stamp — and the widget then renders a phantom "Navigating" card
    /// with a finished drive's ~1-2 min remaining presented as a live ETA
    /// indefinitely (the idle refresh only runs when a commute departure is
    /// pending). At launch we are by definition not yet in a live session, so if
    /// `isNavigating` is false reconcile the widget to a known-idle baseline.
    /// Mirrors the Live Activity orphan sweep already run at launch. Safe no-op
    /// when actually navigating (a CarPlay-first relaunch into an active drive),
    /// since the next sync immediately repopulates the live values.
    func reconcileWidgetSessionAtLaunch() {
        guard !isNavigating else { return }
        clearLiveWidget()
    }

    /// The app is closing: nothing will update the widget's drive again.
    func clearLiveWidget() {
        guard widgetDefaults?.bool(forKey: Self.kIsNavigating) == true else { return }
        clearWidgetSession()
    }

    // MARK: - Idle Commute ETA (widget pre-drive)

    /// What the widget shows between drives; nil when no commute is left to show. Ignored while a
    /// drive is under way, so it can't replace the live ETA.
    func updateIdleCommuteETA(_ eta: IdleCommuteETA?) {
        guard !isNavigating || hasArrived else { return }
        guard let eta else {
            let keys = [
                Self.kCommuteName, Self.kDestinationName, Self.kETAMinutes, Self.kETAUpdatedAt,
                Self.kETAIsSaved, Self.kLeavingFrom, Self.kLeavingUntil, Self.kDestinationZone
            ]
            guard keys.contains(where: { widgetDefaults?.object(forKey: $0) != nil }) else { return }
            keys.forEach { widgetDefaults?.removeObject(forKey: $0) }
            WidgetCenter.shared.reloadTimelines(ofKind: Self.widgetKind)
            return
        }
        guard eta.etaMinutes > 0 else { return }
        if eta.isLive {
            CheckedCommute.shared.note(
                commute: eta.commuteName, destination: eta.destinationName, minutes: eta.etaMinutes, at: Date()
            )
        }

        widgetDefaults?.set(eta.commuteName, forKey: Self.kCommuteName)
        widgetDefaults?.set(eta.destinationName, forKey: Self.kDestinationName)
        widgetDefaults?.set(eta.etaMinutes, forKey: Self.kETAMinutes)
        widgetDefaults?.removeObject(forKey: Self.kDestinationZone)
        widgetDefaults?.set(Date().timeIntervalSince1970, forKey: Self.kETAUpdatedAt)
        widgetDefaults?.set(!eta.isLive, forKey: Self.kETAIsSaved)
        widgetDefaults?.set(eta.leaving?.start.timeIntervalSince1970, forKey: Self.kLeavingFrom)
        widgetDefaults?.set(eta.leaving?.end.timeIntervalSince1970, forKey: Self.kLeavingUntil)
        widgetDefaults?.set(false, forKey: Self.kIsNavigating)
        WidgetCenter.shared.reloadTimelines(ofKind: Self.widgetKind)
    }

    /// Endpoint the driver is heading to for a commute direction.
    private static func commuteEndpointName(commute: Commute?, direction: CommuteDirection?) -> String? {
        guard let commute else { return nil }
        return direction == .destinationToOrigin ? commute.origin?.name : commute.destination?.name
    }

    // MARK: - Formatting

    /// Turn-by-turn distance string in the user's unit (miles+feet or
    /// kilometers+meters). Delegates to the single unit-aware formatter; the
    /// `unit` defaults to the persisted preference so existing call sites pick it
    /// up, and tests can pin a unit explicitly.
    nonisolated static func formatDistance(
        _ meters: Double,
        unit: MeasurementUnit = .current
    ) -> String {
        unit.formatNavDistance(meters: meters)
    }

    nonisolated static func formatArrivalTime(
        _ secondsRemaining: TimeInterval,
        now: Date = Date(),
        locale: Locale = .current
    ) -> String {
        let arrival = now.addingTimeInterval(secondsRemaining)
        let formatter = DateFormatter()
        formatter.locale = locale
        // Mirror NavigationEngine.formatArrivalTime: "jmm" is the locale-aware
        // hour:minute template — it resolves to a 12h clock (with AM/PM) or a 24h
        // clock per the locale's own preference, instead of forcing "h:mm a"
        // which renders garbage like "16:00 PM"-equivalents in 24h locales.
        formatter.setLocalizedDateFormatFromTemplate("jmm")
        return formatter.string(from: arrival)
    }
}

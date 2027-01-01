import SwiftUI
import CoreLocation
import Observation

/// Drives Steddi's first-run flow: a small, ordered set of "beats" the user
/// steps through, plus the selections they make along the way.
///
/// The coordinator owns *flow* state only — beat advancement and the
/// in-progress accent/theme/emergency picks. Persistence
/// lives in `@AppStorage`/the theme engine; the coordinator never writes those
/// directly so a mid-flow `steddi://reset-onboarding` can rebuild a fresh
/// coordinator without leaving partial writes behind. `OnboardingView` reads
/// `currentBeat` to decide which subview to show and calls `advance()` /
/// `skipToCompletion()` from the footer.
///
/// Named `Onboarding…` (not a bare `Coordinator`/`Beat`) on purpose — generic
/// top-level names have collided across pillars before.
@Observable
@MainActor
final class OnboardingCoordinator {

    /// The ordered first-run beats. `CaseIterable` order *is* the flow order.
    ///
    /// The showpiece flow leads with *soul* — two showcase beats that say what
    /// Steddi is for before asking for anything — then promotes `theme` (the
    /// delight beat) ahead of `permissions` so the recolor lands while attention
    /// is highest and the system location prompt floats over the freshly tinted
    /// UI. `permissions` keeps its no-top-level-Skip rule; `emergency` stays last
    /// so its footer reads "Get Started".
    enum OnboardingBeat: String, CaseIterable {
        case hero        // 1 — animated route draw across a dark map + wordmark
        case routeRules  // 2 — "your route, your rules" (showcase)
        case turnByTurn  // 3 — Steddi's own turn-by-turn (showcase)
        case theme       // 4 — accent + theme pick — the delight moment
        case permissions // 5 — location, framed in-context (no skip)
        case music       // 6 — optional Spotify connection, only in builds that offer it
        case emergency   // 7 — optional emergency contact

        /// Permissions is the one beat without a top-level Skip: the user makes
        /// an explicit allow/defer choice there rather than skipping past it.
        var allowsSkip: Bool { self != .permissions }

        /// The footer's primary label. The last beat completes onboarding, so it
        /// reads "Get Started" rather than "Next".
        var primaryLabel: String {
            self == OnboardingBeat.allCases.last ? "Get Started" : "Next"
        }

        /// Seconds an untouched showcase beat stays before it turns by itself. The hero waits
        /// on its draw-on, and the ask/delight beats want a deliberate choice.
        var dwell: TimeInterval? {
            switch self {
            case .routeRules: return 8
            case .turnByTurn: return 6
            default: return nil
            }
        }
    }

    /// The beats this flow goes through, in order.
    let beats: [OnboardingBeat]

    init(offersSpotify: Bool) {
        beats = OnboardingBeat.allCases.filter { $0 != .music || offersSpotify }
    }

    /// The beat currently on screen.
    private(set) var currentBeat: OnboardingBeat = .hero

    /// Set when the hero's draw-on finishes (or immediately under Reduce Motion),
    /// so the footer's primary button can pop in on cue.
    var heroAnimationComplete: Bool = false

    /// In-progress accent pick. Persisted to `@AppStorage("accentColor")` by the
    /// theme beat; mirrored here so the live flow can tint itself.
    var selectedAccent: SteddiTheme.AccentOption = SteddiTheme.currentAccentOption

    /// In-progress theme-mode pick. Applied through the engine on completion.
    var selectedTheme: ThemeModeEx = ThemeModeEx.current()

    // MARK: - Pages that turn by themselves

    /// Seconds the current page has been in view, or nil when it waits for Next.
    private(set) var elapsed: TimeInterval?
    /// Another app or a call in front stops the clock.
    var isAppActive = true
    @ObservationIgnored private var turnedItselfAt: Date?

    /// 0 to 1, or nil when the page doesn't turn by itself.
    var autoplayProgress: Double? {
        guard let elapsed, let dwell = currentBeat.dwell else { return nil }
        return min(1, elapsed / dwell)
    }

    func startClock(canAutoplay: Bool) {
        elapsed = canAutoplay && currentBeat.dwell != nil ? 0 : nil
    }

    func stopClock() {
        if elapsed != nil { elapsed = nil }
    }

    /// True when the page has been seen long enough to turn.
    func tick(by seconds: TimeInterval) -> Bool {
        guard isAppActive, let elapsed, let dwell = currentBeat.dwell else { return false }
        self.elapsed = elapsed + seconds
        return elapsed + seconds >= dwell
    }

    func pageTurnedItself(at now: Date = Date()) { turnedItselfAt = now }

    /// A thumb already coming down on Next when the page turns by itself must not press the next page's button.
    func bottomButtonWorks(at now: Date = Date()) -> Bool {
        turnedItselfAt.map { now.timeIntervalSince($0) >= 0.7 } ?? true
    }

    // MARK: - Location

    enum LocationStep {
        case ask, waiting, refused
    }

    private(set) var locationStep = LocationStep.ask

    /// False when iOS has to ask first.
    func continueFromLocation(_ status: CLAuthorizationStatus) -> Bool {
        guard status == .notDetermined else { return true }
        locationStep = .waiting
        return false
    }

    /// True when the page should move on by itself, after a yes.
    func locationAnswered(_ status: CLAuthorizationStatus) -> Bool {
        guard currentBeat == .permissions, locationStep != .ask else { return false }
        switch status {
        case .notDetermined:
            return false
        case .authorizedAlways, .authorizedWhenInUse:
            locationStep = .ask
            return true
        default:
            locationStep = .refused
            return false
        }
    }

    /// The bottom button's words on this page.
    var primaryLabel: String {
        currentBeat == .permissions && locationStep != .refused ? "Continue" : currentBeat.primaryLabel
    }

    // MARK: - Done

    private static let finishedKey = "steddi.setupFinished"

    /// Setup counts as done at the tap, while `hasCompletedOnboarding` also decides what is on screen.
    static func markFinished(in defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: finishedKey)
    }

    /// For an app closed on the last page, after the tap. Called before the first screen is made.
    static func completeInterruptedSetup(in defaults: UserDefaults = .standard) {
        guard defaults.bool(forKey: finishedKey) else { return }
        defaults.removeObject(forKey: finishedKey)
        defaults.set(true, forKey: "hasCompletedOnboarding")
    }

    // MARK: - Transitions

    /// True while a beat transition is in flight, so the footer can disable its
    /// buttons and avoid double-advances during the animation window.
    var isTransitioning: Bool = false

    // MARK: - Beat navigation

    /// True when there is a beat after the current one.
    var hasNextBeat: Bool {
        guard let idx = beats.firstIndex(of: currentBeat) else { return false }
        return idx < beats.count - 1
    }

    /// Move to the next beat, or signal completion when there isn't one.
    /// Returns `true` if the flow advanced, `false` if it's finished (the caller
    /// then flips `hasCompletedOnboarding`).
    @discardableResult
    func advance() -> Bool {
        guard let idx = beats.firstIndex(of: currentBeat), idx < beats.count - 1 else {
            return false
        }
        currentBeat = beats[idx + 1]
        return true
    }

    /// Back to the page before. Returns false on the first one.
    @discardableResult
    func goBack() -> Bool {
        guard let idx = beats.firstIndex(of: currentBeat), idx > 0 else { return false }
        currentBeat = beats[idx - 1]
        return true
    }

    /// Jump straight to the final beat's *next* step — i.e. end the flow. The
    /// caller completes onboarding; this just records intent for any observers.
    func skipToCompletion() {
        currentBeat = beats.last ?? .emergency
    }
}

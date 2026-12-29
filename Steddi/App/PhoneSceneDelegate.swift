import UIKit
import SwiftUI
import SwiftData
import CoreLocation

class PhoneSceneDelegate: UIResponder, UIWindowSceneDelegate {

    var window: UIWindow?

    /// Hosting controller for the SwiftUI tree. Kept so dynamic theme updates
    /// can bump its theme-revision trait override (see `applyThemeRevision`).
    private weak var hostingController: UIViewController?
    private var dynamicThemeObserver: NSObjectProtocol?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }
        #if DEBUG
        // The live map would compete with the tests for the main thread.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            window = UIWindow(windowScene: windowScene)
            window?.rootViewController = UIViewController()
            window?.makeKeyAndVisible()
            return
        }
        #endif
        guard let appDelegate = UIApplication.shared.delegate as? AppDelegate else { return }

        let container = appDelegate.modelContainer
        let rootView = SteddiRootView(storageWarning: appDelegate.storageWarning)
            .modelContainer(container)
            .environment(appDelegate.locationService)
            .environment(appDelegate.offlineCacheService)
            .environment(appDelegate.commuteNotificationService)
            .environment(NavigationStateManager.shared)
            .environment(PendingCommuteStartStore.shared)
            .environment(PendingUIRouteStore.shared)

        let window = UIWindow(windowScene: windowScene)
        switch SteddiTheme.currentThemeModeEx {
        case .dark: window.backgroundColor = .black
        case .light: window.backgroundColor = .white
        case .grey: window.backgroundColor = ThemePalette.grey.surfacePrimary.uiColor
        // Dynamic: match the engine's resolved surface so the launch frame
        // never flashes the wrong polarity mid-transition.
        case .dynamic: window.backgroundColor = ThemeEngine.shared.currentState.surfacePrimary.uiColor
        }
        let hosting = UIHostingController(rootView: rootView)
        window.rootViewController = hosting
        self.hostingController = hosting
        applyThemeRevision()
        window.makeKeyAndVisible()
        self.window = window

        // Single injection point for dynamic theme propagation: every engine
        // step posts `.steddiDynamicThemeUpdated`; bumping the hosting
        // controller's theme-revision trait re-resolves every dynamic
        // `SteddiTheme` color in the SwiftUI tree (HomeView, the nav overlay,
        // every card) against the latest snapshot, without rebuilding state.
        dynamicThemeObserver = NotificationCenter.default.addObserver(
            forName: .steddiDynamicThemeUpdated,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.applyThemeRevision()
        }

        // Handle any URLs passed at launch
        if let url = connectionOptions.urlContexts.first?.url {
            handleURL(url)
        }
    }

    deinit {
        if let dynamicThemeObserver {
            NotificationCenter.default.removeObserver(dynamicThemeObserver)
        }
    }

    /// Mirror the engine's published revision into the hosting controller's
    /// trait overrides. `ThemeRevisionTrait.affectsColorAppearance` makes UIKit
    /// re-invoke every dynamic color provider in the subtree when this changes.
    private func applyThemeRevision() {
        hostingController?.traitOverrides[ThemeRevisionTrait.self] = ThemeEngine.revision
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        guard let url = URLContexts.first?.url else { return }
        handleURL(url)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        // sceneDidDisconnect is NOT termination: UIKit also calls it when the
        // system reclaims a scene to free resources while the app keeps running
        // (Apple: "UIKit may disconnect a scene… this does not indicate the app
        // is quitting"). With multiple-scene support + background location, iOS
        // can reap this window scene mid-drive while navigation continues in
        // NavigationStateManager.shared. So we must NOT kill an active nav Live
        // Activity here — it is meant to outlive the app/scene during a drive.
        //
        // Only reap when there is NO active navigation (e.g. a paused/arrived
        // activity still under its dismissal policy, or a swipe-kill while idle):
        // applicationWillTerminate handles true process death regardless of
        // isNavigating, and the next launch's cleanupOrphanedActivities() sweeps
        // up anything missed.
        //
        // Use the NON-blocking end here: this is a routine scene reclaim, not
        // termination — the process keeps running, so the 2s blocking wait of
        // endActivityImmediately() would needlessly stall the main thread (and
        // any live CarPlay scene). endActivityAsync() self-guards on empty.
        guard !NavigationStateManager.shared.isNavigating else { return }
        LiveActivityService.shared.endActivityAsync()
    }

    private func handleURL(_ url: URL) {
        // Resolve the external (untrusted) URL into a route, then apply it. All
        // parsing lives in `resolveRoute`, which is pure and never traps — see
        // its note on tolerant query parsing. Unrecognized / malformed URLs
        // resolve to nil and are silently ignored here.
        guard let route = Self.resolveRoute(from: url) else { return }
        Self.apply(route)
    }

    /// The intent a `steddi://` deep link resolves to. Separating resolution
    /// (pure, testable, no side effects) from application (touches the shared
    /// stores / NotificationCenter) lets us unit-test the externally-reachable
    /// parsing — including crafted/malformed URLs — without a live UIScene.
    enum DeepLinkRoute: Equatable {
        case navigate(name: String, latitude: Double, longitude: Double)
        case startSpecificCommute(commuteId: UUID, direction: CommuteDirection?)
        case startFirstActiveCommute
        case showPlaces
        case search(query: String)
#if DEBUG
        case testArrival
        case resetOnboarding
#endif
    }

    /// Parse a URL's query items into a `[String: String]` **without trapping**.
    ///
    /// `Dictionary(uniqueKeysWithValues:)` has a documented precondition that
    /// keys be unique and fatal-traps (uncatchable) otherwise. A `steddi://`
    /// URL is fully attacker-controlled (the scheme ships in the release
    /// Info.plist, so any web page / QR code / other app can open it), and can
    /// repeat a query name — e.g. `steddi://search?q=a&q=b` — which would crash
    /// the app, including at cold launch before any UI appears. Every consumer
    /// reads single-valued params via subscript, so first-occurrence-wins is a
    /// sane, non-trapping resolution for duplicates.
    static func queryParams(from url: URL) -> [String: String] {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems else { return [:] }
        var params: [String: String] = [:]
        for item in items {
            guard let value = item.value else { continue }
            // First occurrence wins; ignore later duplicates rather than trap.
            if params[item.name] == nil {
                params[item.name] = value
            }
        }
        return params
    }

    /// Resolve an external URL into a `DeepLinkRoute`, or nil for anything
    /// unrecognized or malformed. Pure and total: never traps on missing /
    /// empty / extra params, duplicate query keys, or unknown hosts.
    static func resolveRoute(from url: URL) -> DeepLinkRoute? {
        // steddi://navigate?lat=X&lng=Y&name=Z
        // steddi://search?q=X
        // steddi://arrive
        let host = url.host ?? ""
        let params = queryParams(from: url)

        switch host {
        case "navigate":
            if let latStr = params["lat"], let lngStr = params["lng"],
               let lat = Double(latStr), let lng = Double(lngStr) {
                let name = params["name"] ?? "Destination"
                return .navigate(name: name, latitude: lat, longitude: lng)
            } else if let commuteIdStr = params["commuteId"], let commuteId = UUID(uuidString: commuteIdStr) {
                // Smart-commute notification "Start Commute" deep link:
                // steddi://navigate?commuteId=<id>&direction=<dir>
                let direction = params["direction"].flatMap(CommuteDirection.init(rawValue:))
                return .startSpecificCommute(commuteId: commuteId, direction: direction)
            }
            return nil
        case "start-commute":
            return .startFirstActiveCommute
        case "places":
            return .showPlaces
        case "search":
            // Ignore a missing/empty query rather than open a blank search.
            if let query = params["q"], !query.isEmpty {
                return .search(query: query)
            }
            return nil
#if DEBUG
        // Developer/QA-only affordances. The "steddi" URL scheme ships in the
        // release Info.plist, so any web page, QR code, or other app could
        // otherwise invoke these to reset a shipping user's onboarding or fake
        // an arrival. Compile them out of release builds — release resolves to
        // nil. Keep the user-facing routes above unguarded.
        case "arrive":
            return .testArrival
        case "reset-onboarding":
            return .resetOnboarding
#endif
        default:
            return nil
        }
    }

    /// Apply a resolved route to the shared stores / NotificationCenter. The
    /// durable stores (rather than a bare post) cover the cold-launch race where
    /// the URL arrives during scene connection, before HomeView attaches its
    /// observers; HomeView drains the stores on appear and reactively.
    private static func apply(_ route: DeepLinkRoute) {
        switch route {
        case let .navigate(name, lat, lng):
            // (CarPlay route-preview "Start Navigation" deep-links here too —
            // see CarPlaySceneDelegate.)
            MainActor.assumeIsolated {
                PendingUIRouteStore.shared.request(
                    .navigate(
                        name: name,
                        coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lng)
                    )
                )
            }
        case let .startSpecificCommute(commuteId, direction):
            MainActor.assumeIsolated {
                PendingCommuteStartStore.shared.request(
                    .specific(commuteId: commuteId, direction: direction)
                )
            }
        case .startFirstActiveCommute:
            // CarPlay dashboard "Start Commute" button.
            MainActor.assumeIsolated {
                PendingCommuteStartStore.shared.request(.firstActive)
            }
        case .showPlaces:
            // CarPlay dashboard "Recent Places" button — foreground on Places.
            MainActor.assumeIsolated {
                PendingUIRouteStore.shared.request(.showPlaces)
            }
        case let .search(query):
            // steddi://search?q=<query> — open in-app search pre-seeded.
            MainActor.assumeIsolated {
                PendingUIRouteStore.shared.request(.search(query: query))
            }
#if DEBUG
        case .testArrival:
            NotificationCenter.default.post(name: .steddiTestArrival, object: nil)
        case .resetOnboarding:
            UserDefaults.standard.set(false, forKey: "hasCompletedOnboarding")
            // Force restart by posting notification
            NotificationCenter.default.post(name: .steddiResetOnboarding, object: nil)
#endif
        }
    }
}

// MARK: - URL Scheme Notifications

extension Notification.Name {
    static let steddiTestArrival = Notification.Name("steddiTestArrival")
    static let steddiResetOnboarding = Notification.Name("steddiResetOnboarding")
}

/// Reactive root view that switches between onboarding and home
private struct SteddiRootView: View {
    let storageWarning: String?

    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx = ThemeModeEx.dynamic.rawValue

    /// Bumped when Reduce Transparency / Increase Contrast toggles so
    /// `SteddiGlass`-backed chrome re-resolves between live glass and the solid
    /// `SteddiTheme` fallback.
    @State private var glassRevision = 0

    var body: some View {
        Group {
            if hasCompletedOnboarding {
                HomeView()
            } else {
                OnboardingView()
            }
        }
        // Propagate the glass revision through the environment instead of
        // `.id(glassRevision)`. The old `.id` reset the entire subtree's
        // IDENTITY on every toggle, which discarded HomeView's navigation @State
        // (GPS feed task, the nav overlay, Live Activity wiring) — silently
        // ending an in-progress drive when the user flipped Reduce Transparency
        // (or, now, Increase Contrast) mid-route. `SteddiGlass.isAvailable` is
        // read imperatively at each `steddiGlass` call site, so the modifier
        // reads `\.glassRevision` to register a SwiftUI dependency: bumping it
        // re-resolves the live-glass ⇄ solid-fallback branch in place, WITHOUT
        // tearing down any view's state. Navigation survives the toggle.
        .environment(\.glassRevision, glassRevision)
        .onReceive(
            NotificationCenter.default.publisher(
                for: UIAccessibility.reduceTransparencyStatusDidChangeNotification
            )
        ) { _ in
            glassRevision &+= 1
        }
        // Increase Contrast (Darker System Colors) also flips
        // `SteddiGlass.isAvailable` via `DisplayModeService.useHighContrast`, so
        // re-resolve glass on its change too — same non-destructive path.
        .onReceive(
            NotificationCenter.default.publisher(
                for: UIAccessibility.darkerSystemColorsStatusDidChangeNotification
            )
        ) { _ in
            glassRevision &+= 1
        }
        .preferredColorScheme(resolvedColorScheme)
        .safeAreaInset(edge: .top) {
            if let storageWarning {
                Label(storageWarning, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote.weight(.semibold))
                    // White-on-red fails WCAG AA body (~3.3–4:1). Use the
                    // AA-correct on-fill token (near-black, ~5.5:1) over the
                    // brand warmRed fill — matching the destructive-CTA and
                    // traffic-badge treatment.
                    .foregroundStyle(SteddiTheme.contrastingForeground(on: SteddiTheme.warmRedRGB))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(SteddiTheme.warmRed, in: Capsule())
                    .padding(.top, 4)
            }
        }
    }

    private var resolvedColorScheme: ColorScheme? {
        // The whole onboarding flow floats on a FIXED dark cinematic backdrop, so
        // the root host must resolve `.dark` for its duration — this is what drives
        // the WINDOW's interface style and therefore the system status-bar glyph
        // polarity (LIGHT clock/wifi/battery over the dark backdrop). A descendant
        // `.preferredColorScheme(.dark)` inside OnboardingView cannot do this: an
        // ancestor preferredColorScheme (this one) shadows the value bubbling up
        // from its child before it reaches the hosting controller, so the bar would
        // stay light-mode (dark glyphs) in the Light/dynamic-day theme. Gating here
        // — at the root, above any inner scheme — is the only place that flips the
        // window. Restored to the app theme the instant the gate flips to Home, so
        // the fall-into-Home morph still lands on the correct app polarity.
        guard hasCompletedOnboarding else { return .dark }

        let mode = ThemeModeEx(rawValue: themeModeEx) ?? .dynamic
        guard mode == .dynamic else { return mode.colorScheme }
        // Observation-tracked read: the body re-evaluates whenever the engine
        // publishes a new state, so chrome follows the continuous solar curve.
        let prefersDarkChrome = ThemeEngine.shared.currentState.prefersDarkChrome
        // Reconcile the status-bar glyph polarity with the ACTUAL map darkness.
        // Chrome follows the engine's continuous smoothstep (surface luminance),
        // while the map cartography follows the BINARY `isDaytime` threshold
        // (SteddiMapView.applyThemeStyle → currentThemeMode.mapInterfaceStyle).
        // Around the day/night transition these two thresholds disagree, so the
        // light-mode (dark) clock/wifi/battery glyphs could sit over a still-dark
        // map at ~1.5:1 — and the system status bar has no scrim to back them.
        // The map is the larger surface the glyphs actually overlay, so never let
        // chrome render lighter than the map: when the map is dark, force `.dark`
        // chrome (LIGHT glyphs) so the status bar always contrasts.
        let mapIsDark = SteddiTheme.currentThemeMode.mapInterfaceStyle == .dark
        if mapIsDark { return .dark }
        return prefersDarkChrome ? .dark : .light
    }
}

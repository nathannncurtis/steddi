import StoreKit
import SwiftUI

/// Steddi's first-run flow: a cinematic-but-fast 4-beat experience that
/// communicates quality in seconds rather than teaching a tutorial.
///
/// Beats (driven by `OnboardingCoordinator`):
///   1. hero        — route draws across a dark map (reuses the nav draw-on renderer)
///   2. permissions — location, framed in-context; notifications deferred to first commute
///   3. theme       — accent + theme pick, the delight moment
///   4. music       — optional Spotify connection, only in builds that offer it
///   5. emergency   — optional emergency contact
///
/// Coexists with the existing `@AppStorage("hasCompletedOnboarding")` gate and
/// the `steddi://reset-onboarding` hook (both in PhoneSceneDelegate). Theme/accent
/// selections are persisted and their change notifications posted only on
/// completion, so the home screen never flashes a stale palette mid-flow. Skip is
/// at the top right of every beat except permissions, where iOS asks its question.
struct OnboardingView: View {
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    @AppStorage("accentColor") private var accentColor = SteddiTheme.AccentOption.lavender.rawValue

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(LocationService.self) private var locationService
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var coordinator = OnboardingCoordinator(offersSpotify: SpotifyAccount.shared.isOffered)
    @State private var showDonation = false
    @State private var tips: [Product] = []

    // MARK: - Autoplay (showcase reel)

    /// Runs the coordinator's clock for a page that turns by itself.
    @State private var autoplayTask: Task<Void, Never>?

    // MARK: - Fall-into-Home settle

    /// True during the final settle: the beat card collapses into the
    /// "Where to?" search-pill silhouette before the root swaps to Home.
    @State private var settling = false
    /// Shared namespace for the morphing glass id — hoisted here so the same
    /// `glassEffectID("onboarding.beatCard")` can morph from the beat card into
    /// the settle pill (a real matchedGeometry tween in one tree).
    @Namespace private var beatCardNamespace

    var body: some View {
        // Force a re-render when the in-flight accent changes so the footer,
        // chrome, and the glass card's live tint recolor during the delight beat.
        let _ = coordinator.selectedAccent
        VStack(spacing: 0) {
            beatContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .simultaneousGesture(DragGesture(minimumDistance: 30).onEnded(turnPage))

            if !settling { footer }
        }
        .background(beatBackground.ignoresSafeArea())
        .overlay(alignment: .topTrailing) { if !settling { skipButton } }
        .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in cancelAutoplay() })
        .overlay(alignment: .top) { settlePill }
        // The entire onboarding flow floats on a FIXED dark cinematic backdrop
        // (beatBackground == .black / the hero's dark map) regardless of the
        // resolved app theme. Pin the onboarding SUBTREE's environment colorScheme
        // to dark so any adaptive content colors resolve for the dark backdrop.
        //
        // NOTE: this does NOT control the system status-bar glyph polarity. The
        // status bar follows the WINDOW's interface style, which the hosting
        // controller resolves from the ROOT's `.preferredColorScheme` — an ancestor
        // preference shadows this descendant one before it reaches the host. The
        // window-level flip that keeps the clock/wifi/battery LIGHT over the dark
        // backdrop in every theme lives at the root (SteddiRootView.resolvedColor
        // Scheme returns `.dark` while onboarding is active). See that comment.
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showDonation, onDismiss: beginSettle) {
            DonationView(fromOnboarding: true, products: tips)
        }
        .task { tips = await DonationView.loadTips() }
        .onChange(of: coordinator.currentBeat) { _, beat in
            // Home then opens on the driver's position instead of flying there.
            if beat == .music || beat == .emergency, !locationService.wasNeverAsked {
                locationService.startUpdating()
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            coordinator.isAppActive = phase == .active
        }
        .onChange(of: locationService.authorizationStatus) { _, status in
            guard coordinator.locationAnswered(status) else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                if coordinator.currentBeat == .permissions { advance() }
            }
        }
        .onDisappear { cancelAutoplay() }
    }

    /// The fall-into-Home settle (Option A — visual continuity): the beat card
    /// morphs into a glass "Where to?" pill at the top-bar position, then the root
    /// swaps to Home whose search pill is already glass at the same spot — so the
    /// eye reads the onboarding card as having *become* the search bar. Shares the
    /// beat card's `glassEffectID`/namespace, so it's a true matchedGeometry morph
    /// from card-rect to pill-rect. Skipped under Reduce Motion (instant swap).
    @ViewBuilder
    private var settlePill: some View {
        if settling {
            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.body.weight(.medium))
                        // Use the EXACT glyph token the real Home search pill uses
                        // (HomeView.swift: `SteddiTheme.accent`), not a glyph pinned
                        // to the fixed-dark showcase frost. The settle runs AFTER
                        // `persistSelections()` applies the user's theme, so
                        // `SteddiTheme.accent` (textSafeAccent vs the LIVE
                        // surfacePrimary) resolves to the identical value the Home
                        // pill computes — zero jump at the morph boundary.
                        //
                        // The prior glyph was `legibleText(accent, onSurface:
                        // showcaseFrost=0.22)`, which ALWAYS lightens (the showcase
                        // frost is dark). But the settle pill carries `.mapGlassScrim`
                        // and in LIGHT theme that scrim is a faint light wash, so
                        // neutral `.regular` glass over the dark backdrop composites
                        // to a LIGHT frost (~0.73-0.80) — a lightened glyph there
                        // lands ~1.05-1.27:1 (the wrong direction), below the 3:1
                        // glyph floor. `accent` shifts the CORRECT way per theme:
                        // in Light it darkens (~3.1-3.8:1 on that light frost), in
                        // Dark it lightens (~5.1-7.6:1 on the dark frost) — clearing
                        // the floor with margin in both, the shadow only adding to it.
                        .foregroundStyle(SteddiTheme.accent)
                        .legibleOverMap()
                    Text("Where to?")
                        .font(SteddiTheme.heading(17))
                        // Use the EXACT label token the real Home search pill uses
                        // (HomeView.swift: `SteddiTheme.textPrimary`), the analogue of
                        // the glyph fix above — NOT a label pinned to the fixed-dark
                        // showcase frost. The settle runs AFTER `persistSelections()`
                        // applies the user's theme, so `textPrimary` resolves to the
                        // identical value the Home pill computes (zero jump at the
                        // morph boundary) and shifts the correct way per theme: in
                        // LIGHT it's near-black on the light frost the morph can render
                        // as, in DARK it's near-white on the dark composite — the
                        // `mapGlassScrim` + `legibleOverMap` per-glyph shadow (both
                        // mirrored from Home below) holding it over any backdrop.
                        .foregroundStyle(SteddiTheme.textPrimary)
                        .legibleOverMap()
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                // Mirror the real Home search pill this morphs INTO exactly, so the
                // morph reads as continuous AND stays legible during the settle. The
                // settle renders on the FIXED-dark cinematic backdrop, and by now
                // `persistSelections()` has already set the engine to the user's
                // pick — so in DARK theme `textPrimary` is near-white and neutral
                // `.regular` glass over the dark backdrop renders as a LIGHT frost,
                // collapsing the label to ~1.9:1. The over-map scrim (near-opaque
                // dark in dark theme) keeps the glass dark, and `legibleOverMap`'s
                // per-glyph shadow holds the copy — matching Home's pill so the
                // first morph frames aren't illegible.
                .mapGlassScrim(in: Capsule())
                .steddiGlass(tint: nil, interactive: true, in: Capsule(),
                             fallbackFill: SteddiTheme.surfaceSecondary)
                .glassEffectID("onboarding.beatCard", in: beatCardNamespace)
                .glassEffectTransition(.matchedGeometry)
            }
            .padding(.leading, HomeTopBar.margin)
            .padding(.trailing, HomeTopBar.margin + HomeTopBar.buttonsWidth)
            .padding(.top, HomeTopBar.fieldTop)
            .frame(maxHeight: .infinity, alignment: .top)
            .ignoresSafeArea(edges: .top)
            .transition(.opacity)
            .accessibilityHidden(true)
        }
    }

    /// Every beat floats on the FIXED dark cinematic backdrop — the hero over
    /// its own full-bleed dark map, the showcase/ask beats over the showpiece
    /// card's black/accent gradient. A FIXED `.black` (not the adaptive
    /// `surfacePrimary`, which is near-WHITE in the Light theme) keeps the whole
    /// surface — including the status-bar region's backing on the hero — dark in
    /// every theme. With `surfacePrimary` the hero's unsafe-area backing went
    /// light in the Light theme behind the dark map. (The status-bar GLYPH
    /// polarity itself is handled at the root window level — see the root's
    /// `resolvedColorScheme`; this just keeps the SURFACE under it dark.)
    private var beatBackground: Color { .black }

    // MARK: - Beats

    @ViewBuilder
    private var beatContent: some View {
        ZStack {
            switch coordinator.currentBeat {
            case .hero:
                OnboardingHeroView {
                    coordinator.heroAnimationComplete = true
                }
                .transition(beatTransition)

            default:
                // Every non-hero beat lives inside the single morphing Liquid
                // Glass card. The shell persists across beats (shared
                // glassEffectID) and morphs its geometry while the inner copy
                // cross-fades. During the settle the card is removed so the same
                // glass id migrates to the "Where to?" pill (matchedGeometry).
                if !settling {
                    OnboardingShowpieceCard(
                        beat: coordinator.currentBeat,
                        accent: coordinator.selectedAccent.color,
                        autoplayProgress: coordinator.autoplayProgress,
                        beatCardNamespace: beatCardNamespace
                    ) {
                        innerBeatContent
                            .id(coordinator.currentBeat)
                            .transition(beatTransition)
                    }
                    .safeAreaPadding(.top, coordinator.currentBeat.allowsSkip ? 52 : 0)
                }
            }
        }
    }

    /// The copy/controls inside the morphing card for the current beat. These
    /// cross-fade (via `beatTransition`) while the glass shell morphs around them.
    @ViewBuilder
    private var innerBeatContent: some View {
        switch coordinator.currentBeat {
        case .hero:
            EmptyView() // hero never renders inside the card

        case .routeRules:
            OnboardingRouteRulesView(accent: coordinator.selectedAccent)

        case .turnByTurn:
            OnboardingTurnByTurnView(accent: coordinator.selectedAccent)

        case .theme:
            OnboardingThemeView(coordinator: coordinator)

        case .permissions:
            OnboardingPermissionsView(
                isRefused: coordinator.locationStep == .refused, accent: coordinator.selectedAccent
            )

        case .music:
            OnboardingMusicView(coordinator: coordinator)

        case .emergency:
            OnboardingEmergencyView(coordinator: coordinator)
        }
    }

    /// Asymmetric beat transition: gentle fade-in, scale-and-fade out. Collapses
    /// to instant under Reduce Motion (handled by `SteddiMotion` at the call site
    /// that drives `currentBeat`).
    private var beatTransition: AnyTransition {
        .asymmetric(
            insertion: .opacity,
            removal: .scale(scale: 0.96).combined(with: .opacity)
        )
    }

    // MARK: - Footer

    private var footer: some View {
        Button {
            guard coordinator.bottomButtonWorks() else { return }
            HapticService.shared.fire(.uiToggle)
            goForward()
        } label: {
            Text(coordinator.primaryLabel)
                .font(.headline)
                // On-fill label: the brand accents are light/mid-tone
                // hues, so a system-white label (what `.glassProminent`
                // paints) failed WCAG AA on the fill (gold ~2.4:1).
                // `contrastingGlyph` is the luminance-correct on-fill
                // color for the IN-FLIGHT accent (the picks aren't
                // persisted until completion, so `SteddiTheme.onAccent`
                // would lag a beat behind the live recolor).
                .foregroundStyle(coordinator.selectedAccent.contrastingGlyph)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Capsule())
        }
        // The genuine primary CTA: a glass fill in the IN-FLIGHT brand
        // hue (so it glows the user's chosen color live from the delight
        // beat onward) with a luminance-correct on-fill label, instead of
        // `.glassProminent` (which forces a white label that fails AA on
        // the light accents).
        .buttonStyle(.plain)
        // Under Reduce Transparency / Increase Contrast, glass is off:
        // paint a FULLY OPAQUE in-flight-accent capsule (not the default
        // near-white `surfacePrimary` fallback, which would lose the brand
        // accent on the dark cinematic flow). `fallbackProminent` makes the
        // rendered surface exactly the in-flight accent — the same opaque
        // hue `contrastingGlyph` above is computed for — so the on-fill
        // label contrast stays correct (6–9:1) and matches the glass state.
        .steddiGlass(
            tint: coordinator.selectedAccent.color,
            interactive: true,
            in: Capsule(),
            fallbackFill: coordinator.selectedAccent.color,
            fallbackProminent: true
        )
        .disabled(coordinator.isTransitioning)
        // The hero's button keeps its place while the route draws, so it never moves.
        .opacity(showsPrimaryButton ? 1 : 0)
        .allowsHitTesting(showsPrimaryButton)
        .accessibilityHidden(!showsPrimaryButton)
        .animation(SteddiMotion.resolve(.easeOut(duration: 0.3)), value: showsPrimaryButton)
        .padding(.horizontal, 24)
        .padding(.bottom, 32)
        .padding(.top, 8)
    }

    private var showsPrimaryButton: Bool {
        coordinator.currentBeat != .hero || coordinator.heroAnimationComplete
    }

    /// Ends the whole of setup, so it says "Skip setup". Permissions has none, because iOS asks there.
    @ViewBuilder
    private var skipButton: some View {
        if coordinator.currentBeat.allowsSkip {
            Button { skip() } label: {
                Text("Skip setup")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 16)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, 8)
            .padding(.trailing, 12)
            .disabled(coordinator.isTransitioning)
            .transition(.opacity)
            .accessibilityHint("Skips the rest of setup and goes to the app")
        }
    }

    // MARK: - Autoplay control

    /// Never under Reduce Motion, VoiceOver or the accessibility text sizes, which need more time to read.
    private func armAutoplay() {
        cancelAutoplay()
        coordinator.startClock(
            canAutoplay: SteddiMotion.shouldAnimate && !UIAccessibility.isVoiceOverRunning
                && !dynamicTypeSize.isAccessibilitySize
        )
        guard coordinator.elapsed != nil else { return }
        let coordinator = self.coordinator
        autoplayTask = Task { @MainActor in
            var last = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 16_000_000)
                let now = Date()
                // A suspended app comes back with one long step, which is not time spent reading.
                let isDue = coordinator.tick(by: min(0.1, now.timeIntervalSince(last)))
                last = now
                if isDue { break }
            }
            guard !Task.isCancelled else { return }
            coordinator.pageTurnedItself()
            advance()
        }
    }

    private func cancelAutoplay() {
        autoplayTask?.cancel()
        autoplayTask = nil
        coordinator.stopClock()
    }

    // MARK: - Flow control

    /// Next, or iOS's question on the location page.
    private func goForward() {
        guard coordinator.currentBeat == .permissions,
              !coordinator.continueFromLocation(locationService.authorizationStatus) else {
            advance()
            return
        }
        locationService.requestPermission()
    }

    /// Left for the next page and right for the one before. The last page waits for Get Started, and the
    /// location page for an answer to iOS's question.
    private func turnPage(_ swipe: DragGesture.Value) {
        let across = swipe.translation.width
        guard abs(across) > 60, abs(across) > 2 * abs(swipe.translation.height),
              !coordinator.isTransitioning else { return }
        if across > 0 {
            cancelAutoplay()
            animateTurn { coordinator.goBack() }
        } else if showsPrimaryButton, coordinator.hasNextBeat,
                  coordinator.currentBeat != .permissions || !locationService.wasNeverAsked {
            advance()
        }
    }

    /// Advance one beat, or finish the flow when there's no next beat.
    private func advance() {
        guard !coordinator.isTransitioning else { return }
        cancelAutoplay()
        guard coordinator.hasNextBeat else {
            finishFlow()
            return
        }
        animateTurn { coordinator.advance() }
        armAutoplay()
    }

    private func animateTurn(_ turn: () -> Bool) {
        coordinator.isTransitioning = true
        // The card's glass morph rides this same withAnimation, so it's
        // Reduce-Motion-gated automatically (resolves to nil → instant).
        withAnimation(SteddiMotion.resolve(.easeInOut(duration: 0.35))) {
            _ = turn()
        }
        // Re-enable the footer after the transition window (instant under Reduce
        // Motion so it never sticks disabled).
        let delay = reduceMotion ? 0 : 0.4
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            coordinator.isTransitioning = false
        }
    }

    /// Skip the rest of onboarding from any skippable beat.
    private func skip() {
        guard !coordinator.isTransitioning else { return }
        cancelAutoplay()
        persistSelections()
        beginSettle()
    }

    /// Persist selections, post deferred theme/accent notifications, then run the
    /// completion path: the tip sheet when its tips have loaded, and then Home.
    private func finishFlow() {
        persistSelections()
        if tips.isEmpty { beginSettle() } else { showDonation = true }
    }

    /// Write the in-flight accent/theme picks to their shared stores and notify
    /// observers — only now, so the home screen renders the final palette once.
    private func persistSelections() {
        OnboardingCoordinator.markFinished()
        accentColor = coordinator.selectedAccent.rawValue
        NotificationCenter.default.post(name: .steddiAccentColorChanged, object: nil)

        // Route the theme mode through the engine: it persists, syncs the legacy
        // "themeMode" shadow for map surfaces, and posts .steddiThemeModeChanged.
        ThemeEngine.shared.baseMode = coordinator.selectedTheme
    }

    /// Play the fall-into-Home settle (the
    /// beat card morphs into the "Where to?" pill) and *then* flip the gate so the
    /// root swaps to Home — whose search pill is already glass at the same spot —
    /// reading as one continuous move. Under Reduce Motion the morph is skipped and
    /// the gate flips on the next runloop (an instant cross-dissolve to Home).
    private func beginSettle() {
        // Home has no search field at the top in landscape.
        guard SteddiMotion.shouldAnimate, verticalSizeClass != .compact else {
            completeOnboarding()
            return
        }
        withAnimation(TransitionKit.onboardingMorph) {
            settling = true
        }
        // Hold the morph briefly, then hand off to Home.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            completeOnboarding()
        }
    }

    private func completeOnboarding() {
        hasCompletedOnboarding = true
    }
}

#Preview {
    OnboardingView()
        .environment(LocationService())
}

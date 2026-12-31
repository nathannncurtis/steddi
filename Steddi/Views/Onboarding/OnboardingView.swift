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
/// available on every beat except permissions, where the user makes an explicit
/// allow/defer choice.
struct OnboardingView: View {
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    @AppStorage("accentColor") private var accentColor = SteddiTheme.AccentOption.lavender.rawValue

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(LocationService.self) private var locationService

    @State private var coordinator = OnboardingCoordinator(offersSpotify: SpotifyAccount.shared.isOffered)
    @State private var showDonation = false

    // MARK: - Autoplay (showcase reel)

    /// The cancellable per-beat autoplay timer. Keyed to `currentBeat`: tapping
    /// Next or Skip cancels it and advances immediately; it's never armed under
    /// Reduce Motion or VoiceOver (the user advances manually). Lives in the view,
    /// not the coordinator, so the coordinator stays a pure, timer-free model.
    @State private var autoplayTask: Task<Void, Never>?
    /// 0→1 dwell progress for the card's autoplay hairline.
    @State private var autoplayProgress: Double = 0
    /// True while an autoplay dwell is running for the current beat.
    @State private var autoplayActive = false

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

            if !settling { footer }
        }
        .background(beatBackground.ignoresSafeArea())
        .overlay(alignment: .topTrailing) { if !settling { skipIntroButton } }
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
            DonationView(fromOnboarding: true)
        }
        .onChange(of: coordinator.currentBeat) { _, _ in
            armAutoplayIfNeeded()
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
            .padding(.horizontal, 16)
            .padding(.top, 62) // align with Home's top bar (status-bar inset + 8)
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
                        autoplayProgress: autoplayHairlineProgress,
                        beatCardNamespace: beatCardNamespace
                    ) {
                        innerBeatContent
                            .id(coordinator.currentBeat)
                            .transition(beatTransition)
                    }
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
                onContinue: requestLocation,
                onNotNow: { advance() },
                accent: coordinator.selectedAccent,
                onAccentLabel: coordinator.selectedAccent.contrastingGlyph
            )

        case .music:
            OnboardingMusicView(coordinator: coordinator)

        case .emergency:
            OnboardingEmergencyView(coordinator: coordinator)
        }
    }

    /// Progress 0→1 for the card's autoplay hairline, or `nil` when autoplay is
    /// not armed for this beat (so the hairline is hidden). Driven by the per-beat
    /// autoplay `Task` below.
    private var autoplayHairlineProgress: Double? {
        autoplayActive ? autoplayProgress : nil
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

    @ViewBuilder
    private var footer: some View {
        VStack(spacing: 16) {
            // The hero's primary button waits for the draw-on to finish; other
            // beats show it immediately.
            if showsPrimaryButton {
                Button {
                    HapticService.shared.fire(.uiToggle)
                    advance()
                } label: {
                    Text(coordinator.currentBeat.primaryLabel)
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
                .transition(.opacity)
            }

            // One skip control per beat. The autoplay showcase beats use the
            // top-right "Skip setup" affordance instead (alongside "Next"), so we
            // suppress the footer skip there to avoid two identical controls.
            if coordinator.currentBeat.allowsSkip && !coordinator.currentBeat.autoAdvances {
                Button("Skip setup") { skip() }
                    .font(.subheadline)
                    // The onboarding hero/card backdrop is a fixed dark cinematic
                    // surface, not theme-colored — so the skip must stay light in
                    // every resolved theme. A theme `textSecondary` would resolve
                    // dark in Light and fail AA on the dark backdrop. Match the
                    // hero copy's near-white (mirrors `skipIntroButton`).
                    .foregroundStyle(.white.opacity(0.85))
                    // The ~20pt subheadline label leaves the bare button far under
                    // the 44pt HIG hit-target floor the rest of the app enforces.
                    // Expand the tappable region to 44pt (visual text unchanged),
                    // matching the floors HomeView / the sheet tabs already pin.
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    .disabled(coordinator.isTransitioning)
                    .accessibilityHint("Skips the rest of setup and goes to the app")
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 32)
        .padding(.top, 8)
    }

    /// Permissions has its own in-card Continue/Not-now buttons, so the footer's
    /// primary is hidden there. The hero shows it only once its animation lands.
    private var showsPrimaryButton: Bool {
        switch coordinator.currentBeat {
        case .permissions: return false
        case .hero: return coordinator.heroAnimationComplete
        default: return true
        }
    }

    /// The single skip control for the autoplaying showcase beats. Labeled
    /// "Skip setup" (not "Skip intro") because it ends the *entire* onboarding —
    /// not just the showcase reel — so the scope is unambiguous. The footer skip
    /// is suppressed on these beats so this is the only skip affordance shown.
    /// Hidden on the hero (footer skip) and on `permissions` (no skip there).
    @ViewBuilder
    private var skipIntroButton: some View {
        if coordinator.currentBeat.autoAdvances {
            Button("Skip setup") { skip() }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 16)
                // The ~20pt label + 8pt vpad landed the hit target at ~36pt, under
                // the 44pt HIG floor the app enforces everywhere else. Pin a 44pt
                // hit region (visual text unchanged) BEFORE the outer edge insets
                // that position it in the top-trailing corner.
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                .padding(.top, 8)
                .padding(.trailing, 12)
                .disabled(coordinator.isTransitioning)
                .transition(.opacity)
                .accessibilityLabel("Skip setup")
                .accessibilityHint("Skips the rest of setup and goes to the app")
        }
    }

    // MARK: - Autoplay control

    /// Arm the per-beat autoplay dwell if this beat auto-advances and motion is
    /// allowed. Cancels any prior dwell first. The dwell drives `autoplayProgress`
    /// 0→1 over `TransitionKit.onboardingBeatDwell`, then advances. Disabled
    /// entirely under Reduce Motion or VoiceOver — the user advances manually.
    private func armAutoplayIfNeeded() {
        cancelAutoplay()
        guard coordinator.currentBeat.autoAdvances,
              SteddiMotion.shouldAnimate,
              !UIAccessibility.isVoiceOverRunning else {
            return
        }
        autoplayActive = true
        autoplayProgress = 0
        let dwell = TransitionKit.onboardingBeatDwell
        let start = Date()
        autoplayTask = Task { @MainActor in
            // Tick the hairline at ~60fps until the dwell elapses, then advance.
            while !Task.isCancelled {
                let elapsed = Date().timeIntervalSince(start)
                autoplayProgress = min(1, elapsed / dwell)
                if elapsed >= dwell { break }
                try? await Task.sleep(nanoseconds: 16_000_000)
            }
            guard !Task.isCancelled else { return }
            autoplayActive = false
            advance()
        }
    }

    /// Cancel the current autoplay dwell (on tap-through, skip, or teardown).
    private func cancelAutoplay() {
        autoplayTask?.cancel()
        autoplayTask = nil
        autoplayActive = false
        autoplayProgress = 0
    }

    // MARK: - Flow control

    /// Advance one beat, or finish the flow when there's no next beat. A user tap
    /// (or the autoplay timer firing) cancels any in-flight dwell first.
    private func advance() {
        guard !coordinator.isTransitioning else { return }
        cancelAutoplay()
        guard coordinator.hasNextBeat else {
            finishFlow()
            return
        }
        coordinator.isTransitioning = true
        // The card's glass morph rides this same withAnimation, so it's
        // Reduce-Motion-gated automatically (resolves to nil → instant).
        withAnimation(SteddiMotion.resolve(.easeInOut(duration: 0.35))) {
            _ = coordinator.advance()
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
        finishFlow()
    }

    /// Request location in-context. Advancing happens immediately — the system
    /// prompt floats over beat 3, and any grant flows into the map later.
    private func requestLocation() {
        locationService.requestPermission()
        advance()
    }

    /// Persist selections, post deferred theme/accent notifications, then run the
    /// completion path (donation sheet, which flips the gate on dismiss).
    private func finishFlow() {
        persistSelections()
        showDonation = true
    }

    /// Write the in-flight accent/theme picks to their shared stores and notify
    /// observers — only now, so the home screen renders the final palette once.
    private func persistSelections() {
        accentColor = coordinator.selectedAccent.rawValue
        NotificationCenter.default.post(name: .steddiAccentColorChanged, object: nil)

        // Route the theme mode through the engine: it persists, syncs the legacy
        // "themeMode" shadow for map surfaces, and posts .steddiThemeModeChanged.
        ThemeEngine.shared.baseMode = coordinator.selectedTheme

        if let phone = coordinator.emergencyContact {
            EmergencyContactStore.shared.save(phone)
        }
    }

    /// After the donation sheet dismisses, play the fall-into-Home settle (the
    /// beat card morphs into the "Where to?" pill) and *then* flip the gate so the
    /// root swaps to Home — whose search pill is already glass at the same spot —
    /// reading as one continuous move. Under Reduce Motion the morph is skipped and
    /// the gate flips on the next runloop (an instant cross-dissolve to Home).
    private func beginSettle() {
        guard SteddiMotion.shouldAnimate else {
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

import SwiftUI

/// The location beat of onboarding: what Steddi uses it for, before iOS asks. The bottom button brings up
/// iOS's question. Notifications are not asked for here; that waits for the first commute.
///
/// The card chrome is supplied by `OnboardingShowpieceCard`, so this view renders only its content column.
struct OnboardingPermissionsView: View {
    /// The driver said No, so the page says what that means.
    var isRefused: Bool
    /// The in-flight pick, which is not stored yet.
    var accent: SteddiTheme.AccentOption = SteddiTheme.currentAccentOption

    @Environment(\.openURL) private var openURL
    @State private var pulse = false

    /// Frost-legible hue for the 64pt focal icon. Like the showcase beats, the
    /// raw mid-tone accent is lifted to a uniform 5.7:1 on the card's dark scrim
    /// (`OnboardingShowcaseFrost`) — preserving the brand hue while clearing the
    /// 3:1 graphical-object floor with margin. The previous raw accent landed
    /// ~1.1:1 on the old LIGHT frost (the focal point all but vanished).
    private var glyphAccent: Color {
        SteddiTheme.legibleText(accent.rgb, onSurface: OnboardingShowcaseFrost.surface).color
    }

    var body: some View {
        card
            .onAppear { animateIn() }
    }

    private var card: some View {
        VStack(spacing: 20) {
            Image(systemName: "location.fill.viewfinder")
                .font(.system(size: 64))
                .foregroundStyle(glyphAccent)
                .opacity(pulse ? 0.6 : 1.0)
                .accessibilityHidden(true)

            VStack(spacing: 10) {
                Text("Let Steddi see where you are")
                    .font(.title2.weight(.bold))
                    .multilineTextAlignment(.center)
                    // Fixed light-on-dark: this card floats on the dark
                    // cinematic backdrop in every theme (theme tokens go
                    // near-black in Light and vanish here).
                    .foregroundStyle(SteddiTheme.onboardingTextPrimary)

                Text(isRefused
                     ? "Steddi can't guide you without your location. You can allow it in Settings."
                     : "Steddi uses your location to guide you and to record your drives, which are saved on this iPhone. To find routes, traffic, speed limits and weather, it sends your location and parts of your route to Apple and public map servers.")
                    .font(.body)
                    .foregroundStyle(SteddiTheme.onboardingTextSecondary)
                    .multilineTextAlignment(.center)
                    // At the largest accessibility text sizes this paragraph would
                    // otherwise rely entirely on the card's outer ScrollView. Let it
                    // shrink modestly so the copy degrades gracefully instead of
                    // forcing the whole card to scroll on first read.
                    .minimumScaleFactor(0.7)
            }

            if isRefused {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                } label: {
                    Text("Open Settings")
                        .font(.headline)
                        .foregroundStyle(accent.contrastingGlyph)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .steddiGlass(
                    tint: accent.color,
                    interactive: true,
                    in: Capsule(),
                    fallbackFill: accent.color,
                    fallbackProminent: true
                )
            }
        }
        .padding(28)
        // Cap the beat copy at the app's Dynamic Type ceiling (.accessibility3 ==
        // SteddiTheme.dynamicTypeCeiling/.accessibilityExtraLarge), the same bound
        // the hero's SteddiTheme.heading() applies via UIFontMetrics, so the raw
        // .title2/.body/.headline/.subheadline styles don't scale unbounded to AX5
        // while the hero stays capped. Copy still scales up to the cap.
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
    }

    private func animateIn() {
        // The looping icon pulse is purely decorative: never start the
        // `repeatForever` animation under Reduce Motion, and leave `pulse`
        // false so the icon stays at full opacity rather than frozen dimmed.
        // (The card's own entrance/morph is owned by the showpiece glass shell.)
        guard SteddiMotion.shouldAnimate else { return }
        withAnimation(.easeInOut(duration: 2).repeatForever(autoreverses: true)) {
            pulse = true
        }
    }
}

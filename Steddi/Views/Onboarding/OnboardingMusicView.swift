import SwiftUI

/// The music beat of onboarding: optionally connect Spotify.
struct OnboardingMusicView: View {
    @Bindable var coordinator: OnboardingCoordinator
    var account: SpotifyAccount = .shared

    @Environment(\.webAuthenticationSession) private var webAuthenticationSession

    private var isConnected: Bool { account.status == .connected }

    private var glyphAccent: Color {
        SteddiTheme.legibleText(coordinator.selectedAccent.rgb,
                                onSurface: OnboardingShowcaseFrost.surface).color
    }

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: isConnected ? "checkmark.circle.fill" : "music.note")
                .font(.system(size: 64))
                .foregroundStyle(glyphAccent)
                .accessibilityHidden(true)

            VStack(spacing: 10) {
                Text(isConnected ? "Spotify connected" : "Your music while you drive")
                    .font(.title2.weight(.bold))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(SteddiTheme.onboardingTextPrimary)

                Text(isConnected
                     ? "The song you play shows on the map while you drive."
                     : "Steddi can show your song while you drive, also in CarPlay. Apple Music works already. Connect Spotify here, or later in Settings. Other music apps show no song in the car.")
                    .font(.body)
                    .foregroundStyle(SteddiTheme.onboardingTextSecondary)
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(0.7)
            }

            SpotifyLogo(height: 32)
                .environment(\.colorScheme, .dark)
                .padding(16)

            if let problem = account.connectProblem, !isConnected {
                Text(problem)
                    .font(.subheadline)
                    .foregroundStyle(SteddiTheme.onboardingTextPrimary)
                    .multilineTextAlignment(.center)
            }

            if !isConnected {
                Button {
                    HapticService.shared.fire(.uiToggle)
                    Task { await account.connect(with: webAuthenticationSession) }
                } label: {
                    Text(account.isConnecting ? "Connecting" : "Connect Spotify")
                        .font(.headline)
                        .foregroundStyle(coordinator.selectedAccent.contrastingGlyph)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .steddiGlass(
                    tint: coordinator.selectedAccent.color,
                    interactive: true,
                    in: Capsule(),
                    fallbackFill: coordinator.selectedAccent.color,
                    fallbackProminent: true
                )
                .disabled(account.isConnecting)
            }
        }
        .padding(28)
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
    }
}

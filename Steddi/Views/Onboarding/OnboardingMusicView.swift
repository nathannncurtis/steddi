import SwiftUI

/// The music beat of onboarding: optionally show Apple Music songs and connect Spotify.
struct OnboardingMusicView: View {
    @Bindable var coordinator: OnboardingCoordinator
    var account: SpotifyAccount = .shared
    var music: NowPlayingService = .shared

    @Environment(\.webAuthenticationSession) private var webAuthenticationSession

    private var isConnected: Bool { account.status == .connected }

    private var glyphAccent: Color {
        SteddiTheme.legibleText(coordinator.selectedAccent.rgb,
                                onSurface: OnboardingShowcaseFrost.surface).color
    }

    private var musicStep: AppleMusicStep { AppleMusicStep(music.musicStatus) }
    private var isReady: Bool { isConnected || musicStep == .done }

    private var message: String {
        switch (musicStep, isConnected) {
        case (.done, true): return "The song you play in Apple Music or Spotify shows on the map while you drive."
        case (.done, false): return "Your Apple Music songs show on the map while you drive. You can connect Spotify too. Other music apps show no song in the car."
        case (_, true): return "The song you play in Spotify shows on the map while you drive."
        case (.openSettings, false): return "Apple Music is off. You can turn it on later in Settings, and connect Spotify here."
        case (.ask, false): return "Steddi can show your song while you drive, also in CarPlay. You can do this later in Settings. Other music apps show no song in the car."
        }
    }

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: isReady ? "checkmark.circle.fill" : "music.note")
                .font(.system(size: 64))
                .foregroundStyle(glyphAccent)
                .accessibilityHidden(true)

            VStack(spacing: 10) {
                Text(isReady ? "Your music is on the map" : "Your music while you drive")
                    .font(.title2.weight(.bold))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(SteddiTheme.onboardingTextPrimary)

                Text(message)
                    .font(.body)
                    .foregroundStyle(SteddiTheme.onboardingTextSecondary)
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(0.7)
            }

            if musicStep == .ask {
                choice("Show Apple Music songs") { await music.askForMusic() }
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
                choice(account.isConnecting ? "Connecting" : "Connect Spotify") {
                    await account.connect(with: webAuthenticationSession)
                }
                .disabled(account.isConnecting)
            }
        }
        .padding(28)
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
    }

    private func choice(_ title: String, action: @escaping @MainActor () async -> Void) -> some View {
        Button {
            HapticService.shared.fire(.uiToggle)
            Task { await action() }
        } label: {
            Text(title)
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
    }
}

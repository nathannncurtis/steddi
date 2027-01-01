import SwiftUI

struct NowPlayingMiniBar: View {
    var service: NowPlayingService = .shared
    var songs: SongCardService = .shared

    var compact: Bool = false

    var textScale: Double = 1
    var highContrast: Bool = false

    @State private var hold = SeekHold()
    @GestureState private var isPressed = false

    /// Apple Music names its own song. Another app's is known only when it is Spotify.
    private var spotifySong: CardSong? {
        guard !service.hasReliableMetadata, let song = songs.song, song.source == .spotify else { return nil }
        return song
    }
    private var title: String? { service.hasReliableMetadata ? service.nowPlayingTitle : spotifySong?.title }
    private var artist: String { service.hasReliableMetadata ? service.nowPlayingArtist : spotifySong?.artist ?? "" }

    /// Apple Music's own paused song keeps its colors, because its Play button sits right there.
    private var isGray: Bool { spotifySong != nil && songs.isPaused }

    private var artSize: CGFloat { compact ? 30 : 36 }
    private var height: CGFloat { compact ? 44 : 52 }

    var body: some View {
        HStack(spacing: compact ? 8 : 10) {
            artwork
                .opacity(isGray ? 0.5 : 1)
                .accessibilityHidden(true)
            labels
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityText)
            Spacer(minLength: 6)
            // Only Apple Music can be controlled; with another app playing, Play would start it on top.
            if service.hasReliableMetadata { playPauseButton }
            // Spotify asks for its mark beside its song names.
            if spotifySong != nil { SpotifyLogo(height: 21) }
        }
        .padding(.horizontal, compact ? 10 : 12)
        .frame(height: height)
        .mapGlassScrim(in: RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium))
        .steddiGlass(
            in: RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium),
            fallbackStrokeOpacity: 0.12
        )
    }

    // MARK: - Artwork

    @ViewBuilder private var artwork: some View {
        if let image = service.nowPlayingArtwork ?? spotifySong?.artwork {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: artSize, height: artSize)
                // Spotify sets the corners of its covers.
                .clipShape(RoundedRectangle(cornerRadius: spotifySong == nil ? 8 : 4))
        } else {
            RoundedRectangle(cornerRadius: 8)
                .fill(SteddiTheme.accentSubtle)
                .frame(width: artSize, height: artSize)
                .overlay(
                    Image(systemName: "music.note")
                        .font(.system(size: artSize * 0.45, weight: .semibold))
                        .foregroundStyle(SteddiTheme.accent)
                )
        }
    }

    // MARK: - Labels

    @ViewBuilder private var labels: some View {
        VStack(alignment: .leading, spacing: 1) {
            if let title {
                Text(title)
                    .font(SteddiTheme.body((compact ? 13 : 14) * textScale, highContrast: highContrast).weight(.semibold))
                    .foregroundStyle(isGray ? SteddiTheme.textSecondary(highContrast: highContrast) : SteddiTheme.textPrimary)
                    .lineLimit(1)
                if !artist.isEmpty {
                    Text(artist)
                        .font(SteddiTheme.body((compact ? 11 : 12) * textScale, highContrast: highContrast))
                        .foregroundStyle(SteddiTheme.textSecondary(highContrast: highContrast))
                        .lineLimit(1)
                }
            } else {
                Text("Now Playing")
                    .font(SteddiTheme.body((compact ? 13 : 14) * textScale, highContrast: highContrast).weight(.semibold))
                    .foregroundStyle(SteddiTheme.textPrimary)
                    .lineLimit(1)
            }
        }
        .legibleOverMap()
    }

    // MARK: - Play / Pause + long-press seek

    var playPauseButton: some View {
        Image(systemName: hold.isSeeking ? "forward.fill" : (service.isPlaying ? "pause.fill" : "play.fill"))
            .font(.system(size: compact ? 16 : 18, weight: .bold))
            .foregroundStyle(SteddiTheme.accent)
            .frame(width: height - (compact ? 12 : 14), height: height - (compact ? 12 : 14))
            .background(Circle().fill(SteddiTheme.accentSubtle))
            .frame(width: 44, height: 44)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isPressed) { _, pressed, _ in pressed = true }
                    .onEnded { _ in
                        guard !hold.didSeek else { return }
                        service.togglePlayPause()
                        HapticService.shared.fire(.uiToggle)
                    }
            )
            // Also when the system takes the touch away, which ends no gesture.
            .onChange(of: isPressed) { _, pressed in
                if pressed {
                    hold.press(
                        start: {
                            service.beginSeeking(forward: true)
                            HapticService.shared.fire(.uiToggle)
                        },
                        stop: { service.endSeeking() }
                    )
                } else {
                    hold.release { service.endSeeking() }
                }
            }
            .onDisappear { hold.release { service.endSeeking() } }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { service.togglePlayPause() }
            .accessibilityLabel(service.isPlaying ? "Pause" : "Play")
            .accessibilityHint("Long press to seek forward")
    }

    private var accessibilityText: String {
        if let title { return "Now playing: " + [title, artist].filter { !$0.isEmpty }.joined(separator: ", ") }
        return "Now playing"
    }
}

#Preview {
    ZStack {
        Color.gray.opacity(0.3).ignoresSafeArea()
        VStack(spacing: 16) {
            NowPlayingMiniBar()
            NowPlayingMiniBar(compact: true)
                .frame(width: 260)
        }
        .padding()
    }
}

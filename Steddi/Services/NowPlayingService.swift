import MediaPlayer
import UIKit
import Observation

/// Whose audio the bar stands for. Only Apple Music can be controlled, and it keeps its last track
/// while another app plays, so a loaded track alone does not mean Apple Music is what is heard.
struct NowPlayingJudge {
    enum Source {
        case none, appleMusic, otherApp
    }

    /// The system still reports other audio for a moment after Apple Music pauses.
    static let musicTail: TimeInterval = 2
    /// A song paused at a drive-through is still the driver's song.
    static let otherAppPause: TimeInterval = 60

    private var wasMusicPlaying = false
    private var musicHeardAt: Date?
    private var otherHeardAt: Date?

    mutating func source(hasTrack: Bool, isMusicPlaying: Bool, isOtherAudio: Bool, now: Date) -> Source {
        if isMusicPlaying || wasMusicPlaying { musicHeardAt = now }
        wasMusicPlaying = isMusicPlaying
        if isMusicPlaying {
            otherHeardAt = nil
            return hasTrack ? .appleMusic : .otherApp
        }
        if isOtherAudio {
            if hasTrack, let musicHeardAt, now.timeIntervalSince(musicHeardAt) < Self.musicTail { return .appleMusic }
            otherHeardAt = now
            return .otherApp
        }
        if let otherHeardAt, now.timeIntervalSince(otherHeardAt) < Self.otherAppPause { return .otherApp }
        // After another app, Play must not start the track Apple Music still holds.
        return hasTrack && otherHeardAt == nil ? .appleMusic : .none
    }
}

/// iOS's own question about Apple Music, and its answer.
@MainActor
struct MusicAccess {
    var status: @MainActor () -> MPMediaLibraryAuthorizationStatus
    var ask: @MainActor () async -> Void
    var isWanted: @MainActor () -> Bool
    /// Touching the player is what makes iOS ask, so it is made only after a yes.
    var player: @MainActor () -> MPMusicPlayerController

    static let live = MusicAccess(
        status: { MPMediaLibrary.authorizationStatus() },
        ask: { await request() },
        isWanted: { UserDefaults.standard.object(forKey: "steddi.showNowPlayingBar") as? Bool ?? true },
        player: { MPMusicPlayerController.systemMusicPlayer }
    )

    /// Not on the main actor, because iOS answers on a thread of its own.
    private nonisolated static func request() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            MPMediaLibrary.requestAuthorization { _ in continuation.resume() }
        }
    }
}

/// What the driver hears, as far as iOS tells.
struct HeardAudio {
    struct Track {
        var title: String
        var artist: String
        var artwork: UIImage?
        /// Zero for a live station.
        var duration: TimeInterval
    }

    var source: NowPlayingJudge.Source
    /// Apple Music is playing, with or without a title.
    var isMusicPlaying: Bool
    /// The system reports sound from another app right now.
    var isOtherAudio: Bool
    var track: Track?
}

/// Manages Now Playing media controls for CarPlay and the phone nav UI.
///
/// iOS shares titles and artwork from Apple Music only, so other apps show as "Now Playing".
@Observable
@MainActor
final class NowPlayingService {
    static let shared = NowPlayingService()

    // MARK: - Published now-playing state (observed by the mini-bar)

    /// Track title — empty when no reliable metadata is available.
    private(set) var nowPlayingTitle: String = ""
    /// Track artist — empty when no reliable metadata is available.
    private(set) var nowPlayingArtist: String = ""
    /// Artwork — Apple Music only; nil for everything else.
    private(set) var nowPlayingArtwork: UIImage?
    /// Whether audio is playing, from Apple Music or another app.
    private(set) var isPlaying: Bool = false
    /// Length of the Apple Music track in seconds. Zero when it has none, such as a live station.
    private(set) var nowPlayingDuration: TimeInterval = 0

    /// Apple Music is what the driver hears, or nothing is and it has a track ready. Only then does the bar
    /// name the track and offer Play and Pause.
    var hasReliableMetadata: Bool { !nowPlayingTitle.isEmpty }

    /// Anything to show in the mini-bar at all — either real metadata or a known
    /// "something is playing" state.
    var hasNowPlaying: Bool { isPlaying || hasReliableMetadata }

    private(set) var musicStatus: MPMediaLibraryAuthorizationStatus

    // MARK: - Internals

    @ObservationIgnored private let commandCenter = MPRemoteCommandCenter.shared()
    @ObservationIgnored private let access: MusicAccess
    @ObservationIgnored private var loadedPlayer: MPMusicPlayerController?
    @ObservationIgnored private var isFollowingPlayer = false
    @ObservationIgnored private var judge = NowPlayingJudge()
    @ObservationIgnored private var stoppedAt: Date?
    @ObservationIgnored private var source = NowPlayingJudge.Source.none
    @ObservationIgnored private var isRegistered = false
    @ObservationIgnored private var isMusicPlaying = false
    @ObservationIgnored private var observers: Set<Observer> = []
    /// Default seek increment in seconds (spec: 15s). Used by long-press skip.
    @ObservationIgnored let seekIncrement: TimeInterval = 15

    init(access: MusicAccess = .live) {
        self.access = access
        musicStatus = access.status()
    }

    // MARK: - Permission

    /// Brings up iOS's question. Never called during a drive.
    func askForMusic() async {
        await access.ask()
        refresh()
    }

    private func readStatus() {
        let status = access.status()
        if musicStatus != status { musicStatus = status }
    }

    /// Nil until the driver has said yes, and while the song is switched off in Settings.
    private var musicPlayer: MPMusicPlayerController? {
        guard access.status() == .authorized, access.isWanted() else { return nil }
        if loadedPlayer == nil { loadedPlayer = access.player() }
        return loadedPlayer
    }

    /// The answer and the switch can change while a screen is already following the music.
    private func followPlayer() {
        let player = observers.isEmpty ? nil : musicPlayer
        guard (player != nil) != isFollowingPlayer else { return }
        isFollowingPlayer = player != nil
        guard let player else {
            loadedPlayer?.endGeneratingPlaybackNotifications()
            NotificationCenter.default.removeObserver(self)
            return
        }
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(playbackStateChanged),
                       name: .MPMusicPlayerControllerPlaybackStateDidChange, object: player)
        nc.addObserver(self, selector: #selector(nowPlayingItemChanged),
                       name: .MPMusicPlayerControllerNowPlayingItemDidChange, object: player)
        player.beginGeneratingPlaybackNotifications()
    }

    // MARK: - Observation lifecycle

    /// The screens that follow playback. One leaving does not stop the other.
    enum Observer {
        case phone, car
    }

    /// Begin observing playback so `isPlaying` / metadata stay current. Call
    /// when the nav UI appears.
    func startObserving(for observer: Observer = .phone) {
        let isFirst = observers.isEmpty
        observers.insert(observer)
        guard isFirst else { return }
        if let stoppedAt, Date().timeIntervalSince(stoppedAt) > SongCardService.handOver { judge = NowPlayingJudge() }
        refresh()
    }

    /// Stop observing. Call when the nav UI disappears.
    func stopObserving(for observer: Observer = .phone) {
        guard observers.remove(observer) != nil, observers.isEmpty else { return }
        stoppedAt = Date()
        followPlayer()
    }

    @objc private func playbackStateChanged() { refresh() }
    @objc private func nowPlayingItemChanged() { refresh() }

    func refresh() {
        readStatus()
        followPlayer()
        let musicPlayer = self.musicPlayer
        let item = musicPlayer?.nowPlayingItem
        let title = item?.title ?? ""
        isMusicPlaying = musicPlayer?.playbackState == .playing
        source = judge.source(
            hasTrack: !title.isEmpty, isMusicPlaying: isMusicPlaying,
            isOtherAudio: AVAudioSession.sharedInstance().isOtherAudioPlaying, now: Date()
        )
        if source == .appleMusic {
            nowPlayingTitle = title
            nowPlayingArtist = item?.artist ?? ""
            nowPlayingArtwork = item?.artwork?.image(at: CGSize(width: 72, height: 72))
            nowPlayingDuration = item?.playbackDuration ?? 0
            isPlaying = isMusicPlaying
        } else {
            nowPlayingTitle = ""
            nowPlayingArtist = ""
            nowPlayingArtwork = nil
            nowPlayingDuration = 0
            isPlaying = source == .otherApp
        }
    }

    /// Asks the music player again only when what is heard no longer matches the bar.
    func followOtherAudio() {
        let isOtherAudio = AVAudioSession.sharedInstance().isOtherAudioPlaying
        switch source {
        case .none: if isOtherAudio { refresh() }
        case .otherApp: if !isOtherAudio { refresh() }
        case .appleMusic: if isOtherAudio != isPlaying { refresh() }
        }
    }

    func heard() -> HeardAudio {
        followOtherAudio()
        return HeardAudio(
            source: source, isMusicPlaying: isMusicPlaying,
            isOtherAudio: AVAudioSession.sharedInstance().isOtherAudioPlaying,
            track: hasReliableMetadata ? HeardAudio.Track(
                title: nowPlayingTitle, artist: nowPlayingArtist,
                artwork: nowPlayingArtwork, duration: nowPlayingDuration
            ) : nil
        )
    }

    /// Seconds into the Apple Music track. The player gives NaN while it has no position.
    var musicPosition: TimeInterval {
        guard let position = musicPlayer?.currentPlaybackTime else { return 0 }
        return position.isFinite ? max(0, position) : 0
    }

    // MARK: - Remote commands

    /// Register for remote commands — call when CarPlay connects or nav starts.
    /// These pass through to whatever audio app is playing; the system routes
    /// them automatically since Steddi isn't itself an audio app.
    func registerCommands() {
        guard !isRegistered else { return }
        isRegistered = true

        commandCenter.playCommand.isEnabled = true
        commandCenter.pauseCommand.isEnabled = true
        commandCenter.togglePlayPauseCommand.isEnabled = true
        commandCenter.nextTrackCommand.isEnabled = true
        commandCenter.previousTrackCommand.isEnabled = true
        commandCenter.seekForwardCommand.isEnabled = true
        commandCenter.seekBackwardCommand.isEnabled = true
        // Long-press skip-to-seek: begin/end seeking bracket a continuous scrub.
        commandCenter.skipForwardCommand.isEnabled = true
        commandCenter.skipBackwardCommand.isEnabled = true
        commandCenter.skipForwardCommand.preferredIntervals = [NSNumber(value: seekIncrement)]
        commandCenter.skipBackwardCommand.preferredIntervals = [NSNumber(value: seekIncrement)]
    }

    // MARK: - Playback control (mini-bar buttons)

    /// Controls Apple Music only. iOS gives no way to control another app's player.
    func togglePlayPause() {
        refresh()
        guard hasReliableMetadata, let musicPlayer else { return }
        if musicPlayer.playbackState == .playing {
            musicPlayer.pause()
        } else {
            musicPlayer.play()
        }
        refresh()
    }

    // MARK: - Long-press skip-to-seek

    /// Begin a continuous seek in the given direction. Mirrors the Control
    /// Center long-press scrub via `beginSeekingCommand`. Apple Music scrubs
    /// directly; other apps receive the routed remote command.
    func beginSeeking(forward: Bool) {
        refresh()
        guard hasReliableMetadata, let musicPlayer else { return }
        let command = forward ? commandCenter.seekForwardCommand : commandCenter.seekBackwardCommand
        command.isEnabled = true
        if forward {
            musicPlayer.endSeeking()
            musicPlayer.beginSeekingForward()
        } else {
            musicPlayer.endSeeking()
            musicPlayer.beginSeekingBackward()
        }
    }

    /// End a continuous seek started by `beginSeeking(forward:)`.
    func endSeeking() {
        musicPlayer?.endSeeking()
    }
}

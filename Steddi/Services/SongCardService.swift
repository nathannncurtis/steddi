import Foundation
import Observation
import UIKit

/// The song on the car's map and on the phone's driving screen.
struct CardSong: Equatable {
    enum Source {
        case appleMusic, spotify
    }

    /// Spotify can still name a song that ended while its answer was on the way.
    static let overrun: TimeInterval = 5

    var source: Source
    var title: String
    var artist: String
    var artwork: UIImage?
    /// Zero for a live station, which has no progress bar.
    var duration: TimeInterval
    var measuredElapsed: TimeInterval
    var measuredAt: Date
    /// False while the sound is paused, such as for a spoken direction.
    var isMoving = true

    private func unclamped(at date: Date) -> TimeInterval {
        isMoving ? measuredElapsed + max(0, date.timeIntervalSince(measuredAt)) : measuredElapsed
    }

    func elapsed(at date: Date) -> TimeInterval { min(duration, max(0, unclamped(at: date))) }

    func progress(at date: Date) -> Double? {
        duration > 0 ? elapsed(at: date) / duration : nil
    }

    func isOver(at date: Date) -> Bool {
        duration > 0 && unclamped(at: date) > duration + Self.overrun
    }

    mutating func setMoving(_ moves: Bool, at date: Date) {
        guard moves != isMoving else { return }
        measuredElapsed = elapsed(at: date)
        measuredAt = date
        isMoving = moves
    }
}

/// When to ask Spotify again. It counts every request against a limit shared by all of Steddi's users.
struct SpotifyPacing {
    /// How soon a skipped song is noticed.
    static let interval: TimeInterval = 30
    static let afterEnd: TimeInterval = 1.5
    static let shortest: TimeInterval = 5
    /// Waits after answers with nothing to show. The first is short because Spotify can hear of a start late.
    static let waitsWithoutSong: [TimeInterval] = [5, 30, 60, 120]

    private var next: Date?
    private var lastAsk: Date?
    private var blockedUntil: Date?
    private var misses = 0

    func isDue(at now: Date) -> Bool {
        guard let next, now >= next else { return false }
        return blockedUntil.map { now >= $0 } ?? true
    }

    /// The drive or the sound started. Spotify's own wait still holds.
    mutating func soundStarted(at now: Date) {
        misses = 0
        next = max(now, lastAsk?.addingTimeInterval(Self.shortest) ?? now)
    }

    mutating func asked(at now: Date) {
        lastAsk = now
        next = nil
    }

    mutating func found(remaining: TimeInterval, at now: Date) {
        misses = 0
        next = now.addingTimeInterval(min(Self.interval, max(Self.shortest, remaining + Self.afterEnd)))
    }

    mutating func foundNothing(at now: Date) {
        next = now.addingTimeInterval(Self.waitsWithoutSong[min(misses, Self.waitsWithoutSong.count - 1)])
        misses += 1
    }

    mutating func toldToWait(_ seconds: TimeInterval, at now: Date) {
        blockedUntil = now.addingTimeInterval(seconds)
        next = blockedUntil
    }

    /// Nothing to ask until sound starts again.
    mutating func stop() { next = nil }
}

/// Decides which song a drive shows: the one the driver hears, when Apple Music or Spotify plays it.
@MainActor
@Observable
final class SongCardService {
    static let shared: SongCardService = {
        let account = SpotifyAccount.shared
        let player = SpotifyPlayer(account: account, transport: SpotifyAccount.liveTransport)
        return SongCardService(
            heard: { NowPlayingService.shared.heard() },
            musicPosition: { NowPlayingService.shared.musicPosition },
            isSpotifyConnected: { account.status == .connected },
            askSpotify: { try await player.current() },
            loadArtwork: { url in
                guard let (data, response) = try? await SpotifyAccount.liveTransport(URLRequest(url: url)),
                      response.statusCode == 200 else { return nil }
                return UIImage(data: data)
            },
            observeMusic: { observes in
                if observes {
                    NowPlayingService.shared.startObserving(for: .car)
                } else {
                    NowPlayingService.shared.stopObserving(for: .car)
                }
            }
        )
    }()

    /// How often Apple Music's own position is read, to follow a jump within the song.
    static let musicCheck: TimeInterval = 5

    private(set) var song: CardSong?
    /// Why Spotify's song did not show on the last drive, for Settings.
    private(set) var problem: String?
    private(set) var roomProblem: String?

    @ObservationIgnored private let heard: @MainActor () -> HeardAudio
    @ObservationIgnored private let musicPosition: @MainActor () -> TimeInterval
    @ObservationIgnored private let isSpotifyConnected: @MainActor () -> Bool
    @ObservationIgnored private let askSpotify: @MainActor () async throws -> SpotifyPlayback?
    @ObservationIgnored private let loadArtwork: @MainActor (URL) async -> UIImage?
    @ObservationIgnored private let observeMusic: @MainActor (Bool) -> Void
    @ObservationIgnored private let isWanted: @MainActor () -> Bool
    @ObservationIgnored private let now: () -> Date

    @ObservationIgnored private var pacing = SpotifyPacing()
    @ObservationIgnored private var wasOtherAppHeard = false
    @ObservationIgnored private var artworkURL: URL?
    @ObservationIgnored private var screens: [Screen: @MainActor () -> Bool] = [:]
    @ObservationIgnored private var ticking: Task<Void, Never>?
    @ObservationIgnored private(set) var asking: Task<Void, Never>?
    @ObservationIgnored private(set) var artworkLoad: Task<Void, Never>?

    init(
        heard: @escaping @MainActor () -> HeardAudio,
        musicPosition: @escaping @MainActor () -> TimeInterval,
        isSpotifyConnected: @escaping @MainActor () -> Bool,
        askSpotify: @escaping @MainActor () async throws -> SpotifyPlayback?,
        loadArtwork: @escaping @MainActor (URL) async -> UIImage?,
        observeMusic: @escaping @MainActor (Bool) -> Void = { _ in },
        isWanted: @escaping @MainActor () -> Bool = {
            UserDefaults.standard.object(forKey: "steddi.showNowPlayingBar") as? Bool ?? true
        },
        now: @escaping () -> Date = { Date() }
    ) {
        self.heard = heard
        self.musicPosition = musicPosition
        self.isSpotifyConnected = isSpotifyConnected
        self.askSpotify = askSpotify
        self.loadArtwork = loadArtwork
        self.observeMusic = observeMusic
        self.isWanted = isWanted
        self.now = now
    }

    // MARK: - Drive

    /// The screens that show the song. One leaving does not stop the other.
    enum Screen {
        case phone, car
    }

    /// Follows the music until `stop`. Nothing is asked while no screen shows Steddi.
    func start(for screen: Screen = .car, isOnScreen: @escaping @MainActor () -> Bool) {
        screens[screen] = isOnScreen
        guard ticking == nil else { return }
        problem = nil
        roomProblem = nil
        observeMusic(true)
        ticking = Task { [weak self] in
            while !Task.isCancelled {
                if let self, self.screens.values.contains(where: { $0() }) { self.tick() }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func stop(for screen: Screen = .car) {
        guard screens.removeValue(forKey: screen) != nil, screens.isEmpty else { return }
        ticking?.cancel()
        ticking = nil
        observeMusic(false)
        clear()
    }

    private func clear() {
        dropSpotify()
        if song != nil { song = nil }
    }

    private func dropSpotify() {
        wasOtherAppHeard = false
        pacing.stop()
        asking?.cancel()
        asking = nil
        artworkLoad?.cancel()
        artworkLoad = nil
        artworkURL = nil
    }

    // MARK: - Every second

    func tick() {
        guard isWanted() else { return clear() }
        let heard = self.heard()
        let now = self.now()
        switch heard.source {
        case .appleMusic:
            dropSpotify()
            showMusic(heard, at: now)
        case .otherApp where !heard.isMusicPlaying && isSpotifyConnected():
            followSpotify(heard, at: now)
        case .otherApp, .none:
            clear()
            if heard.source == .none, isSpotifyConnected(), problem == nil {
                problem = "On the last drive, Steddi heard no sound from another app."
            }
        }
    }

    func noteCarRoom(_ text: String?) {
        if roomProblem != text { roomProblem = text }
    }

    private func showMusic(_ heard: HeardAudio, at now: Date) {
        guard heard.isMusicPlaying, let track = heard.track else {
            if song != nil { song = nil }
            return
        }
        if let song, song.source == .appleMusic, song.title == track.title, song.artist == track.artist,
           song.duration == track.duration, song.artwork === track.artwork,
           now.timeIntervalSince(song.measuredAt) < Self.musicCheck { return }
        song = CardSong(
            source: .appleMusic, title: track.title, artist: track.artist, artwork: track.artwork,
            duration: track.duration, measuredElapsed: musicPosition(), measuredAt: now
        )
    }

    private func followSpotify(_ heard: HeardAudio, at now: Date) {
        if song?.source == .appleMusic || song?.isOver(at: now) == true { song = nil }
        if song != nil, song?.isMoving != heard.isOtherAudio { song?.setMoving(heard.isOtherAudio, at: now) }
        if heard.isOtherAudio, !wasOtherAppHeard { pacing.soundStarted(at: now) }
        wasOtherAppHeard = heard.isOtherAudio
        guard heard.isOtherAudio, asking == nil, pacing.isDue(at: now) else { return }
        pacing.asked(at: now)
        asking = Task { [weak self] in await self?.ask() }
    }

    // MARK: - Spotify

    private func ask() async {
        do {
            let playback = try await askSpotify()
            guard !Task.isCancelled else { return }
            asking = nil
            if let playback, playback.isPlaying, playback.isOnPhone {
                show(playback, at: now())
            } else {
                song = nil
                problem = Self.problem(with: playback)
                pacing.foundNothing(at: now())
            }
        } catch {
            guard !Task.isCancelled else { return }
            asking = nil
            problem = Self.problem(error)
            switch error as? SpotifyProblem {
            case .wait(let seconds):
                pacing.toldToWait(seconds, at: now())
            case .accessLost, .notConnected, .notAllowed:
                song = nil
                pacing.stop()
            case .unavailable, nil:
                pacing.foundNothing(at: now())
            }
        }
    }

    static func problem(with playback: SpotifyPlayback?) -> String {
        guard let playback, playback.isPlaying else { return "On the last drive, Spotify said nothing was playing." }
        return "On the last drive, Spotify said the song was playing on another device (\(playback.deviceType ?? "unknown"))."
    }

    private static func problem(_ error: Error) -> String? {
        switch error as? SpotifyProblem {
        case .wait: return "On the last drive, Spotify asked Steddi to wait."
        case .notAllowed: return "On the last drive, Spotify refused to share this account's songs."
        case .accessLost, .notConnected: return nil
        case .unavailable, nil: return "On the last drive, Spotify didn't answer."
        }
    }

    private func show(_ playback: SpotifyPlayback, at now: Date) {
        problem = nil
        let isSameArtwork = playback.artworkURL == artworkURL
        song = CardSong(
            source: .spotify, title: playback.title, artist: playback.artist,
            artwork: isSameArtwork ? song?.artwork : nil,
            duration: playback.duration, measuredElapsed: playback.elapsed, measuredAt: now
        )
        pacing.found(remaining: playback.duration - playback.elapsed, at: now)
        guard !isSameArtwork || song?.artwork == nil else { return }
        artworkURL = playback.artworkURL
        artworkLoad?.cancel()
        guard let url = playback.artworkURL else { return }
        artworkLoad = Task { [weak self] in
            guard let image = await self?.loadArtwork(url), !Task.isCancelled,
                  let self, self.artworkURL == url else { return }
            self.song?.artwork = image
        }
    }
}

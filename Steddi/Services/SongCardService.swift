import Foundation
import MediaPlayer
import Observation
import UIKit
import os

private let songLog = Logger(subsystem: "to.nathancurtis.steddi", category: "Songs")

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
    static let checksAfterSkip = 2
    /// These tries never leave the phone, so they cost nothing at Spotify.
    static let offlineWait: TimeInterval = 15
    static let longOfflineWait: TimeInterval = 60
    static let longOffline: TimeInterval = 10 * 60
    /// Waits after answers with nothing to show. The first is short because Spotify can hear of a start late.
    static let waitsWithoutSong: [TimeInterval] = [5, 30, 60, 120]

    private var next: Date?
    private var lastAsk: Date?
    private var blockedUntil: Date?
    private var misses = 0
    private var quickChecks = 0
    private var offlineSince: Date?

    func isDue(at now: Date) -> Bool {
        guard let next, now >= next else { return false }
        return blockedUntil.map { now >= $0 } ?? true
    }

    /// The drive or the sound started. Spotify's own wait still holds.
    mutating func soundStarted(at now: Date) {
        misses = 0
        next = max(now, lastAsk?.addingTimeInterval(Self.shortest) ?? now)
    }

    /// The driver may have changed the song while the map was away.
    mutating func cameBack(at now: Date) {
        guard let next else { return }
        self.next = min(next, max(now, lastAsk?.addingTimeInterval(Self.shortest) ?? now))
    }

    mutating func asked(at now: Date) {
        lastAsk = now
        next = nil
    }

    /// Someone who skips a song often skips the next one too.
    mutating func found(remaining: TimeInterval, isSkip: Bool = false, at now: Date) {
        misses = 0
        offlineSince = nil
        if isSkip { quickChecks = Self.checksAfterSkip }
        let interval = quickChecks > 0 ? Self.shortest : Self.interval
        quickChecks = max(0, quickChecks - 1)
        next = now.addingTimeInterval(min(interval, max(Self.shortest, remaining + Self.afterEnd)))
    }

    mutating func foundNothing(at now: Date) {
        next = now.addingTimeInterval(Self.waitsWithoutSong[min(misses, Self.waitsWithoutSong.count - 1)])
        misses += 1
        offlineSince = nil
    }

    mutating func wasOffline(at now: Date) {
        let since = offlineSince ?? now
        offlineSince = since
        let isLong = now.timeIntervalSince(since) >= Self.longOffline
        next = now.addingTimeInterval(isLong ? Self.longOfflineWait : Self.offlineWait)
    }

    mutating func toldToWait(_ seconds: TimeInterval, at now: Date) {
        offlineSince = nil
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
            },
            whyNoSpotify: { account.status == .accessLost ? .spotifyEnded : account.isOffered ? .spotifyNotConnected : .otherApp },
            isMusicAllowed: { MPMediaLibrary.authorizationStatus() == .authorized },
            store: .standard
        )
    }()

    /// How often Apple Music's own position is read, to follow a jump within the song.
    static let musicCheck: TimeInterval = 5

    static let gapKey = "steddi.lastDriveSongGap"
    /// The car and the phone hand the song over during a drive. A longer break is another drive.
    static let handOver: TimeInterval = 60
    private static let savesEvery = 30

    private(set) var song: CardSong?
    /// Why the last drive showed no song, for Settings.
    private(set) var lastGap: SongGap?

    @ObservationIgnored private let heard: @MainActor () -> HeardAudio
    @ObservationIgnored private let musicPosition: @MainActor () -> TimeInterval
    @ObservationIgnored private let isSpotifyConnected: @MainActor () -> Bool
    @ObservationIgnored private let askSpotify: @MainActor () async throws -> SpotifyPlayback?
    @ObservationIgnored private let loadArtwork: @MainActor (URL) async -> UIImage?
    @ObservationIgnored private let observeMusic: @MainActor (Bool) -> Void
    @ObservationIgnored private let isWanted: @MainActor () -> Bool
    @ObservationIgnored private let whyNoSpotify: @MainActor () -> SongGap
    @ObservationIgnored private let isMusicAllowed: @MainActor () -> Bool
    @ObservationIgnored private let store: UserDefaults?
    @ObservationIgnored private let now: () -> Date

    @ObservationIgnored private var tally = SongTally()
    @ObservationIgnored private var counted = 0
    @ObservationIgnored private var stoppedAt: Date?
    @ObservationIgnored private var carHasRoom = true
    /// What Spotify's answers say, nil until they say something.
    @ObservationIgnored private var spotifyGap: SongGap?
    @ObservationIgnored private var emptyAnswers = 0
    @ObservationIgnored private var pacing = SpotifyPacing()
    @ObservationIgnored private var wasOtherAppHeard = false
    @ObservationIgnored private var wasOnScreen = true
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
        whyNoSpotify: @escaping @MainActor () -> SongGap = { .spotifyNotConnected },
        isMusicAllowed: @escaping @MainActor () -> Bool = { true },
        store: UserDefaults? = nil,
        now: @escaping () -> Date = { Date() }
    ) {
        self.heard = heard
        self.musicPosition = musicPosition
        self.isSpotifyConnected = isSpotifyConnected
        self.askSpotify = askSpotify
        self.loadArtwork = loadArtwork
        self.observeMusic = observeMusic
        self.isWanted = isWanted
        self.whyNoSpotify = whyNoSpotify
        self.isMusicAllowed = isMusicAllowed
        self.store = store
        self.now = now
        lastGap = store?.string(forKey: Self.gapKey).flatMap(SongGap.init)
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
        if stoppedAt.map({ now().timeIntervalSince($0) > Self.handOver }) ?? true {
            tally = SongTally()
            carHasRoom = true
        }
        observeMusic(true)
        ticking = Task { [weak self] in
            while !Task.isCancelled {
                if let self { self.beat(isOnScreen: self.screens.values.contains { $0() }) }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func stop(for screen: Screen = .car) {
        guard screens.removeValue(forKey: screen) != nil else { return }
        if screen == .car { carHasRoom = true }
        guard screens.isEmpty else { return }
        ticking?.cancel()
        ticking = nil
        observeMusic(false)
        stoppedAt = now()
        keepVerdict()
        clear()
    }

    private func clear() {
        dropSpotify()
        if song != nil { song = nil }
    }

    private func dropSpotify() {
        wasOtherAppHeard = false
        spotifyGap = nil
        emptyAnswers = 0
        pacing.stop()
        asking?.cancel()
        asking = nil
        artworkLoad?.cancel()
        artworkLoad = nil
        artworkURL = nil
    }

    // MARK: - Every second

    func beat(isOnScreen: Bool) {
        if isOnScreen {
            if !wasOnScreen { pacing.cameBack(at: now()) }
            tick()
        }
        wasOnScreen = isOnScreen
    }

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
        }
        count(heard)
    }

    // MARK: - Why no song showed

    private func count(_ heard: HeardAudio) {
        guard heard.isOtherAudio || heard.isMusicPlaying else { return }
        if song != nil, carHasRoom {
            tally.showed()
        } else {
            tally.missed(song == nil ? gap(heard) : .noRoom)
        }
        counted += 1
        // iOS can close the app before the drive ends.
        if counted.isMultiple(of: Self.savesEvery) { keepVerdict() }
    }

    /// The system does not name the app that plays, so this is the likeliest one.
    private func gap(_ heard: HeardAudio) -> SongGap? {
        if heard.isMusicPlaying { return isMusicAllowed() ? nil : .musicNotAllowed }
        let gap = isSpotifyConnected() ? spotifyGap : whyNoSpotify()
        switch gap {
        case .otherApp, .spotifyNotConnected: return isMusicAllowed() ? gap : .musicNotAllowed
        default: return gap
        }
    }

    private func keepVerdict() {
        let verdict = tally.verdict
        if lastGap != verdict { lastGap = verdict }
        store?.set(verdict?.rawValue, forKey: Self.gapKey)
    }

    func noteCarRoom(_ hasRoom: Bool, _ size: CGSize, safeArea: UIEdgeInsets) {
        guard carHasRoom != hasRoom else { return }
        carHasRoom = hasRoom
        let numbers = [size.width, size.height, safeArea.left, safeArea.top, safeArea.right, safeArea.bottom]
            .map { "\(Int($0))" }.joined(separator: " ")
        songLog.notice("Room for the song: \(hasRoom), width height left top right bottom \(numbers, privacy: .public)")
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
                noteNothing(playback)
                pacing.foundNothing(at: now())
            }
        } catch {
            guard !Task.isCancelled else { return }
            asking = nil
            emptyAnswers = 0
            switch error as? SpotifyProblem {
            case .wait(let seconds):
                spotifyGap = .noAnswer
                pacing.toldToWait(seconds, at: now())
            case .accessLost, .notConnected, .notAllowed:
                song = nil
                spotifyGap = error as? SpotifyProblem == .notAllowed ? .spotifyRefused : nil
                pacing.stop()
            case .offline:
                spotifyGap = .noAnswer
                pacing.wasOffline(at: now())
            case .unavailable, nil:
                spotifyGap = .noAnswer
                pacing.foundNothing(at: now())
            }
        }
    }

    /// Spotify can hear of a start late, so one empty answer says nothing yet.
    private func noteNothing(_ playback: SpotifyPlayback?) {
        if let playback, playback.isPlaying {
            emptyAnswers = 0
            spotifyGap = .otherDevice
        } else {
            emptyAnswers += 1
            spotifyGap = emptyAnswers >= 2 ? .otherApp : nil
        }
    }

    private func show(_ playback: SpotifyPlayback, at now: Date) {
        spotifyGap = nil
        emptyAnswers = 0
        let isSkip = song.map {
            $0.source == .spotify && $0.title != playback.title && $0.duration - $0.elapsed(at: now) > CardSong.overrun
        } ?? false
        let isSameArtwork = playback.artworkURL == artworkURL
        song = CardSong(
            source: .spotify, title: playback.title, artist: playback.artist,
            artwork: isSameArtwork ? song?.artwork : nil,
            duration: playback.duration, measuredElapsed: playback.elapsed, measuredAt: now
        )
        pacing.found(remaining: playback.duration - playback.elapsed, isSkip: isSkip, at: now)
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

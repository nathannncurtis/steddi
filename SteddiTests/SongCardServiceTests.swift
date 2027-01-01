import Foundation
import Testing
import UIKit
@testable import Steddi

@Suite("When Spotify is asked")
struct SpotifyPacingTests {
    private let start = Date(timeIntervalSince1970: 1_780_000_000)
    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    @Test("Asked at the start, then only after half a minute to catch a skip")
    func interval() {
        var pacing = SpotifyPacing()
        #expect(!pacing.isDue(at: start))
        pacing.soundStarted(at: start)
        #expect(pacing.isDue(at: start))
        pacing.asked(at: start)
        #expect(!pacing.isDue(at: at(100)))
        pacing.found(remaining: 180, at: at(1))
        #expect(!pacing.isDue(at: at(30)))
        #expect(pacing.isDue(at: at(31)))
    }

    @Test("Asked just after the song should end")
    func songEnd() {
        var pacing = SpotifyPacing()
        pacing.asked(at: start)
        pacing.found(remaining: 12, at: start)
        #expect(!pacing.isDue(at: at(13)))
        #expect(pacing.isDue(at: at(13.5)))
    }

    @Test("Asked less and less while Spotify has nothing to show")
    func nothingToShow() {
        var pacing = SpotifyPacing()
        var now: TimeInterval = 0
        for wait in [5.0, 30, 60, 120, 120] {
            pacing.asked(at: at(now))
            pacing.foundNothing(at: at(now))
            #expect(!pacing.isDue(at: at(now + wait - 1)))
            #expect(pacing.isDue(at: at(now + wait)))
            now += wait
        }
        pacing.soundStarted(at: at(now + 10))
        #expect(pacing.isDue(at: at(now + 10)))
    }

    @Test("With no signal it tries every 15 seconds, and once a minute after ten minutes")
    func noSignal() {
        var pacing = SpotifyPacing()
        var now: TimeInterval = 0
        while now < 600 {
            pacing.asked(at: at(now))
            pacing.wasOffline(at: at(now))
            #expect(!pacing.isDue(at: at(now + 14)))
            #expect(pacing.isDue(at: at(now + 15)))
            now += 15
        }
        pacing.wasOffline(at: at(now))
        #expect(!pacing.isDue(at: at(now + 59)))
        #expect(pacing.isDue(at: at(now + 60)))

        pacing.foundNothing(at: at(now + 60))
        pacing.wasOffline(at: at(now + 70))
        #expect(pacing.isDue(at: at(now + 85)))
    }

    @Test("Only a request that never left the phone counts as no signal")
    func offlineErrors() {
        #expect(SpotifyProblem.sending(URLError(.notConnectedToInternet)) == .offline)
        #expect(SpotifyProblem.sending(URLError(.timedOut)) == .unavailable)
        #expect(SpotifyProblem.sending(URLError(.networkConnectionLost)) == .unavailable)
    }

    @Test("Sound that stops and starts does not hurry the next request")
    func flicker() {
        var pacing = SpotifyPacing()
        pacing.asked(at: start)
        pacing.soundStarted(at: at(1))
        #expect(!pacing.isDue(at: at(4)))
        #expect(pacing.isDue(at: at(5)))
    }

    @Test("Spotify's own wait holds, whatever starts in the meantime")
    func retryAfter() {
        var pacing = SpotifyPacing()
        pacing.asked(at: start)
        pacing.toldToWait(600, at: start)
        pacing.soundStarted(at: at(60))
        #expect(!pacing.isDue(at: at(599)))
        #expect(pacing.isDue(at: at(600)))
    }
}

@Suite("Song on the car's map")
@MainActor
struct SongCardServiceTests {

    @MainActor
    private final class World {
        let clock = TestClock()
        var source = NowPlayingJudge.Source.none
        var isMusicPlaying = false
        var isOtherAudio = false
        var track: HeardAudio.Track?
        var musicPosition: TimeInterval = 0
        var isConnected = true
        var isWanted = true
        var isMusicAllowed = true
        var whyNoSpotify = SongGap.spotifyNotConnected
        let store = UserDefaults(suiteName: "song-card-tests-\(UUID().uuidString)")!
        var answer: Result<SpotifyPlayback?, SpotifyProblem> = .success(nil)
        var asked = 0
        var isObserving = false
        let cover = UIImage()

        private(set) lazy var service = SongCardService(
            heard: { [unowned self] in
                HeardAudio(
                    source: self.source, isMusicPlaying: self.isMusicPlaying,
                    isOtherAudio: self.isOtherAudio, track: self.track
                )
            },
            musicPosition: { [unowned self] in self.musicPosition },
            isSpotifyConnected: { [unowned self] in self.isConnected },
            askSpotify: { [unowned self] in
                self.asked += 1
                return try self.answer.get()
            },
            loadArtwork: { [unowned self] _ in self.cover },
            observeMusic: { [unowned self] in self.isObserving = $0 },
            isWanted: { [unowned self] in self.isWanted },
            whyNoSpotify: { [unowned self] in self.whyNoSpotify },
            isMusicAllowed: { [unowned self] in self.isMusicAllowed },
            store: store,
            now: { [clock] in clock.now }
        )

        func playAppleMusic(_ title: String, duration: TimeInterval = 200) {
            source = .appleMusic
            isMusicPlaying = true
            isOtherAudio = true
            track = HeardAudio.Track(title: title, artist: "The Lanes", artwork: nil, duration: duration)
        }

        func playOtherApp() {
            source = .otherApp
            isMusicPlaying = false
            isOtherAudio = true
            track = nil
        }

        /// One second of a drive, with any request it makes answered.
        func second() async {
            service.tick()
            await service.asking?.value
            await service.artworkLoad?.value
            clock.advance(1)
        }

        func seconds(_ count: Int) async {
            for _ in 0..<count { await second() }
        }
    }

    private let world = World()

    private func playback(
        _ title: String = "Long Road", elapsed: TimeInterval = 60, duration: TimeInterval = 200,
        isPlaying: Bool = true, isOnPhone: Bool = true
    ) -> SpotifyPlayback {
        SpotifyPlayback(
            title: title, artist: "The Lanes", artworkURL: URL(string: "https://i.scdn.co/image/medium"),
            elapsed: elapsed, duration: duration, isPlaying: isPlaying, isOnPhone: isOnPhone
        )
    }

    @Test("Apple Music shows its song, and Spotify is not asked")
    func appleMusic() async throws {
        world.playAppleMusic("Night Drive")
        world.musicPosition = 50
        world.answer = .success(playback())
        await world.second()
        let song = try #require(world.service.song)
        #expect(song.source == .appleMusic)
        #expect(song.title == "Night Drive")
        #expect(song.progress(at: song.measuredAt) == 0.25)
        await world.seconds(60)
        #expect(world.asked == 0)
    }

    @Test("Paused Apple Music stays in gray for a minute, with its bar standing still")
    func pausedAppleMusic() async throws {
        world.playAppleMusic("Night Drive")
        world.musicPosition = 50
        await world.second()
        world.isMusicPlaying = false
        world.isOtherAudio = false
        await world.seconds(4)
        #expect(!world.service.isPaused)
        await world.seconds(4)
        #expect(world.service.isPaused)
        let song = try #require(world.service.song)
        #expect(song.elapsed(at: world.clock.now) == 51)
        await world.seconds(60)
        #expect(world.service.song == nil)
        #expect(!world.service.isPaused)
    }

    @Test("Apple Music that was paused before the drive does not show")
    func pausedBeforeTheDrive() async {
        world.playAppleMusic("Night Drive")
        world.isMusicPlaying = false
        world.isOtherAudio = false
        await world.second()
        #expect(world.service.song == nil)
    }

    @Test("Playing again takes the gray away, and another app takes the paused song away at once")
    func afterThePause() async {
        world.playAppleMusic("Night Drive")
        await world.second()
        world.isMusicPlaying = false
        world.isOtherAudio = false
        await world.seconds(10)
        world.playAppleMusic("Night Drive")
        await world.second()
        #expect(world.service.song?.isMoving == true)
        #expect(!world.service.isPaused)
        world.isMusicPlaying = false
        world.isOtherAudio = false
        await world.seconds(10)
        world.playOtherApp()
        world.isConnected = false
        await world.second()
        #expect(world.service.song == nil)
    }

    @Test("The old song stays until the next one has its cover, then both change together")
    func changesTogether() async throws {
        world.playOtherApp()
        world.answer = .success(playback(elapsed: 0, duration: 300))
        await world.second()
        world.answer = .success(SpotifyPlayback(
            title: "Next", artist: "The Lanes", artworkURL: URL(string: "https://i.scdn.co/image/next"),
            elapsed: 0, duration: 300, isPlaying: true, isOnPhone: true
        ))
        world.clock.advance(30)
        world.service.tick()
        await world.service.asking?.value
        let loading = try #require(world.service.artworkLoad)
        if world.service.song?.title == "Next" { #expect(world.service.song?.artwork != nil) }
        await loading.value
        #expect(world.service.song?.title == "Next")
        #expect(world.service.song?.artwork === world.cover)
    }

    @Test("The phone keeps its bar back for up to three seconds while the first song is looked up")
    func expecting() async {
        world.playOtherApp()
        world.service.tick()
        #expect(world.service.isExpecting)
        await world.service.asking?.value
        #expect(!world.service.isExpecting)

        world.isOtherAudio = false
        world.answer = .failure(.wait(600))
        await world.seconds(2)
        world.isOtherAudio = true
        await world.seconds(60)
        world.isOtherAudio = false
        await world.second()
        world.isOtherAudio = true
        world.service.tick()
        #expect(world.service.isExpecting)
        await world.seconds(4)
        #expect(!world.service.isExpecting)
    }

    @Test("A jump within an Apple Music song is followed")
    func appleMusicJump() async throws {
        world.playAppleMusic("Night Drive")
        await world.second()
        world.musicPosition = 150
        await world.seconds(6)
        let song = try #require(world.service.song)
        #expect(song.measuredElapsed == 150)
    }

    @Test("Spotify on this phone shows its song and cover")
    func spotify() async throws {
        world.playOtherApp()
        world.answer = .success(playback())
        await world.second()
        let song = try #require(world.service.song)
        #expect(song.source == .spotify)
        #expect(song.title == "Long Road")
        #expect(song.artwork === world.cover)
        #expect(world.asked == 1)
    }

    @Test("Spotify on another device, or paused, is not what this phone plays")
    func spotifyElsewhere() async {
        world.playOtherApp()
        world.answer = .success(playback(isOnPhone: false))
        await world.second()
        #expect(world.asked == 1)
        #expect(world.service.song == nil)
        world.answer = .success(playback(isPlaying: false))
        await world.seconds(6)
        #expect(world.asked == 2)
        #expect(world.service.song == nil)
    }

    @Test("Another app shows no card, connected to Spotify or not")
    func otherApp() async {
        world.playOtherApp()
        await world.second()
        #expect(world.service.song == nil)
        #expect(world.asked == 1)
        world.isConnected = false
        await world.seconds(300)
        #expect(world.service.song == nil)
        #expect(world.asked == 1)
    }

    @Test("An untitled Apple Music station shows no card and does not ask Spotify")
    func untitledStation() async {
        world.playOtherApp()
        world.isMusicPlaying = true
        world.answer = .success(playback())
        await world.seconds(3)
        #expect(world.service.song == nil)
        #expect(world.asked == 0)
    }

    @Test("Starting Apple Music takes the card over at once, and Spotify gets it back when it plays again")
    func whicheverPlays() async {
        world.playOtherApp()
        world.answer = .success(playback())
        await world.second()
        #expect(world.service.song?.source == .spotify)
        world.playAppleMusic("Night Drive")
        await world.second()
        #expect(world.service.song?.source == .appleMusic)
        world.clock.advance(10)
        world.playOtherApp()
        await world.second()
        #expect(world.service.song?.source == .spotify)
    }

    @Test("The bar moves by the clock between requests, stops with the sound and never passes the end")
    func clock() async throws {
        world.playOtherApp()
        world.answer = .success(playback(elapsed: 60, duration: 200))
        await world.seconds(11)
        #expect(world.asked == 1)
        #expect(world.service.song?.elapsed(at: world.clock.now) == 71)

        world.isOtherAudio = false
        await world.seconds(5)
        #expect(world.service.song?.elapsed(at: world.clock.now) == 71)
        #expect(world.asked == 1)

        let song = try #require(world.service.song)
        var moving = song
        moving.setMoving(true, at: world.clock.now)
        #expect(moving.elapsed(at: world.clock.now.addingTimeInterval(500)) == 200)
        #expect(moving.progress(at: world.clock.now.addingTimeInterval(500)) == 1)
    }

    @Test("A song has no bar when its length is unknown")
    func live() async throws {
        world.playAppleMusic("Radio", duration: 0)
        await world.second()
        let song = try #require(world.service.song)
        #expect(song.progress(at: world.clock.now) == nil)
        #expect(!song.isOver(at: world.clock.now.addingTimeInterval(9000)))
    }

    @Test("Ten minutes of songs take about two requests a minute, and the next song shows when one ends")
    func sparing() async {
        world.playOtherApp()
        world.answer = .success(playback(elapsed: 0, duration: 610))
        await world.seconds(600)
        #expect(world.asked <= 21)

        let before = world.asked
        world.answer = .success(playback("Next", elapsed: 0, duration: 200))
        await world.seconds(32)
        #expect(world.asked > before)
        #expect(world.service.song?.title == "Next")
    }

    @Test("Retry-After is obeyed, and the song ends by the clock meanwhile")
    func retryAfter() async {
        world.playOtherApp()
        world.answer = .success(playback(elapsed: 150, duration: 200))
        await world.second()
        world.answer = .failure(.wait(300))
        await world.seconds(40)
        #expect(world.asked == 2)
        #expect(world.service.song?.title == "Long Road")
        await world.seconds(30)
        #expect(world.service.song == nil)
        world.isOtherAudio = false
        await world.second()
        world.isOtherAudio = true
        world.answer = .success(playback())
        await world.seconds(200)
        #expect(world.asked == 2)
        await world.seconds(80)
        #expect(world.asked > 2)
        #expect(world.service.song != nil)
    }

    @Test("Lost access takes the card away and stops asking")
    func accessLost() async {
        world.playOtherApp()
        world.answer = .failure(.accessLost)
        await world.seconds(300)
        #expect(world.service.song == nil)
        #expect(world.asked == 1)
    }

    @Test("Quiet or a switched-off music bar means no card")
    func quiet() async {
        world.playOtherApp()
        world.answer = .success(playback())
        await world.second()
        world.source = .none
        world.isOtherAudio = false
        await world.second()
        #expect(world.service.song == nil)

        world.playOtherApp()
        world.clock.advance(10)
        await world.second()
        #expect(world.service.song != nil)
        world.isWanted = false
        await world.second()
        #expect(world.service.song == nil)
    }

    @Test("Back on the map after skipping a song elsewhere, the new one shows at once")
    func skipWhileAway() async {
        world.playOtherApp()
        world.answer = .success(playback(elapsed: 0, duration: 300))
        await world.seconds(6)
        #expect(world.asked == 1)
        world.service.beat(isOnScreen: false)
        world.answer = .success(playback("Next", elapsed: 3, duration: 300))
        world.service.beat(isOnScreen: true)
        await world.service.asking?.value
        #expect(world.asked == 2)
        #expect(world.service.song?.title == "Next")

        world.service.beat(isOnScreen: false)
        world.service.beat(isOnScreen: true)
        await world.service.asking?.value
        #expect(world.asked == 2)
    }

    @Test("After a skip Spotify is asked twice more, five seconds apart, then at the usual pace")
    func afterSkip() async {
        world.playOtherApp()
        world.answer = .success(playback(elapsed: 0, duration: 300))
        await world.seconds(1)
        world.answer = .success(playback("Next", elapsed: 0, duration: 300))
        await world.seconds(30)
        #expect(world.asked == 2)
        await world.seconds(5)
        #expect(world.asked == 3)
        await world.seconds(5)
        #expect(world.asked == 4)
        await world.seconds(28)
        #expect(world.asked == 4)
    }

    /// A drive of this many seconds, after which the screens are gone.
    private func drive(_ seconds: Int, then more: () async -> Void = {}) async {
        world.service.start(isOnScreen: { false })
        await world.seconds(seconds)
        await more()
        world.service.stop()
        world.clock.advance(3600)
    }

    @Test("After a drive without a song, the reason that lasted longest is kept, also for the next launch")
    func lastDriveReason() async {
        world.playOtherApp()
        world.answer = .success(playback(isOnPhone: false))
        await drive(60)
        #expect(world.service.lastGap == .otherDevice)
        #expect(world.store.string(forKey: SongCardService.gapKey) == SongGap.otherDevice.rawValue)

        world.answer = .failure(.unavailable)
        await drive(60)
        #expect(world.service.lastGap == .noAnswer)

        world.isConnected = false
        await drive(60)
        #expect(world.service.lastGap == .spotifyNotConnected)
        world.whyNoSpotify = .spotifyEnded
        await drive(60)
        #expect(world.service.lastGap == .spotifyEnded)
        world.whyNoSpotify = .otherApp
        world.isMusicAllowed = false
        await drive(60)
        #expect(world.service.lastGap == .musicNotAllowed)
    }

    @Test("Spotify says nothing is playing: only the second answer in a row names another app")
    func nothingTwice() async {
        world.playOtherApp()
        await drive(4)
        #expect(world.service.lastGap == nil)
        await drive(40)
        #expect(world.service.lastGap == .otherApp)
    }

    @Test("A drive that showed its songs leaves no reason, also when it ends in silence")
    func goodDriveClears() async {
        world.playOtherApp()
        world.answer = .success(playback(isOnPhone: false))
        await drive(60)
        #expect(world.service.lastGap != nil)
        world.answer = .success(playback(elapsed: 0, duration: 600))
        await drive(60) {
            world.source = .none
            world.isOtherAudio = false
            await world.seconds(60)
        }
        #expect(world.service.lastGap == nil)
        #expect(world.store.string(forKey: SongCardService.gapKey) == nil)
    }

    @Test("A song the car had no room for is not a song shown")
    func noRoomInTheCar() async {
        world.playAppleMusic("Night Drive", duration: 600)
        await drive(5) {
            world.service.noteCarRoom(false, CGSize(width: 400, height: 240), safeArea: .zero)
            await world.seconds(60)
        }
        #expect(world.service.lastGap == .noRoom)
    }

    @Test("The phone and the car follow the song on their own")
    func twoScreens() {
        world.service.start(for: .phone, isOnScreen: { false })
        world.service.start(isOnScreen: { false })
        world.service.stop(for: .phone)
        #expect(world.isObserving)
        world.service.stop()
        #expect(!world.isObserving)
    }

    @Test("The end of the drive ends it all, and an answer still on its way shows nothing")
    func driveEnds() async {
        world.playOtherApp()
        world.answer = .success(playback())
        world.service.start(isOnScreen: { false })
        #expect(world.isObserving)
        world.service.tick()
        let late = world.service.asking
        world.service.stop()
        await late?.value
        #expect(world.service.song == nil)
        #expect(!world.isObserving)
    }
}

@Suite("Place of the song card")
struct SongCardLayoutTests {
    private static let free = SongCardLayout.Room(isFree: true)
    private static let followOn = SongCardLayout.Room(isFree: true, hasFollowOnTurn: true)

    /// Points. CarPlay draws an 800x480 screen at two pixels a point.
    static let screens: [(CGSize, CGFloat)] = [
        (CGSize(width: 400, height: 240), 215), (CGSize(width: 480, height: 270), 235),
        (CGSize(width: 640, height: 360), 275), (CGSize(width: 640, height: 240), 275),
        (CGSize(width: 800, height: 300), 275), (CGSize(width: 800, height: 480), 275)
    ]

    @Test("The card keeps clear of the turn card, the arrival card and everything right of them", arguments: SongCardLayoutTests.screens)
    func clearOfCards(size: CGSize, column: CGFloat) throws {
        let bounds = CGRect(origin: .zero, size: size)
        for room in [Self.free, Self.followOn] {
            for top: CGFloat in [0, 4, 44] {
                let safeArea = UIEdgeInsets(top: top, left: column, bottom: 4, right: 4)
                guard let frame = SongCardLayout.placement(in: bounds, safeArea: safeArea, room: room)?.frame else { continue }
                let turnCard = CGRect(
                    x: 0, y: top, width: column,
                    height: SongCardLayout.turnCard + (room.hasFollowOnTurn ? SongCardLayout.followOnTurn : 0)
                )
                let arrivalCard = CGRect(
                    x: 0, y: size.height - 4 - SongCardLayout.arrivalCard, width: column, height: SongCardLayout.arrivalCard
                )
                #expect(!frame.intersects(turnCard))
                #expect(!frame.intersects(arrivalCard))
                #expect(frame.maxX < column)
                #expect(frame.minX >= SongCardLayout.sidebar)
            }
        }
    }

    @Test("An 800x480 screen has room for a narrow card, and none once the turn after next shows")
    func smallScreen() throws {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 240)
        let safeArea = UIEdgeInsets(top: 0, left: 215, bottom: 0, right: 0)
        let placement = try #require(SongCardLayout.placement(in: bounds, safeArea: safeArea, room: Self.free))
        #expect(!placement.showsArtwork)
        #expect(SongCardLayout.placement(in: bounds, safeArea: safeArea, room: Self.followOn) == nil)
    }

    @Test("A wide screen shows the card with its cover, also above a longer turn card")
    func wideScreen() throws {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 300)
        let safeArea = UIEdgeInsets(top: 4, left: 275, bottom: 4, right: 4)
        for room in [Self.free, Self.followOn] {
            let placement = try #require(SongCardLayout.placement(in: bounds, safeArea: safeArea, room: room))
            #expect(placement.showsArtwork)
            #expect(placement.frame.width == SongCardLayout.widest)
        }
    }

    @Test("With the sidebar on the right the card starts at the edge")
    func sidebarOnTheRight() throws {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 300)
        let safeArea = UIEdgeInsets(top: 4, left: 226, bottom: 4, right: 53)
        let placement = try #require(SongCardLayout.placement(in: bounds, safeArea: safeArea, room: Self.free))
        #expect(placement.frame.minX == SongCardLayout.edge)
        #expect(placement.frame.maxX < 226)
    }

    @Test("No card while CarPlay shows something else there, or has no column of cards")
    func noRoom() {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 300)
        let cards = UIEdgeInsets(top: 4, left: 275, bottom: 4, right: 4)
        let noCards = UIEdgeInsets(top: 4, left: 53, bottom: 4, right: 4)
        #expect(SongCardLayout.placement(in: bounds, safeArea: cards, room: .init()) == nil)
        let small = CGRect(x: 0, y: 0, width: 480, height: 270)
        #expect(SongCardLayout.placement(in: small, safeArea: noCards, room: Self.free) == nil)
    }

    @Test("A wide car screen has room for the song whatever the safe area says", arguments: [
        UIEdgeInsets.zero, UIEdgeInsets(top: 4, left: 53, bottom: 4, right: 4),
        UIEdgeInsets(top: 44, left: 275, bottom: 4, right: 44)
    ])
    func unreliableSafeArea(safeArea: UIEdgeInsets) throws {
        let bounds = CGRect(x: 0, y: 0, width: 775, height: 291)
        let frame = try #require(SongCardLayout.placement(in: bounds, safeArea: safeArea, room: Self.followOn)?.frame)
        #expect(frame.minX == 53 && frame.maxX == 273)
        #expect(frame.minY > 116 && frame.maxY < 231)
    }
}

@Suite("Song card on the car's map")
@MainActor
struct CarPlaySongCardTests {
    private func service() -> SongCardService {
        SongCardService(
            heard: { HeardAudio(source: .none, isMusicPlaying: false, isOtherAudio: false, track: nil) },
            musicPosition: { 0 }, isSpotifyConnected: { false }, askSpotify: { nil }, loadArtwork: { _ in nil }
        )
    }

    @Test("The card is there only during a drive with room for it, clear of the speedometer, and lets touches through")
    func place() throws {
        let controller = CarPlayMapController()
        controller.engine = { nil }
        controller.isFullScreen = true
        controller.showsSpeed = true
        controller.songs = service()
        controller.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 275, bottom: 0, right: 0)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 800, height: 480)
        defer { window.isHidden = true }
        window.rootViewController = controller
        window.isHidden = false
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        let card = try #require(controller.songCard).view
        #expect(card.isHidden)

        controller.songCardRoom = .init(isFree: true)
        #expect(card.isHidden)
        controller.startNavigation(routeCoords: [TestGrid.at(0, 0), TestGrid.at(0, 500)])
        #expect(!card.isHidden)
        #expect(!card.isUserInteractionEnabled)
        #expect(card.frame.height == SongCardLayout.height)
        #expect(card.frame.maxX < controller.view.safeAreaInsets.left)
        let speedometer = try #require(controller.speedometer)
        #expect(!card.frame.intersects(speedometer.frame))
        #expect(card.alpha == 1)

        controller.songCardRoom = .init()
        #expect(card.alpha == 0)
        controller.songCardRoom = .init(isFree: true)
        #expect(card.alpha == 1)
        controller.stopNavigation()
        #expect(card.isHidden)
    }

    private func settle(until done: () -> Bool) async throws {
        for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(50)) }
    }

    @Test("A song that starts after the car is connected is drawn, its bar moves by itself, and it leaves with the music")
    func drawsSong() async throws {
        let clock = TestClock()
        let begun = clock.now
        let cover = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { _ in }
        var track: HeardAudio.Track?
        let service = SongCardService(
            heard: {
                HeardAudio(
                    source: track == nil ? .none : .appleMusic, isMusicPlaying: track != nil,
                    isOtherAudio: track != nil, track: track
                )
            },
            musicPosition: { 50 + clock.now.timeIntervalSince(begun) }, isSpotifyConnected: { false },
            askSpotify: { nil }, loadArtwork: { _ in nil }, isWanted: { true }, now: { clock.now }
        )
        let slot = CarPlaySongCardSlot(songs: service, in: UIView(), now: { clock.now })
        defer { slot.stop() }
        slot.view.frame = CGRect(x: 0, y: 0, width: 220, height: SongCardLayout.height)
        slot.start(isOnScreen: { true })
        #expect(slot.view.card.isHidden)

        track = HeardAudio.Track(title: "Night Drive", artist: "The Lanes", artwork: cover, duration: 200)
        try await settle { !slot.view.card.isHidden }
        #expect(!slot.view.card.isHidden)
        #expect(slot.view.title.text == "Night Drive")
        #expect(slot.view.artist.text == "The Lanes")
        #expect(slot.view.artwork.image === cover)
        #expect(slot.view.spotifyMark.isHidden)
        #expect(slot.view.bar.progress == 0.25)

        clock.advance(50)
        try await settle { slot.view.bar.progress == 0.5 }
        #expect(slot.view.bar.progress == 0.5)
        slot.view.layoutIfNeeded()
        #expect(abs(slot.view.bar.fill.frame.width - slot.view.bar.frame.width / 2) < 0.5)
        #expect(slot.view.card.bounds.contains(slot.view.bar.frame))
        #expect(slot.view.title.frame.minX > slot.view.artwork.frame.maxX)
        #expect(slot.view.title.frame.maxY <= slot.view.artist.frame.minY)

        track = nil
        try await settle { slot.view.card.isHidden }
        #expect(slot.view.card.isHidden)
    }

    @Test("A Spotify song carries Spotify's mark, clear of its name, and a live station has no bar")
    func spotifyMark() {
        let view = CarPlaySongCardView()
        view.frame = CGRect(x: 0, y: 0, width: 220, height: SongCardLayout.height)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        view.show(CardSong(
            source: .spotify, title: "Long Road", artist: "", artwork: nil,
            duration: 0, measuredElapsed: 0, measuredAt: now
        ), at: now)
        view.layoutIfNeeded()
        #expect(!view.spotifyMark.isHidden)
        #expect(view.bar.isHidden)
        #expect(view.artwork.image != nil)
        #expect(view.title.frame.maxX <= view.spotifyMark.frame.minX - 10.5)
        #expect(view.card.bounds.contains(view.spotifyMark.frame))
    }

    @Test("A paused song is drawn in gray")
    func grayWhenPaused() {
        let view = CarPlaySongCardView()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let song = CardSong(
            source: .appleMusic, title: "Long Road", artist: "The Lanes", artwork: nil,
            duration: 200, measuredElapsed: 0, measuredAt: now
        )
        view.show(song, at: now)
        let playing = view.title.textColor
        view.show(song, isPaused: true, at: now)
        #expect(view.title.textColor != playing)
        #expect(view.artwork.alpha < 1)
        view.show(song, at: now)
        #expect(view.title.textColor == playing)
        #expect(view.artwork.alpha == 1)
    }

    @Test("The small dashboard map has no song card")
    func dashboard() {
        let controller = CarPlayMapController()
        controller.loadViewIfNeeded()
        #expect(controller.songCard == nil)
    }

    @Test("Spotify's logos are in the app")
    func logos() {
        #expect(UIImage(named: "SpotifyFullLogo") != nil)
        #expect(UIImage(named: "SpotifyIconWhite") != nil)
    }
}

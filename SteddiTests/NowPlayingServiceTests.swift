import Testing
import MediaPlayer
@testable import Steddi

/// Verifies the honest-metadata contract and that the seek command surface is
/// safe to drive. The shared service talks to the system music player, which is
/// idle in the test host — so we assert the invariants that hold regardless of
/// what (if anything) is playing rather than mocking MediaPlayer internals.
@Suite("NowPlayingService")
@MainActor
struct NowPlayingServiceTests {

    @Test("metadata is reliable only when a title is present")
    func reliableMetadataRequiresTitle() {
        let service = NowPlayingService.shared
        service.refresh()
        // hasReliableMetadata must never be true with an empty title — that is
        // the guard against showing fabricated chrome for third-party apps.
        if service.hasReliableMetadata {
            #expect(!service.nowPlayingTitle.isEmpty)
        } else {
            #expect(service.nowPlayingTitle.isEmpty)
        }
    }

    @Test("no fabricated metadata in the test host (nothing playing)")
    func noFakeMetadataWhenIdle() {
        let service = NowPlayingService.shared
        service.refresh()
        // The test host isn't playing Apple Music, so there's no reliable
        // metadata; the service must not invent any.
        #expect(!service.hasReliableMetadata)
        #expect(service.nowPlayingTitle.isEmpty)
        #expect(service.nowPlayingArtist.isEmpty)
        #expect(service.nowPlayingArtwork == nil)
    }

    @Test("seek increment defaults to 15 seconds")
    func seekIncrementDefault() {
        #expect(NowPlayingService.shared.seekIncrement == 15)
    }

    @Test("begin/end seeking in both directions is safe to call")
    func seekCommandsDoNotCrash() {
        let service = NowPlayingService.shared
        // Long-press skip-to-seek drives these; they must be safe even with no
        // active media (the routed remote command is simply a no-op).
        service.beginSeeking(forward: true)
        service.endSeeking()
        service.beginSeeking(forward: false)
        service.endSeeking()
        // Reaching here without trapping is the assertion.
        #expect(Bool(true))
    }

    @Test("registering commands enables the skip commands with the seek interval")
    func registerEnablesSkipCommands() {
        let service = NowPlayingService.shared
        service.registerCommands()
        let center = MPRemoteCommandCenter.shared()
        #expect(center.skipForwardCommand.isEnabled)
        #expect(center.skipBackwardCommand.isEnabled)
        #expect(center.skipForwardCommand.preferredIntervals == [NSNumber(value: service.seekIncrement)])
        // Idempotent: a second call is a no-op, commands stay enabled.
        service.registerCommands()
        #expect(center.playCommand.isEnabled)
    }

    @Test("hasNowPlaying reflects play state or reliable metadata")
    func hasNowPlayingContract() {
        let service = NowPlayingService.shared
        service.refresh()
        #expect(service.hasNowPlaying == (service.isPlaying || service.hasReliableMetadata))
    }
}

@Suite("Permission for Apple Music")
@MainActor
struct MusicAccessTests {
    @MainActor private final class Phone {
        var status = MPMediaLibraryAuthorizationStatus.notDetermined
        var answer = MPMediaLibraryAuthorizationStatus.authorized
        var isWanted = true
        var playerUses = 0

        var access: MusicAccess {
            MusicAccess(
                status: { self.status }, ask: { self.status = self.answer }, isWanted: { self.isWanted },
                player: {
                    self.playerUses += 1
                    return MPMusicPlayerController.systemMusicPlayer
                }
            )
        }
    }

    private func drive(_ service: NowPlayingService) {
        service.registerCommands()
        service.startObserving()
        _ = service.heard()
        _ = service.musicPosition
        service.togglePlayPause()
        service.beginSeeking(forward: true)
        service.endSeeking()
        service.stopObserving()
    }

    @Test("A drive never brings up the question about Apple Music")
    func driveNeverAsks() {
        let phone = Phone()
        drive(NowPlayingService(access: phone.access))
        #expect(phone.playerUses == 0)
        phone.status = .denied
        drive(NowPlayingService(access: phone.access))
        #expect(phone.playerUses == 0)
    }

    @Test("With the song switched off, Apple Music is left alone")
    func switchedOff() {
        let phone = Phone()
        phone.status = .authorized
        phone.isWanted = false
        drive(NowPlayingService(access: phone.access))
        #expect(phone.playerUses == 0)
    }

    @Test("After a yes, the songs are followed, also by a screen that was already open")
    func saidYes() async {
        let phone = Phone()
        let service = NowPlayingService(access: phone.access)
        service.startObserving()
        #expect(AppleMusicStep(service.musicStatus) == .ask)
        await service.askForMusic()
        #expect(AppleMusicStep(service.musicStatus) == .done)
        #expect(phone.playerUses == 1)
        service.stopObserving()
    }

    @Test("After a no, the row in Settings leads to iPhone Settings")
    func saidNo() async {
        let phone = Phone()
        phone.answer = .denied
        let service = NowPlayingService(access: phone.access)
        await service.askForMusic()
        #expect(AppleMusicStep(service.musicStatus) == .openSettings)
        #expect(AppleMusicStep(.restricted) == .openSettings)
        #expect(phone.playerUses == 0)
    }
}

@Suite("The play button held down")
@MainActor
struct SeekHoldTests {
    @Test("A press shorter than a second never runs the song forward")
    func shortPress() async {
        let hold = SeekHold(sleep: { _ in await Task.yield() })
        var starts = 0, stops = 0
        hold.press(start: { starts += 1 }, stop: { stops += 1 })
        let pressed = hold.running
        hold.release { stops += 1 }
        await pressed?.value
        #expect(starts == 0 && stops == 0)
        #expect(!hold.didSeek)
    }

    @Test("A hold runs the song forward once and ends by itself when the finger is never lifted")
    func longPress() async {
        var slept: [Duration] = []
        let hold = SeekHold(sleep: { slept.append($0) })
        var starts = 0, stops = 0
        hold.press(start: { starts += 1 }, stop: { stops += 1 })
        await hold.running?.value
        #expect(slept == [.seconds(1), .seconds(10)])
        #expect(starts == 1 && stops == 1)
        #expect(hold.didSeek && !hold.isSeeking)
        hold.release { stops += 1 }
        #expect(stops == 1)
    }
}

@Suite("Whose audio is playing")
struct NowPlayingJudgeTests {
    private let start = Date(timeIntervalSince1970: 1_780_000_000)

    @Test("Another app plays while Apple Music holds a paused track: the bar does not offer to start Apple Music")
    func otherAppOverPausedTrack() {
        var judge = NowPlayingJudge()
        let source = judge.source(hasTrack: true, isMusicPlaying: false, isOtherAudio: true, now: start)
        #expect(source == .otherApp)
    }

    @Test("Pausing Apple Music keeps its button while the system still reports audio")
    func pauseKeepsButton() {
        var judge = NowPlayingJudge()
        _ = judge.source(hasTrack: true, isMusicPlaying: true, isOtherAudio: true, now: start)
        let tail = judge.source(hasTrack: true, isMusicPlaying: false, isOtherAudio: true, now: start.addingTimeInterval(200))
        #expect(tail == .appleMusic)
        let quiet = judge.source(hasTrack: true, isMusicPlaying: false, isOtherAudio: false, now: start.addingTimeInterval(203))
        #expect(quiet == .appleMusic)
    }

    @Test("A short pause keeps the bar for a minute, and then it goes away")
    func otherAppStops() {
        var judge = NowPlayingJudge()
        _ = judge.source(hasTrack: false, isMusicPlaying: false, isOtherAudio: true, now: start)
        let spoken = judge.source(hasTrack: false, isMusicPlaying: false, isOtherAudio: false, now: start.addingTimeInterval(59))
        #expect(spoken == .otherApp)
        let stopped = judge.source(hasTrack: false, isMusicPlaying: false, isOtherAudio: false, now: start.addingTimeInterval(61))
        #expect(stopped == .none)
    }

    @Test("Once another app has played, silence never brings up the track Apple Music still holds")
    func silenceAfterAnotherApp() {
        var judge = NowPlayingJudge()
        _ = judge.source(hasTrack: true, isMusicPlaying: false, isOtherAudio: true, now: start)
        let paused = judge.source(hasTrack: true, isMusicPlaying: false, isOtherAudio: false, now: start.addingTimeInterval(20))
        let stopped = judge.source(hasTrack: true, isMusicPlaying: false, isOtherAudio: false, now: start.addingTimeInterval(600))
        #expect(paused == .otherApp)
        #expect(stopped == .none)
        _ = judge.source(hasTrack: true, isMusicPlaying: true, isOtherAudio: true, now: start.addingTimeInterval(700))
        let music = judge.source(hasTrack: true, isMusicPlaying: false, isOtherAudio: false, now: start.addingTimeInterval(800))
        #expect(music == .appleMusic)
    }

    @Test("Starting Apple Music takes the bar over at once")
    func musicTakesOver() {
        var judge = NowPlayingJudge()
        _ = judge.source(hasTrack: true, isMusicPlaying: false, isOtherAudio: true, now: start)
        let source = judge.source(hasTrack: true, isMusicPlaying: true, isOtherAudio: true, now: start.addingTimeInterval(1))
        #expect(source == .appleMusic)
    }
}

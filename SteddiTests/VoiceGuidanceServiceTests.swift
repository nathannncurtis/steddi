import Testing
import AVFoundation
import Foundation
@testable import Steddi

// .serialized: concurrent AVSpeechSynthesisVoice(identifier:) calls can segfault
// inside Apple's TextToSpeech framework when the simulator's voice db is broken
// (the "[VoiceDBClient] Error fetching voices" condition). Running the
// parameterized cases one at a time avoids the framework race; see crash
// reports Steddi-2026-06-09-233750.ips / -234145.ips (EXC_BAD_ACCESS in
// TextToSpeech on Concurrent Executor threads).
@Suite("VoiceOption", .serialized)
struct VoiceOptionTests {

    @Test("resolve never traps, even with an empty voice catalog", arguments: VoiceOption.allCases)
    func resolveNeverTraps(option: VoiceOption) {
        if let voice = option.resolve() {
            #expect(!voice.identifier.isEmpty)
        }
    }

    // Guards against a regression that makes resolve() always return nil:
    // the fallback chain ends in speechVoices().first, so on any non-empty
    // catalog every option must resolve to something. Only vacuous in the
    // broken-voice-db state where the catalog itself is empty.
    @Test("every option resolves when the voice catalog is non-empty")
    func resolveFindsVoiceOnHealthyCatalog() {
        guard !AVSpeechSynthesisVoice.speechVoices().isEmpty else { return }
        for option in VoiceOption.allCases {
            #expect(option.resolve() != nil, "\(option) should resolve on a non-empty catalog")
        }
    }

    @Test("display names are unique and non-empty")
    func displayNames() {
        let names = VoiceOption.allCases.map(\.displayName)
        #expect(names.allSatisfy { !$0.isEmpty })
        #expect(Set(names).count == names.count)
    }

    @Test("identifiers round-trip through rawValue")
    func rawValueRoundTrip() {
        for option in VoiceOption.allCases {
            #expect(VoiceOption(rawValue: option.rawValue) == option)
        }
    }
}

// MARK: - Spoken distances

@Suite("Spoken distances")
struct SpokenDistanceTests {

    @Test("Feet are rounded to what a person would say")
    func feet() {
        #expect(SpokenText.distancePhrase(meters: 133.2, unit: .miles) == "In 400 feet")
        #expect(SpokenText.distancePhrase(meters: 60, unit: .miles) == "In 200 feet")
        #expect(VoiceGuidanceService.distancePhrase(meters: 100, unit: .miles) == "In 300 feet")
    }

    @Test("Close enough is 'now', never 'in 0 feet'")
    func now() {
        #expect(SpokenText.distancePhrase(meters: 0, unit: .miles) == "Now")
        #expect(SpokenText.distanceAmount(meters: 20, unit: .miles) == nil)
        #expect(SpokenText.distanceAmount(meters: 10, unit: .kilometers) == nil)
    }

    @Test("Fractions of a mile are spoken as fractions")
    func fractions() {
        #expect(SpokenText.distancePhrase(meters: 0.25 * 1609.34, unit: .miles) == "In a quarter mile")
        #expect(SpokenText.distancePhrase(meters: 0.5 * 1609.34, unit: .miles) == "In half a mile")
        #expect(SpokenText.distancePhrase(meters: 0.75 * 1609.34, unit: .miles) == "In three quarters of a mile")
    }

    @Test("1.4 miles is not '1 miles'")
    func oneAndAHalf() {
        #expect(SpokenText.distancePhrase(meters: 1.0 * 1609.34, unit: .miles) == "In 1 mile")
        #expect(SpokenText.distancePhrase(meters: 1.4 * 1609.34, unit: .miles) == "In 1 and a half miles")
        #expect(SpokenText.distancePhrase(meters: 10.95 * 1609.34, unit: .miles) == "In 11 miles")
        #expect(SpokenText.distancePhrase(meters: 10.4 * 1609.34, unit: .miles) == "In 10 miles")
    }

    @Test("Kilometers follow the same bands")
    func kilometers() {
        #expect(SpokenText.distancePhrase(meters: 150, unit: .kilometers) == "In 150 meters")
        #expect(SpokenText.distancePhrase(meters: 437, unit: .kilometers) == "In 400 meters")
        #expect(SpokenText.distancePhrase(meters: 1000, unit: .kilometers) == "In 1 kilometer")
        #expect(SpokenText.distancePhrase(meters: 10_950, unit: .kilometers) == "In 11 kilometers")
    }

    @Test("Road text is expanded so the synthesizer reads words")
    func normalizedRoadText() {
        #expect(SpokenText.normalize("Turn right onto N Hill St") == "Turn right onto North Hill Street")
        #expect(SpokenText.normalize("Merge onto I-70 E") == "Merge onto I 70 East")
        #expect(SpokenText.normalize("Take exit 1A onto 4th St") == "Take exit 1A onto 4th Street")
        #expect(SpokenText.normalize("Turn left onto St Charles Ave") == "Turn left onto Saint Charles Avenue")
        #expect(SpokenText.normalize("Keep left onto US-101 toward Pine Blvd") == "Keep left onto U S 101 toward Pine Boulevard")
        #expect(SpokenText.normalize("Make a U-turn") == "Make a U-turn")
    }
}

// MARK: - Fakes

@MainActor
private final class FakeOutput: SpeechOutput {
    var onEnd: ((Int, Bool) -> Void)?
    private(set) var spoken: [(id: Int, text: String, leadIn: TimeInterval)] = []
    private(set) var active: Int?

    var texts: [String] { spoken.map(\.text) }

    func speak(_ text: String, id: Int, leadIn: TimeInterval) {
        spoken.append((id, text, leadIn))
        active = id
    }

    func stopSpeaking() {
        guard let id = active else { return }
        active = nil
        onEnd?(id, false)
    }

    /// The utterance in progress plays to its end.
    func finish() {
        guard let id = active else { return }
        active = nil
        onEnd?(id, true)
    }
}

private final class FakeSession: AudioSessionControlling {
    var isOtherAudioPlaying = false
    var outputPortTypes: [AVAudioSession.Port] = [.builtInSpeaker]
    var failActivation = false
    var releaseFailures = 0
    private(set) var releaseAttempts = 0
    private(set) var isActive = false

    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {}

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        if active {
            if failActivation { throw NSError(domain: NSOSStatusErrorDomain, code: 561015905) }
            isActive = true
            return
        }
        releaseAttempts += 1
        if releaseFailures > 0 {
            releaseFailures -= 1
            throw NSError(domain: NSOSStatusErrorDomain, code: 560030580)
        }
        isActive = false
    }
}

@MainActor
private final class FakeCalls: CallStateProviding {
    var isOnCall = false
}

@MainActor
private final class Timers {
    private(set) var pending: [(delay: TimeInterval, work: @MainActor () -> Void)] = []

    func schedule(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) {
        pending.append((delay, work))
    }

    func runAll() {
        let due = pending
        pending.removeAll()
        due.forEach { $0.work() }
    }
}

@MainActor
private struct VoiceRig {
    final class Lost {
        var keys: [String] = []
        var resumed = 0
    }

    let output: FakeOutput
    let session: FakeSession
    let calls: FakeCalls
    let timers: Timers
    let clock: ReplayClock
    let defaults: UserDefaults
    let ducking: AudioDuckingService
    let service: VoiceGuidanceService
    let lost: Lost

    init() {
        let output = FakeOutput()
        let session = FakeSession()
        let calls = FakeCalls()
        let timers = Timers()
        let clock = ReplayClock()
        let lost = Lost()
        let defaults = UserDefaults(suiteName: "voice-rig-\(UUID().uuidString)") ?? .standard
        let ducking = AudioDuckingService(controller: session, schedule: { delay, work in timers.schedule(delay, work) })
        let service = VoiceGuidanceService(
            output: output, ducking: ducking, calls: calls, defaults: defaults,
            clock: { clock.now }, schedule: { delay, work in timers.schedule(delay, work) },
            observesSystemAudio: false
        )
        service.onPromptLost = { lost.keys.append($0) }
        service.onSpeechResumed = { lost.resumed += 1 }
        self.output = output
        self.session = session
        self.calls = calls
        self.timers = timers
        self.clock = clock
        self.defaults = defaults
        self.ducking = ducking
        self.service = service
        self.lost = lost
    }

    func turn(_ priority: SpeechPriority = .maneuverNear, key: String = "1-2") -> SpeechRequest {
        SpeechRequest(priority: priority, body: "Turn left onto Main Street", key: key)
    }
}

// MARK: - Speech ordering

@Suite("Voice guidance ordering")
@MainActor
struct VoiceGuidanceOrderingTests {

    @Test("A camera alert waits for the turn prompt instead of cutting it off")
    func alertWaitsForTurn() {
        let rig = VoiceRig()
        rig.service.announce(rig.turn())
        rig.service.speak("Speed camera ahead")
        #expect(rig.output.texts == ["Turn left onto Main Street"])
        rig.clock.now = rig.clock.now.addingTimeInterval(2)
        rig.output.finish()
        #expect(rig.output.texts == ["Turn left onto Main Street", "Speed camera ahead"])
        #expect(rig.lost.keys.isEmpty)
    }

    @Test("An alert that has waited more than three seconds is dropped")
    func staleAlertDropped() {
        let rig = VoiceRig()
        rig.service.announce(rig.turn())
        rig.service.speak("Pothole ahead on Main St")
        rig.clock.now = rig.clock.now.addingTimeInterval(4)
        rig.output.finish()
        #expect(rig.output.texts == ["Turn left onto Main Street"])
    }

    @Test("An alert never cuts off a turn prompt, and a turn prompt is not cut off by 'Rerouting'")
    func nothingLowerInterrupts() {
        let rig = VoiceRig()
        rig.service.announce(rig.turn(.maneuverNow, key: "1-3"))
        rig.service.speak("Rerouting")
        rig.service.speak("Speed camera ahead")
        #expect(rig.output.texts.count == 1)
        rig.output.finish()
        #expect(rig.output.texts == ["Turn left onto Main Street", "Rerouting"])
    }

    @Test("A turn that is near waits for 'Rerouting' to end; one that is here does not")
    func reroutingIsHeard() {
        for (priority, count) in [(SpeechPriority.maneuverNear, 1), (.maneuverNow, 2)] {
            let rig = VoiceRig()
            rig.service.speak("Rerouting")
            rig.service.announce(rig.turn(priority, key: "1-2"))
            #expect(rig.output.texts.count == count)
        }
    }

    @Test("After 'Rerouting', the first instruction of the new route is spoken in full")
    func rerouteThenFirstInstruction() {
        let rig = VoiceRig()
        rig.service.speak("Rerouting")
        rig.service.announce(SpeechRequest(
            priority: .maneuverEarly, body: "Take exit 12 toward Harbor Boulevard", distanceToAlong: 5000, key: "1-1"
        ))
        rig.service.noteProgress(along: 200)
        #expect(rig.output.texts == ["Rerouting"])
        rig.output.finish()
        #expect(rig.output.texts == ["Rerouting", "In 3 miles, take exit 12 toward Harbor Boulevard"])
        rig.output.finish()
        #expect(rig.lost.keys.isEmpty)
    }

    @Test("'Turn now' cuts off an earlier prompt, which is reported lost")
    func nowInterruptsEarly() {
        let rig = VoiceRig()
        rig.service.announce(SpeechRequest(priority: .maneuverEarly, body: "Continue on Main Street", key: "1-0"))
        rig.service.announce(rig.turn(.maneuverNow, key: "1-3"))
        #expect(rig.output.texts == ["Continue on Main Street", "Turn left onto Main Street"])
        #expect(rig.lost.keys == ["1-0"])
        #expect(rig.output.active != nil)
        rig.output.finish()
        #expect(rig.output.active == nil)
    }

    @Test("A waiting prompt is spoken with the distance left when its turn comes, or dropped once passed")
    func waitingPromptUsesLiveDistance() {
        let rig = VoiceRig()
        rig.service.speak("Rerouting")
        rig.service.announce(SpeechRequest(
            priority: .maneuverEarly, body: "Turn left onto Main Street",
            distanceToAlong: 1000, validUntilAlong: 900, key: "1-1"
        ))
        rig.service.noteProgress(along: 600)
        rig.output.finish()
        #expect(rig.output.texts.last == "In a quarter mile, turn left onto Main Street")

        let passed = VoiceRig()
        passed.service.speak("Rerouting")
        passed.service.announce(SpeechRequest(
            priority: .maneuverEarly, body: "Turn left onto Main Street",
            distanceToAlong: 1000, validUntilAlong: 900, key: "1-1"
        ))
        passed.service.noteProgress(along: 950)
        passed.output.finish()
        #expect(passed.output.texts == ["Rerouting"])
        #expect(passed.lost.keys == ["1-1"])
    }

    @Test("Status lines and alerts are told apart by their text")
    func bareSpeakClasses() {
        #expect(VoiceGuidanceService.priority(forStatusText: "Rerouting") == .rerouteStatus)
        #expect(VoiceGuidanceService.priority(forStatusText: "Speed camera ahead") == .cameraAlert)
        #expect(VoiceGuidanceService.priority(forStatusText: "Pothole ahead on Main St") == .roadAlert)
    }
}

// MARK: - Calls, interruptions, session

@Suite("Voice guidance session")
@MainActor
struct VoiceGuidanceSessionTests {

    @Test("During a phone call nothing is spoken, and the prompt comes back when the call ends")
    func silentDuringCall() {
        let rig = VoiceRig()
        rig.calls.isOnCall = true
        rig.service.noteProgress(along: 0)
        rig.service.announce(rig.turn())
        #expect(rig.output.texts.isEmpty)
        #expect(rig.lost.keys == ["1-2"])
        #expect(!rig.session.isActive)

        rig.calls.isOnCall = false
        rig.service.noteProgress(along: 50)
        #expect(rig.lost.resumed == 1)
        rig.service.announce(rig.turn())
        #expect(rig.output.texts == ["Turn left onto Main Street"])
    }

    @Test("With Apple Maps open nothing is spoken, a turn cut off is reported, and prompts come back after")
    func silentWhileHushed() {
        let rig = VoiceRig()
        rig.service.announce(rig.turn())
        rig.service.isHushed = true
        #expect(rig.output.active == nil)
        #expect(rig.lost.keys == ["1-2"])
        rig.service.announce(rig.turn(key: "1-3"))
        #expect(rig.output.texts.count == 1)
        #expect(rig.lost.keys == ["1-2", "1-3"])
        #expect(rig.lost.resumed == 0)

        rig.service.isHushed = false
        #expect(rig.lost.resumed == 1)
        rig.service.announce(rig.turn(key: "1-3"))
        #expect(rig.output.texts.count == 2)
    }

    @Test("A prompt cut off by an interruption is reported, and speech resumes when it ends")
    func interruptionLosesAndResumes() {
        let rig = VoiceRig()
        rig.service.announce(rig.turn())
        rig.service.simulateInterruption(began: true)
        #expect(rig.lost.keys == ["1-2"])
        rig.service.announce(rig.turn())
        #expect(rig.output.texts.count == 1)

        rig.service.simulateInterruption(began: false)
        #expect(rig.lost.resumed == 1)
        rig.service.announce(rig.turn())
        #expect(rig.output.texts.count == 2)
    }

    @Test("A change of audio device mid-prompt means the prompt is repeated")
    func routeChangeRepeatsPrompt() {
        let rig = VoiceRig()
        rig.service.announce(rig.turn())
        rig.service.simulateRouteChange()
        #expect(rig.lost.keys == ["1-2"])
        #expect(rig.lost.resumed == 1)
    }

    @Test("When the audio session cannot be activated, nothing is spoken into it")
    func failedActivationSpeaksNothing() {
        let rig = VoiceRig()
        rig.session.failActivation = true
        rig.service.announce(rig.turn())
        #expect(rig.output.texts.isEmpty)
        #expect(rig.lost.keys == ["1-2"])
    }

    @Test("Media gets its volume back even when the first release is refused")
    func refusedReleaseIsRetried() {
        let rig = VoiceRig()
        rig.session.releaseFailures = 1
        rig.service.announce(rig.turn())
        rig.output.finish()
        #expect(rig.session.isActive)
        rig.timers.runAll()
        #expect(rig.session.releaseAttempts == 1)
        #expect(rig.session.isActive)
        #expect(rig.ducking.isSessionHeld)
        rig.timers.runAll()
        #expect(rig.session.releaseAttempts == 2)
        #expect(!rig.session.isActive)
        #expect(!rig.ducking.isSessionHeld)
    }

    @Test("The session stays open briefly after a prompt, so a follow-up does not reopen the link")
    func sessionLingers() {
        let rig = VoiceRig()
        rig.service.announce(rig.turn())
        rig.output.finish()
        #expect(rig.session.isActive)
        rig.service.announce(rig.turn(.maneuverNow, key: "1-3"))
        rig.timers.runAll()
        #expect(rig.session.isActive)
        rig.output.finish()
        rig.timers.runAll()
        #expect(!rig.session.isActive)
    }

    @Test("A Bluetooth or car link with nothing playing gets a longer lead-in")
    func bluetoothLeadIn() {
        #expect(VoiceGuidanceService.leadIn(outputs: [.bluetoothA2DP], otherAudioPlaying: false, sessionAlreadyOpen: false) == 0.8)
        #expect(VoiceGuidanceService.leadIn(outputs: [.carAudio], otherAudioPlaying: false, sessionAlreadyOpen: false) == 0.8)
        #expect(VoiceGuidanceService.leadIn(outputs: [.bluetoothA2DP], otherAudioPlaying: true, sessionAlreadyOpen: false) == 0.2)
        #expect(VoiceGuidanceService.leadIn(outputs: [.bluetoothA2DP], otherAudioPlaying: false, sessionAlreadyOpen: true) == 0.2)
        #expect(VoiceGuidanceService.leadIn(outputs: [.builtInSpeaker], otherAudioPlaying: false, sessionAlreadyOpen: false) == 0.2)

        let rig = VoiceRig()
        rig.session.outputPortTypes = [.bluetoothA2DP]
        rig.service.announce(rig.turn())
        #expect(rig.output.spoken.first?.leadIn == 0.8)
    }

    @Test("With voice turned off in settings, the first prompt after launch is not spoken")
    func voiceOffIsReadFromSettings() {
        let rig = VoiceRig()
        rig.defaults.set(false, forKey: VoiceGuidanceService.enabledKey)
        rig.service.announce(rig.turn())
        #expect(rig.output.texts.isEmpty)
        #expect(!rig.session.isActive)
        rig.service.enabled = true
        rig.service.announce(rig.turn())
        #expect(rig.output.texts.count == 1)
    }
}

// MARK: - Main-actor isolation

// VoiceGuidanceService is @MainActor: speak()/stop() drive the @MainActor
// AudioDuckingService directly (no more MainActor.assumeIsolated precondition
// that would FATAL-TRAP an off-main caller). This @MainActor suite proves the
// main-actor call path compiles and runs without trapping; an off-actor caller
// is now a compile-time error.
@Suite("VoiceGuidanceService main-actor isolation", .serialized)
@MainActor
struct VoiceGuidanceIsolationTests {

    @Test("speak then stop on the main actor does not trap")
    func speakStopOnMainActorIsSafe() {
        let service = VoiceGuidanceService.shared
        let wasEnabled = service.enabled
        service.enabled = true
        // Drives AudioDuckingService.activate/deactivateForVoiceGuidance under
        // the hood — reaching the end without a fatal trap is the assertion.
        service.speak("Turn left onto Main Street")
        service.stop()
        service.enabled = wasEnabled
        #expect(Bool(true))
    }
}

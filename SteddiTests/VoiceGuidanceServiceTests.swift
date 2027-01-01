import Testing
import AVFoundation
import Foundation
@testable import Steddi

@Suite("VoiceOption")
struct VoiceOptionTests {

    @Test("The best quality the phone has is used, then its English voice, then any, then none")
    func bestVoice() {
        func best(_ phone: Set<String>, languages: Set<String> = [], any: String? = nil) -> String? {
            VoiceOption.ava.resolve(
                identifier: { phone.contains($0) ? $0 : nil }, language: { languages.contains($0) ? $0 : nil },
                any: { any }
            )
        }
        let premium = "com.apple.voice.premium.en-US.Ava"
        let enhanced = "com.apple.voice.enhanced.en-US.Ava"
        let compact = "com.apple.voice.compact.en-US.Ava"
        #expect(best([premium, enhanced, compact], languages: ["en-US"]) == premium)
        #expect(best([enhanced, compact], languages: ["en-US"]) == enhanced)
        #expect(best([compact], languages: ["en-US"]) == compact)
        #expect(best([], languages: ["en-US", "en"], any: "other") == "en-US")
        #expect(best([], languages: ["en"], any: "other") == "en")
        #expect(best([], any: "other") == "other")
        #expect(best([]) == nil)
    }

    @Test("Until the system has found a voice the one there is stays, and a late answer never undoes a newer pick")
    @MainActor
    func voiceArrivesLate() {
        var answers: [VoiceOption: @MainActor (String?) -> Void] = [:]
        var ready: [VoiceOption] = []
        let chosen = ChosenVoice<String> { option, answer in answers[option] = answer }
        chosen.choose(.ava) { ready.append(.ava) }
        #expect(chosen.voice == nil && ready.isEmpty)
        answers[.ava]?("Ava")
        #expect(chosen.voice == "Ava" && ready == [.ava])

        chosen.choose(.zoe) { ready.append(.zoe) }
        chosen.choose(.tom) { ready.append(.tom) }
        #expect(chosen.voice == "Ava")
        answers[.tom]?("Tom")
        answers[.zoe]?("Zoe")
        #expect(chosen.voice == "Tom")
        #expect(ready == [.ava, .tom])
    }

    @Test("display names are unique and non-empty")
    func displayNames() {
        let names = VoiceOption.allCases.map(\.displayName)
        #expect(names.allSatisfy { !$0.isEmpty })
        #expect(Set(names).count == names.count)
    }

    @Test("Only voices this phone has are offered, in whatever quality it has them")
    func installedVoices() {
        #expect(VoiceOption.installed(among: []).isEmpty)
        #expect(VoiceOption.installed(among: [
            "com.apple.voice.compact.en-US.Samantha", "com.apple.voice.enhanced.en-US.Zoe",
            "com.apple.voice.compact.en-US.Aaron", "com.apple.voice.compact.en-GB.Daniel",
        ]) == [.samantha, .zoe, .aaron])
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
        #expect(SpokenText.distanceAmount(meters: 940 / 3.28084, unit: .miles) == "900 feet")
        #expect(SpokenText.distanceAmount(meters: 1000 / 3.28084, unit: .miles) == "1,000 feet")
        #expect(SpokenText.distanceAmount(meters: 1140 / 3.28084, unit: .miles) == "1,000 feet")
        #expect(SpokenText.distanceAmount(meters: 1160 / 3.28084, unit: .miles) == "a quarter mile")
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

    @Test("Doctors, lettered streets, leading directions and county roads are read as on the sign", arguments: [
        ("Turn left onto Dr Abel Stone Ave", "Turn left onto Doctor Abel Stone Avenue"),
        ("Turn left onto Cedar Dr", "Turn left onto Cedar Drive"),
        ("Turn left onto Cedar Dr toward Lakeside", "Turn left onto Cedar Drive toward Lakeside"),
        ("Turn right onto E St", "Turn right onto E Street"),
        ("Turn right onto Avenue N", "Turn right onto Avenue N"),
        ("Turn right onto N Court St", "Turn right onto North Court Street"),
        ("Turn right onto 5th Ave N", "Turn right onto 5th Avenue North"),
        ("N Pine St", "North Pine Street"),
        ("Turn left onto CR-12", "Turn left onto County Road 12"),
    ])
    func namesAsOnTheSign(text: String, spoken: String) {
        #expect(SpokenText.normalize(text) == spoken)
    }
}

// MARK: - Fakes

@MainActor
private final class FakeOutput: SpeechOutput {
    var onEnd: ((Int, Bool) -> Void)?
    private(set) var spoken: [(id: Int, text: String, leadIn: TimeInterval)] = []
    private(set) var active: Int?

    private(set) var chosen: [VoiceOption] = []
    /// What waits for the last voice asked for.
    private(set) var whenFound: (@MainActor () -> Void)?

    var texts: [String] { spoken.map(\.text) }

    func choose(_ option: VoiceOption, then: (@MainActor () -> Void)?) {
        chosen.append(option)
        whenFound = then
    }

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
    var promptStyle = AVAudioSession.PromptStyle.none
    var failActivation = false
    var releaseFailures = 0
    private(set) var options: AVAudioSession.CategoryOptions = []
    private(set) var ringingKeepsSound = false
    private(set) var releaseAttempts = 0
    private(set) var isActive = false

    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {
        self.options = options
    }

    func setPrefersNoInterruptionsFromSystemAlerts(_ inValue: Bool) throws {
        ringingKeepsSound = inValue
    }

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
    var isRinging = false
    var onChange: (() -> Void)?
}

@MainActor
private final class Timers {
    private(set) var pending: [(delay: TimeInterval, work: @MainActor () -> Void)] = []

    func schedule(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) {
        pending.append((delay, work))
    }

    /// Runs what was asked for with exactly this delay.
    func run(_ delay: TimeInterval) {
        let due = pending.filter { $0.delay == delay }
        pending.removeAll { $0.delay == delay }
        due.forEach { $0.work() }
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
        var finished: [String] = []
        var nextTurnWanted: [TimeInterval] = []
        var tones: [Int] = []
        var due: TimeInterval?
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
            playTone: { lost.tones.append($0) }, observesSystemAudio: false
        )
        service.onPromptLost = { lost.keys.append($0) }
        service.onSpeechResumed = { lost.resumed += 1 }
        service.onPromptFinished = { lost.finished.append($0) }
        service.onNextTurnWanted = { lost.nextTurnWanted.append($0) }
        service.nextPromptDue = { lost.due }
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
        rig.service.speak("Speed camera ahead", priority: .cameraAlert)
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
        rig.service.speak("Pothole ahead", priority: .roadAlert)
        rig.clock.now = rig.clock.now.addingTimeInterval(4)
        rig.output.finish()
        #expect(rig.output.texts == ["Turn left onto Main Street"])
    }

    @Test("An alert never cuts off a turn prompt, and a turn prompt is not cut off by 'Rerouting'")
    func nothingLowerInterrupts() {
        let rig = VoiceRig()
        rig.service.announce(rig.turn(.maneuverNow, key: "1-3"))
        rig.service.speak("Rerouting")
        rig.service.speak("Speed camera ahead", priority: .cameraAlert)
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

    @Test("A speed trap and a rough road together are both spoken, the speed trap first")
    func speedTrapBeforeRoughRoad() {
        let rig = VoiceRig()
        rig.service.announce(rig.turn())
        rig.service.speak("Speed trap ahead", priority: .cameraAlert)
        rig.service.speak("Rough road ahead", priority: .roadAlert)
        rig.output.finish()
        rig.output.finish()
        #expect(rig.output.texts == ["Turn left onto Main Street", "Speed trap ahead", "Rough road ahead"])
    }

    @Test("Two status lines that wait together are both spoken")
    func statusLinesLineUp() {
        let rig = VoiceRig()
        rig.service.announce(rig.turn())
        rig.service.speak("Rerouting")
        rig.service.speak("This route crosses a zone you avoid")
        rig.service.speak("Rerouting")
        rig.output.finish()
        rig.output.finish()
        rig.output.finish()
        #expect(rig.output.texts == ["Turn left onto Main Street", "This route crosses a zone you avoid", "Rerouting"])
    }

    @Test("A turn pushed out of the queue by another turn is reported, so it can come back")
    func replacedTurnIsReported() {
        let rig = VoiceRig()
        rig.service.announce(rig.turn(.maneuverNow, key: "1-3"))
        rig.service.announce(rig.turn(.maneuverNear, key: "2-2"))
        rig.service.announce(rig.turn(.maneuverNear, key: "3-2"))
        #expect(rig.lost.keys == ["2-2"])
    }

    @Test("The arrival line is finished before the next leg's first line, but not before a turn that is due now")
    func arrivalIsNotCutOff() {
        let rig = VoiceRig()
        rig.service.guidanceBegan()
        rig.service.announce(SpeechRequest(priority: .arrival, body: "You have arrived"))
        rig.service.guidanceEnded(finishingSentence: true)
        #expect(rig.output.active != nil)
        #expect(rig.session.isActive)
        rig.service.guidanceBegan()
        rig.service.announce(rig.turn(.maneuverNear, key: "0-2"))
        #expect(rig.output.texts == ["You have arrived"])
        rig.output.finish()
        #expect(rig.output.texts == ["You have arrived", "Turn left onto Main Street"])

        rig.service.announce(SpeechRequest(priority: .arrival, body: "You have arrived"))
        rig.output.finish()
        rig.service.announce(rig.turn(.maneuverNow, key: "1-3"))
        #expect(rig.output.texts.last == "Turn left onto Main Street")
    }

    @Test("Why the next leg did not start is said after the arrival line, and a turn that was waiting is not")
    func failureIsSaidAfterTheArrival() {
        let rig = VoiceRig()
        rig.service.guidanceBegan()
        rig.service.announce(SpeechRequest(priority: .arrival, body: "You have arrived"))
        rig.service.announce(rig.turn(.maneuverNear, key: "0-2"))
        rig.service.speak("No route to Library right now")
        rig.service.guidanceEnded(finishingSentence: true)
        rig.output.finish()
        rig.output.finish()
        #expect(rig.output.texts == ["You have arrived", "No route to Library right now"])
    }

    @Test("Ending the drive yourself stops the voice at once")
    func endStopsTheVoice() {
        let rig = VoiceRig()
        rig.service.guidanceBegan()
        rig.service.announce(SpeechRequest(priority: .arrival, body: "You have arrived"))
        rig.service.guidanceEnded(finishingSentence: false)
        #expect(rig.output.active == nil)
        #expect(!rig.session.isActive)
    }

    @Test("The camera chime waits for the sentence, four seconds at most")
    func chimeWaitsForTheSentence() {
        let rig = VoiceRig()
        var chimes = 0
        rig.service.whenQuiet(atMost: 4) { chimes += 1 }
        #expect(chimes == 1)

        rig.service.announce(rig.turn())
        rig.service.whenQuiet(atMost: 4) { chimes += 1 }
        #expect(chimes == 1)
        rig.output.finish()
        #expect(chimes == 2)
        rig.timers.run(4)
        #expect(chimes == 2)

        rig.service.announce(rig.turn(key: "2-2"))
        rig.service.whenQuiet(atMost: 4) { chimes += 1 }
        rig.timers.run(4)
        #expect(chimes == 3)
    }

    @Test("A new voice sample replaces the last one, and never a real direction")
    func samples() {
        let rig = VoiceRig()
        rig.service.playSample("One")
        rig.service.playSample("Two")
        #expect(rig.output.texts == ["One", "Two"])
        rig.service.announce(rig.turn(.maneuverEarly, key: "1-1"))
        #expect(rig.output.texts.last == "Turn left onto Main Street")
        rig.service.playSample("Three")
        rig.output.finish()
        #expect(rig.output.texts.count == 3)
    }

    @Test("The system is slow to find the voice: a direction is spoken at once, and a sample waits for its voice")
    func voiceNotFoundYet() {
        let rig = VoiceRig()
        #expect(rig.output.chosen == [.ava])
        rig.service.announce(rig.turn())
        #expect(rig.output.texts == ["Turn left onto Main Street"])
        rig.output.finish()

        rig.service.tryOut(.zoe)
        #expect(rig.service.voiceOption == .zoe && rig.output.chosen == [.ava, .zoe])
        #expect(rig.output.texts.count == 1)
        rig.output.whenFound?()
        #expect(rig.output.texts.last == VoiceOption.previewText)
    }

    @Test("The spoken distance is the one left when the sentence ends")
    func distanceAtEndOfSentence() {
        let request = SpeechRequest(priority: .maneuverNear, body: "Turn right onto Main Street", distanceToAlong: 1000)
        // 1,030 feet before the corner at 47 mph, the sentence takes about three seconds.
        #expect(request.text(at: 686, speed: 21, leadIn: 0.2) == "In 800 feet, turn right onto Main Street")
        #expect(request.text(at: 686, speed: 4, leadIn: 0.2) == "In 1,000 feet, turn right onto Main Street")
        #expect(request.text(at: 965, speed: 21, leadIn: 0.2) == "In 100 feet, turn right onto Main Street")
        #expect(request.text(at: 990, speed: 21, leadIn: 0.2) == "Turn right onto Main Street")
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

        rig.service.simulateInterruption(began: false)
        #expect(rig.lost.resumed == 1)
        rig.service.announce(rig.turn())
        #expect(rig.output.texts.count == 2)
    }

    @Test("When the end of an interruption is never reported, the next line is spoken anyway")
    func interruptionWithoutAnEnd() {
        let rig = VoiceRig()
        rig.service.simulateInterruption(began: true)
        rig.session.failActivation = true
        rig.service.announce(rig.turn())
        #expect(rig.output.texts.isEmpty)
        #expect(rig.lost.keys == ["1-2"])
        rig.session.failActivation = false
        rig.service.announce(rig.turn(.maneuverNow, key: "1-3"))
        #expect(rig.output.texts == ["Turn left onto Main Street"])
        #expect(rig.lost.resumed == 1)

        rig.service.simulateInterruption(began: true)
        rig.service.returnedToScreen()
        #expect(rig.lost.resumed == 2)
    }

    @Test("While the phone only rings, turns and 'Rerouting' are spoken and the rest waits")
    func ringingKeepsTurns() {
        let rig = VoiceRig()
        rig.service.guidanceBegan()
        #expect(rig.session.ringingKeepsSound)
        rig.calls.isRinging = true
        rig.service.speak("Rough road ahead", priority: .roadAlert)
        #expect(rig.output.texts.isEmpty)
        rig.service.announce(rig.turn())
        rig.output.finish()
        rig.service.speak("Rerouting")
        rig.output.finish()
        #expect(rig.output.texts == ["Turn left onto Main Street", "Rerouting"])
        #expect(rig.lost.keys.isEmpty)

        rig.calls.isRinging = false
        rig.calls.onChange?()
        #expect(rig.output.texts.last == "Rough road ahead")
        rig.service.guidanceEnded(finishingSentence: false)
        #expect(!rig.session.ringingKeepsSound)
    }

    @Test("A turn hidden by a call is followed by one sentence two seconds after it ends")
    func nextTurnAfterCall() {
        let rig = VoiceRig()
        rig.service.guidanceBegan()
        rig.calls.isOnCall = true
        rig.calls.onChange?()
        rig.service.announce(rig.turn())
        rig.calls.isOnCall = false
        rig.calls.onChange?()
        #expect(rig.lost.nextTurnWanted.isEmpty)
        rig.timers.run(VoiceGuidanceService.afterCallSeconds)
        #expect(rig.lost.nextTurnWanted == [VoiceGuidanceService.afterCallPromptDueSeconds])

        rig.calls.isOnCall = true
        rig.calls.onChange?()
        rig.calls.isOnCall = false
        rig.calls.onChange?()
        rig.timers.run(VoiceGuidanceService.afterCallSeconds)
        #expect(rig.lost.nextTurnWanted.count == 1)
    }

    @Test("On a call with room for short sounds, a turn is one tone as it nears and two when it is there")
    func tonesDuringCall() {
        let rig = VoiceRig()
        rig.calls.isOnCall = true
        rig.session.promptStyle = .short
        rig.service.announce(rig.turn(.maneuverEarly, key: "1-1"))
        rig.service.speak("Rerouting")
        #expect(rig.lost.tones.isEmpty)
        rig.service.announce(rig.turn(.maneuverNear))
        rig.service.announce(rig.turn(.maneuverNear, key: "2-2"))
        #expect(rig.lost.tones == [1])
        rig.clock.now = rig.clock.now.addingTimeInterval(6)
        rig.service.announce(rig.turn(.maneuverNow, key: "1-3"))
        #expect(rig.lost.tones == [1, 2])
        #expect(rig.output.texts.isEmpty)

        rig.session.promptStyle = .normal
        rig.service.speak("Speed camera ahead", priority: .cameraAlert)
        #expect(rig.output.texts.isEmpty)
        rig.service.announce(rig.turn(.maneuverNow, key: "3-3"))
        #expect(rig.output.texts == ["Turn left onto Main Street"])
    }

    @Test("Turning the voice on during a drive asks for the next turn, once")
    func turningOnAnswers() {
        let rig = VoiceRig()
        rig.service.guidanceBegan()
        rig.service.enabled = false
        rig.service.enabled = true
        rig.timers.run(VoiceGuidanceService.turnedOnSeconds)
        #expect(rig.lost.nextTurnWanted == [VoiceGuidanceService.turnedOnPromptDueSeconds])

        rig.service.enabled = false
        rig.service.enabled = true
        rig.timers.run(VoiceGuidanceService.turnedOnSeconds)
        #expect(rig.lost.nextTurnWanted.count == 1)

        rig.clock.now = rig.clock.now.addingTimeInterval(20)
        rig.service.enabled = false
        rig.service.enabled = true
        rig.service.enabled = false
        rig.timers.run(VoiceGuidanceService.turnedOnSeconds)
        #expect(rig.lost.nextTurnWanted.count == 1)
    }

    @Test("Turning the voice on in Settings answers too, and without a drive nothing is said")
    func turningOnInSettings() {
        let rig = VoiceRig()
        rig.service.enabled = false
        rig.service.enabled = true
        rig.timers.run(VoiceGuidanceService.turnedOnSeconds)
        #expect(rig.lost.nextTurnWanted.isEmpty)

        rig.service.guidanceBegan()
        rig.defaults.set(false, forKey: VoiceGuidanceService.enabledKey)
        rig.service.noteProgress(along: 0)
        rig.defaults.set(true, forKey: VoiceGuidanceService.enabledKey)
        rig.service.noteProgress(along: 10)
        rig.timers.run(VoiceGuidanceService.turnedOnSeconds)
        #expect(rig.lost.nextTurnWanted.count == 1)
    }

    @Test("Voice muted on a drive: the next drive says so, then only unfamiliar drives, three times in all")
    func mutedOnAnEarlierDrive() {
        let rig = VoiceRig()
        #expect(!rig.service.remindsVoiceIsOff(onSavedCommute: false))
        rig.service.enabled = false
        #expect(rig.service.remindsVoiceIsOff(onSavedCommute: true))
        #expect(!rig.service.remindsVoiceIsOff(onSavedCommute: true))
        #expect(rig.service.remindsVoiceIsOff(onSavedCommute: false))
        #expect(rig.service.remindsVoiceIsOff(onSavedCommute: false))
        #expect(!rig.service.remindsVoiceIsOff(onSavedCommute: false))

        rig.service.enabled = true
        #expect(!rig.service.remindsVoiceIsOff(onSavedCommute: false))
        rig.service.enabled = false
        #expect(rig.service.remindsVoiceIsOff(onSavedCommute: true))
    }

    @Test("Voice turned off in Settings: no drive brings it up")
    func turnedOffInSettings() {
        let rig = VoiceRig()
        rig.service.setInSettings(false)
        #expect(!rig.service.enabled)
        #expect(!rig.service.remindsVoiceIsOff(onSavedCommute: false))
    }

    @Test("Music comes back right after the last word")
    func mediaReturnsQuickly() {
        let rig = VoiceRig()
        rig.session.isOtherAudioPlaying = true
        rig.service.announce(rig.turn())
        rig.session.isOtherAudioPlaying = false
        rig.output.finish()
        rig.timers.run(VoiceGuidanceService.mediaReturnSeconds)
        #expect(!rig.session.isActive)
        #expect(rig.lost.finished == ["1-2"])
    }

    @Test("A podcast stays paused when the same turn's next line is seconds away, and not while stopped")
    func onePauseForOneTurn() {
        let rig = VoiceRig()
        rig.session.isOtherAudioPlaying = true
        rig.lost.due = 5
        rig.service.announce(rig.turn())
        rig.output.finish()
        rig.timers.run(VoiceGuidanceService.mediaReturnSeconds)
        #expect(rig.session.isActive)
        rig.service.noteProgress(along: 10)
        rig.timers.run(VoiceGuidanceService.mediaReturnSeconds)
        #expect(rig.session.isActive)

        rig.lost.due = nil
        rig.service.noteProgress(along: 20)
        rig.timers.run(VoiceGuidanceService.mediaReturnSeconds)
        #expect(!rig.session.isActive)

        rig.lost.due = 5
        rig.service.announce(rig.turn(key: "2-2"))
        rig.output.finish()
        rig.timers.run(VoiceGuidanceService.longestBridgeSeconds)
        #expect(!rig.session.isActive)
    }

    @Test("Going from a turn to a camera line never gives the sound back in between")
    func alertAfterTurnKeepsTheSession() {
        let rig = VoiceRig()
        rig.service.announce(rig.turn())
        #expect(rig.ducking.activeClasses == [.voice])
        rig.service.speak("Speed camera ahead", priority: .cameraAlert)
        rig.output.finish()
        #expect(rig.ducking.activeClasses == [.spokenAlert])
        #expect(rig.session.releaseAttempts == 0)
        rig.output.finish()
        rig.timers.run(VoiceGuidanceService.lingerSeconds)
        #expect(rig.ducking.activeClasses.isEmpty)
        #expect(!rig.session.isActive)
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

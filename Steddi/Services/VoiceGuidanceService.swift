import AVFoundation
import CallKit

/// Available voice options for navigation guidance.
enum VoiceOption: String, CaseIterable, Identifiable {
    case samantha = "com.apple.voice.compact.en-US.Samantha"
    case ava = "com.apple.voice.premium.en-US.Ava"
    case zoe = "com.apple.voice.premium.en-US.Zoe"
    case tom = "com.apple.voice.premium.en-US.Tom"
    case evan = "com.apple.voice.premium.en-US.Evan"
    case aaron = "com.apple.voice.enhanced.en-US.Aaron"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .samantha: return "Samantha"
        case .ava: return "Ava"
        case .zoe: return "Zoe"
        case .tom: return "Tom"
        case .evan: return "Evan"
        case .aaron: return "Aaron"
        }
    }

    static var previewText: String {
        MeasurementUnit.current == .miles
            ? "In 500 feet, turn right onto Main Street" : "In 150 meters, turn right onto Main Street"
    }

    /// Every quality this voice comes in, the best first asked for.
    private var identifiers: [String] {
        let enhanced = rawValue.replacingOccurrences(of: ".premium.", with: ".enhanced.")
        let compact = enhanced.replacingOccurrences(of: ".enhanced.", with: ".compact.")
        return [rawValue, enhanced, compact]
    }

    /// The voices this phone has, in some quality.
    static func installed(among identifiers: Set<String>) -> [VoiceOption] {
        allCases.filter { !identifiers.isDisjoint(with: $0.identifiers) }
    }

    /// The best quality there is, else the system's English voice, else any. Nil when the phone's voice
    /// list is unavailable.
    func resolve<Voice>(
        identifier: (String) -> Voice?, language: (String) -> Voice?, any: () -> Voice?
    ) -> Voice? {
        for name in identifiers {
            if let voice = identifier(name) { return voice }
        }
        return language("en-US") ?? language("en") ?? any()
    }
}

/// Whether a phone call is in progress.
@MainActor
protocol CallStateProviding: AnyObject {
    /// The driver is talking: the call was answered, or placed from this phone.
    var isOnCall: Bool { get }
    /// An incoming call nobody has answered.
    var isRinging: Bool { get }
    var onChange: (() -> Void)? { get set }
}

@MainActor
final class SystemCallState: NSObject, CallStateProviding, CXCallObserverDelegate {
    private let observer = CXCallObserver()
    var onChange: (() -> Void)?

    override init() {
        super.init()
        observer.setDelegate(self, queue: .main)
    }

    var isOnCall: Bool { observer.calls.contains { !$0.hasEnded && ($0.hasConnected || $0.isOutgoing) } }
    var isRinging: Bool { observer.calls.contains { !$0.hasEnded && !$0.hasConnected && !$0.isOutgoing } }

    nonisolated func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        Task { @MainActor in self.onChange?() }
    }
}

/// Speaks navigation prompts. One prompt speaks at a time; `SpeechArbiter` decides which, and
/// `AudioDuckingService` holds the audio session while it does. An answered phone
/// call is not talked over unless the system allows it.
@MainActor
final class VoiceGuidanceService: GuidanceSpeaking {
    static let shared: VoiceGuidanceService = {
        #if DEBUG
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return VoiceGuidanceService(output: SilentSpeechOutput())
        }
        #endif
        return VoiceGuidanceService()
    }()

    static let enabledKey = "steddi.voiceGuidanceEnabled"
    /// How often the mute from a drive was brought up; missing when the voice was not muted on a drive.
    static let offRemindersKey = "steddi.voiceOffReminders"
    static let maxOffReminders = 3
    static let voiceKey = "steddi.voiceIdentifier"
    /// The session stays open this long after a prompt so a follow-up does not reopen a Bluetooth link.
    static let lingerSeconds = 2.0
    /// With music or a podcast waiting there is no link to keep open, so it comes back right away.
    static let mediaReturnSeconds = 0.4
    /// A podcast stays paused when the next prompt for the same turn is this close.
    static let bridgeSeconds = 6.0
    static let longestBridgeSeconds = 8.0
    static let afterCallSeconds = 2.0
    static let afterCallPromptDueSeconds = 20.0
    static let turnedOnSeconds = 0.7
    static let turnedOnPromptDueSeconds = 4.0
    static let turnedOnRepeatSeconds = 10.0
    static let toneGapSeconds = 5.0
    /// A sentence not over this long after twice its length is never going to end.
    static let unansweredSeconds = 10.0

    typealias Scheduler = (TimeInterval, @escaping @MainActor () -> Void) -> Void

    var onPromptLost: ((String) -> Void)?
    var onSpeechResumed: (() -> Void)?
    var onPromptFinished: ((String) -> Void)?
    var onNextTurnWanted: ((TimeInterval) -> Void)?
    var nextPromptDue: (() -> TimeInterval?)?

    private let output: SpeechOutput
    private let ducking: AudioDuckingService
    private let calls: CallStateProviding
    private let defaults: UserDefaults
    private let clock: () -> Date
    private let schedule: Scheduler
    private let playTone: @MainActor (Int) -> Void

    private var arbiter = SpeechArbiter()
    private var nextID = 0
    private var currentID: Int?
    private var currentAlong: Double?
    private var currentSpeed = 0.0
    private var releaseGeneration = 0
    private var holdsSession = false
    private var isInterrupted = false
    /// Another app was opened for directions, and two voices at once help nobody.
    var isHushed = false {
        didSet {
            guard isHushed != oldValue else { return }
            if isHushed { cutOff() } else if !isInterrupted, !calls.isOnCall { onSpeechResumed?() }
        }
    }
    private var wasOnCall = false
    private var isGuiding = false
    /// Music or a podcast was playing before the session opened. A podcast the prompt paused no longer reports as playing.
    private var mediaWasPlaying = false
    private var isBridging = false
    private var callHidTurn = false
    private var lastSpokenAt = Date.distantPast
    private var lastToneAt = Date.distantPast
    private var lastTurnedOnAnswerAt = Date.distantPast
    private var knownEnabled = true
    private var enabledGeneration = 0
    private var observers: [NSObjectProtocol] = []

    init(
        output: SpeechOutput? = nil,
        ducking: AudioDuckingService? = nil,
        calls: CallStateProviding? = nil,
        defaults: UserDefaults = .standard,
        clock: @escaping () -> Date = Date.init,
        schedule: Scheduler? = nil,
        playTone: (@MainActor (Int) -> Void)? = nil,
        observesSystemAudio: Bool = true
    ) {
        if let output { self.output = output } else { self.output = SynthesizerSpeechOutput() }
        if let ducking { self.ducking = ducking } else { self.ducking = AudioDuckingService.shared }
        if let calls { self.calls = calls } else { self.calls = SystemCallState() }
        self.defaults = defaults
        self.clock = clock
        self.schedule = schedule ?? { delay, work in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(delay))
                work()
            }
        }
        self.playTone = playTone ?? { count in
            (count > 1 ? SpeedCameraAlertTone.atTurn : SpeedCameraAlertTone.nearTurn).play()
        }
        self.output.choose(voiceOption, then: nil)
        knownEnabled = enabled
        self.output.onEnd = { [weak self] id, finished in self?.utteranceEnded(id: id, finished: finished) }
        self.calls.onChange = { [weak self] in self?.callsChanged() }
        if observesSystemAudio { observeSystemAudio() }
    }

    var enabled: Bool {
        get { defaults.object(forKey: Self.enabledKey) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: Self.enabledKey)
            if newValue {
                defaults.removeObject(forKey: Self.offRemindersKey)
            } else {
                defaults.set(0, forKey: Self.offRemindersKey)
            }
            enabledChanged()
        }
    }

    /// Settings is where the voice is turned off on purpose, so no drive brings it up again.
    func setInSettings(_ isOn: Bool) {
        enabled = isOn
        defaults.removeObject(forKey: Self.offRemindersKey)
    }

    /// Asked once as a drive starts. True when the driver should see that the voice was muted on an earlier drive.
    func remindsVoiceIsOff(onSavedCommute: Bool) -> Bool {
        guard !enabled, let shown = defaults.object(forKey: Self.offRemindersKey) as? Int,
              shown < Self.maxOffReminders, shown == 0 || !onSavedCommute else { return false }
        defaults.set(shown + 1, forKey: Self.offRemindersKey)
        return true
    }

    var voiceOption: VoiceOption {
        defaults.string(forKey: Self.voiceKey).flatMap(VoiceOption.init(rawValue:)) ?? .ava
    }

    /// Takes another voice and reads a sentence in it as soon as the system has found it.
    func tryOut(_ option: VoiceOption) {
        defaults.set(option.rawValue, forKey: Self.voiceKey)
        output.choose(option) { [weak self] in self?.playSample(VoiceOption.previewText) }
    }

    /// A prompt is being spoken right now.
    var isSpeaking: Bool { arbiter.current != nil }

    // MARK: - Speaking

    /// Speak a status line. Alerts name their priority so they wait for maneuver prompts.
    func speak(_ text: String) {
        speak(text, priority: .rerouteStatus)
    }

    func speak(_ text: String, priority: SpeechPriority) {
        guard !text.isEmpty else { return }
        announce(SpeechRequest(priority: priority, body: text))
    }

    func announce(_ request: SpeechRequest) {
        guard enabled, !request.body.isEmpty else { return }
        if isHushed {
            lose(request)
            return
        }
        if calls.isOnCall, !mayTalkDuringCall(request) {
            if request.priority.isTurn || request.priority == .rerouteStatus { callHidTurn = true }
            soundTone(for: request)
            lose(request)
            return
        }
        if calls.isRinging, !request.priority.isSpokenWhileRinging {
            if let key = arbiter.hold(request, now: clock()) { onPromptLost?(key) }
            return
        }
        let previous = arbiter.current
        switch arbiter.submit(request, now: clock()) {
        case .speak:
            start(request)
        case .interrupt:
            if let previous { lose(previous) }
            // The cut-off utterance reports its end later under its own id, which no longer matches.
            currentID = nil
            output.stopSpeaking()
            start(request)
        case .queued(let replaced):
            if let replaced { onPromptLost?(replaced) }
        }
    }

    /// Reads a sentence in the chosen voice. It replaces an earlier sample and gives way to a real prompt.
    func playSample(_ text: String) {
        guard !calls.isOnCall else { return }
        if let current = arbiter.current {
            guard current.isSample else { return }
            arbiter.drain().forEach { onPromptLost?($0) }
            currentID = nil
            output.stopSpeaking()
        }
        var sample = SpeechRequest(priority: .maneuverEarly, body: text)
        sample.isSample = true
        announce(sample)
    }

    func noteProgress(along: Double, speed: Double) {
        currentAlong = along
        currentSpeed = speed
        if enabled != knownEnabled { enabledChanged() }
        arbiter.prune(now: clock(), along: along).forEach { onPromptLost?($0) }
        callsChanged()
        if isBridging, arbiter.current == nil, !isNextPromptClose {
            isBridging = false
            scheduleRelease(after: Self.mediaReturnSeconds)
        }
    }

    func stop() {
        arbiter.reset()
        currentID = nil
        currentAlong = nil
        currentSpeed = 0
        output.stopSpeaking()
        releaseSession()
    }

    func guidanceBegan() {
        isGuiding = true
        arbiter.dropWaitingForLastRoute()
        currentAlong = nil
        isInterrupted = false
        callHidTurn = callHidTurn && calls.isOnCall
        knownEnabled = enabled
        ducking.setRingingKeepsSound(true)
    }

    func guidanceEnded(finishingSentence: Bool) {
        isGuiding = false
        ducking.setRingingKeepsSound(false)
        arbiter.dropWaitingGuidance()
        guard finishingSentence, !arbiter.isIdle else {
            stop()
            return
        }
        currentAlong = nil
        currentSpeed = 0
    }

    /// The app is on screen again. An interruption whose end was never reported is over.
    func returnedToScreen() {
        guard isInterrupted, !calls.isOnCall else { return }
        interruptionEnded()
    }

    /// Distance prefix for a maneuver `meters` away, in the user's unit.
    nonisolated static func distancePhrase(meters distance: Double, unit: MeasurementUnit = .current) -> String {
        SpokenText.distancePhrase(meters: distance, unit: unit)
    }

    /// Seconds of silence before a prompt. A Bluetooth or car link with nothing else playing
    /// needs time to open, or the first words are clipped.
    nonisolated static func leadIn(outputs: [AVAudioSession.Port], otherAudioPlaying: Bool, sessionAlreadyOpen: Bool) -> TimeInterval {
        let slowLinks: Set<AVAudioSession.Port> = [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .carAudio]
        guard !otherAudioPlaying, !sessionAlreadyOpen, outputs.contains(where: { slowLinks.contains($0) }) else { return 0.2 }
        return 0.8
    }

    // MARK: - Private

    private func lose(_ request: SpeechRequest) {
        if let key = request.key { onPromptLost?(key) }
    }

    private func mayTalkDuringCall(_ request: SpeechRequest) -> Bool {
        request.priority.isTurn && ducking.promptStyle == .normal
    }

    private func soundTone(for request: SpeechRequest) {
        guard ducking.promptStyle == .short, request.priority == .maneuverNear || request.priority == .maneuverNow,
              clock().timeIntervalSince(lastToneAt) >= Self.toneGapSeconds else { return }
        lastToneAt = clock()
        playTone(request.priority == .maneuverNow ? 2 : 1)
    }

    private func start(_ request: SpeechRequest) {
        releaseGeneration += 1
        isBridging = false
        if !holdsSession { mediaWasPlaying = ducking.isOtherAudioPlaying }
        let lead = Self.leadIn(
            outputs: ducking.outputPorts,
            otherAudioPlaying: ducking.isOtherAudioPlaying,
            sessionAlreadyOpen: holdsSession
        )
        guard ducking.activateForVoiceGuidance(isAlert: request.priority.isAlert) else {
            lose(request)
            advance()
            return
        }
        holdsSession = true
        lastSpokenAt = clock()
        nextID += 1
        currentID = nextID
        let text = request.text(at: currentAlong, speed: currentSpeed, leadIn: lead)
        output.speak(text, id: nextID, leadIn: lead)
        giveUp(on: nextID, after: lead + Double(text.count) * SpeechRequest.secondsPerCharacter * 2 + Self.unansweredSeconds)
        if isInterrupted {
            isInterrupted = false
            onSpeechResumed?()
        }
    }

    private func giveUp(on id: Int, after seconds: TimeInterval) {
        schedule(seconds) { [weak self] in
            guard let self, id == self.currentID else { return }
            self.currentID = nil
            self.output.stopSpeaking()
            if let current = self.arbiter.current { self.lose(current) }
            self.advance()
        }
    }

    private func utteranceEnded(id: Int, finished: Bool) {
        guard id == currentID else {
            // The synthesizer opens the session by itself, so a late start can take it again after it was given back.
            if arbiter.current == nil, !holdsSession { ducking.deactivateVoiceGuidance() }
            return
        }
        currentID = nil
        if let current = arbiter.current {
            if !finished {
                lose(current)
            } else if let key = current.key {
                onPromptFinished?(key)
            }
        }
        advance()
    }

    private func advance() {
        let isRinging = calls.isRinging
        let (next, dropped) = arbiter.finishCurrent(now: clock(), along: currentAlong) {
            !isRinging || $0.isSpokenWhileRinging
        }
        dropped.forEach { onPromptLost?($0) }
        if let next {
            start(next)
            return
        }
        isBridging = mediaWasPlaying && holdsSession && isNextPromptClose
        if isBridging {
            scheduleRelease(after: Self.longestBridgeSeconds)
        } else {
            scheduleRelease(after: mediaWasPlaying ? Self.mediaReturnSeconds : Self.lingerSeconds)
        }
    }

    private var isNextPromptClose: Bool {
        guard let due = nextPromptDue?() else { return false }
        return due <= Self.bridgeSeconds
    }

    private func scheduleRelease(after seconds: TimeInterval) {
        releaseGeneration += 1
        let generation = releaseGeneration
        schedule(seconds) { [weak self] in
            guard let self, generation == self.releaseGeneration, self.arbiter.current == nil else { return }
            self.releaseSession()
        }
    }

    private func releaseSession() {
        releaseGeneration += 1
        holdsSession = false
        isBridging = false
        ducking.deactivateVoiceGuidance()
    }

    private func interruptionBegan() {
        isInterrupted = true
        // A chime cut off by an interruption never reports its end.
        ducking.deactivateAlert()
        cutOff()
    }

    private func cutOff() {
        arbiter.drain().forEach { onPromptLost?($0) }
        currentID = nil
        output.stopSpeaking()
        releaseSession()
    }

    private func interruptionEnded() {
        isInterrupted = false
        onSpeechResumed?()
    }

    private func callsChanged() {
        let onCall = calls.isOnCall
        defer { wasOnCall = onCall }
        if wasOnCall, !onCall {
            interruptionEnded()
            if callHidTurn, isGuiding { sayNextTurnAfterCall() }
        }
        guard arbiter.current == nil, !arbiter.isIdle, !onCall, !calls.isRinging else { return }
        advance()
    }

    private func sayNextTurnAfterCall() {
        let endedAt = clock()
        schedule(Self.afterCallSeconds) { [weak self] in
            guard let self, self.isGuiding, self.enabled, self.callHidTurn, !self.calls.isOnCall else { return }
            self.callHidTurn = false
            guard self.lastSpokenAt < endedAt else { return }
            self.onNextTurnWanted?(Self.afterCallPromptDueSeconds)
        }
    }

    private func enabledChanged() {
        let isOn = enabled
        guard isOn != knownEnabled else { return }
        knownEnabled = isOn
        enabledGeneration += 1
        guard isOn else {
            stop()
            return
        }
        guard isGuiding, clock().timeIntervalSince(lastTurnedOnAnswerAt) >= Self.turnedOnRepeatSeconds else { return }
        let generation = enabledGeneration
        schedule(Self.turnedOnSeconds) { [weak self] in
            guard let self, generation == self.enabledGeneration, self.isGuiding, self.arbiter.current == nil else { return }
            self.lastTurnedOnAnswerAt = self.clock()
            self.onNextTurnWanted?(Self.turnedOnPromptDueSeconds)
        }
    }

    /// The output device changed under a prompt, so the rest of it may not have been heard.
    private func routeChanged() {
        guard let current = arbiter.current, current.key != nil else { return }
        arbiter.drain().forEach { onPromptLost?($0) }
        currentID = nil
        output.stopSpeaking()
        onSpeechResumed?()
        scheduleRelease(after: Self.lingerSeconds)
    }

    private func observeSystemAudio() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let began = raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) == .began
            Task { @MainActor in
                if began { self?.interruptionBegan() } else { self?.interruptionEnded() }
            }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let reason = raw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            guard reason == .newDeviceAvailable || reason == .oldDeviceUnavailable else { return }
            Task { @MainActor in self?.routeChanged() }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                SpeedCameraAlertTone.dropPlayers()
                self?.interruptionBegan()
                self?.interruptionEnded()
            }
        })
    }

    #if DEBUG
    func simulateInterruption(began: Bool) {
        if began { interruptionBegan() } else { interruptionEnded() }
    }

    func simulateRouteChange() {
        routeChanged()
    }
    #endif
}

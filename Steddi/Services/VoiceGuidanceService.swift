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

    var previewText: String { "In 500 feet, turn right onto Main Street" }

    /// Resolve the best available voice for this option.
    /// Falls back to enhanced → compact → default language voice.
    /// Returns nil when the OS voice catalog is unavailable; a nil utterance
    /// voice makes AVSpeechSynthesizer use the system default.
    func resolve() -> AVSpeechSynthesisVoice? {
        if let voice = AVSpeechSynthesisVoice(identifier: rawValue) { return voice }

        // Try enhanced variant
        let enhanced = rawValue.replacingOccurrences(of: ".premium.", with: ".enhanced.")
        if let voice = AVSpeechSynthesisVoice(identifier: enhanced) { return voice }

        // Try compact variant
        let compact = rawValue.replacingOccurrences(of: ".premium.", with: ".compact.")
            .replacingOccurrences(of: ".enhanced.", with: ".compact.")
        if let voice = AVSpeechSynthesisVoice(identifier: compact) { return voice }

        if let voice = AVSpeechSynthesisVoice(language: "en-US") { return voice }
        if let voice = AVSpeechSynthesisVoice(language: "en") { return voice }
        // speechVoices() can be empty when the OS voice db fails to load —
        // simulators often log "[VoiceDBClient] Error fetching voices:
        // DecodingError ... Using fallback voices". That noise is Apple's
        // private AVSpeechSynthesis machinery, not app code; don't chase it.
        return AVSpeechSynthesisVoice.speechVoices().first
    }
}

/// Whether a phone call is in progress.
@MainActor
protocol CallStateProviding: AnyObject {
    var isOnCall: Bool { get }
}

@MainActor
final class SystemCallState: CallStateProviding {
    private let observer = CXCallObserver()
    var isOnCall: Bool { observer.calls.contains { !$0.hasEnded } }
}

/// Speaks navigation prompts. One prompt speaks at a time; `SpeechArbiter` decides which, and
/// `AudioDuckingService` holds the audio session while it does. Stays silent during a phone call.
@MainActor
final class VoiceGuidanceService: GuidanceSpeaking {
    static let shared = VoiceGuidanceService()

    static let enabledKey = "steddi.voiceGuidanceEnabled"
    static let voiceKey = "steddi.voiceIdentifier"
    /// The session stays open this long after a prompt so a follow-up does not reopen a Bluetooth link.
    static let lingerSeconds = 2.0

    typealias Scheduler = (TimeInterval, @escaping @MainActor () -> Void) -> Void

    var onPromptLost: ((String) -> Void)?
    var onSpeechResumed: (() -> Void)?

    private let output: SpeechOutput
    private let ducking: AudioDuckingService
    private let calls: CallStateProviding
    private let defaults: UserDefaults
    private let clock: () -> Date
    private let schedule: Scheduler

    private var arbiter = SpeechArbiter()
    private var nextID = 0
    private var currentID: Int?
    private var currentAlong: Double?
    private var releaseGeneration = 0
    private var holdsSession = false
    private var isInterrupted = false
    /// Another app was opened for directions, and two voices at once help nobody.
    var isHushed = false {
        didSet {
            guard isHushed != oldValue else { return }
            if isHushed { cutOff() } else if !isSilenced { onSpeechResumed?() }
        }
    }
    private var wasOnCall = false
    private var observers: [NSObjectProtocol] = []

    init(
        output: SpeechOutput? = nil,
        ducking: AudioDuckingService? = nil,
        calls: CallStateProviding? = nil,
        defaults: UserDefaults = .standard,
        clock: @escaping () -> Date = Date.init,
        schedule: Scheduler? = nil,
        observesSystemAudio: Bool = true
    ) {
        var synthesizer: SynthesizerSpeechOutput?
        if let output {
            self.output = output
        } else {
            let made = SynthesizerSpeechOutput()
            synthesizer = made
            self.output = made
        }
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
        synthesizer?.voice = voiceOption.resolve()
        self.output.onEnd = { [weak self] id, finished in self?.utteranceEnded(id: id, finished: finished) }
        if observesSystemAudio { observeSystemAudio() }
    }

    var enabled: Bool {
        get { defaults.object(forKey: Self.enabledKey) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: Self.enabledKey)
            if !newValue { stop() }
        }
    }

    var voiceOption: VoiceOption {
        get {
            let savedId = defaults.string(forKey: Self.voiceKey) ?? VoiceOption.ava.rawValue
            return VoiceOption(rawValue: savedId) ?? .ava
        }
        set {
            defaults.set(newValue.rawValue, forKey: Self.voiceKey)
            (output as? SynthesizerSpeechOutput)?.voice = newValue.resolve()
        }
    }

    /// A prompt is being spoken right now.
    var isSpeaking: Bool { arbiter.current != nil }

    // MARK: - Speaking

    /// Speak a status line or an alert. Text that names something "ahead" is an alert and waits for maneuver prompts.
    func speak(_ text: String) {
        speak(text, priority: Self.priority(forStatusText: text))
    }

    func speak(_ text: String, priority: SpeechPriority) {
        guard !text.isEmpty else { return }
        announce(SpeechRequest(priority: priority, body: text))
    }

    static func priority(forStatusText text: String) -> SpeechPriority {
        let lower = text.lowercased()
        guard lower.contains(" ahead") else { return .rerouteStatus }
        return lower.contains("camera") ? .cameraAlert : .roadAlert
    }

    func announce(_ request: SpeechRequest) {
        guard enabled, !request.body.isEmpty else { return }
        guard !isSilenced else {
            lose(request)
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
        case .queued:
            break
        }
    }

    func noteProgress(along: Double) {
        currentAlong = along
        arbiter.prune(now: clock(), along: along).forEach { onPromptLost?($0) }
        let onCall = calls.isOnCall
        if wasOnCall, !onCall, !isInterrupted { onSpeechResumed?() }
        wasOnCall = onCall
    }

    func stop() {
        arbiter.reset()
        currentID = nil
        currentAlong = nil
        output.stopSpeaking()
        releaseSession()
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

    private var isSilenced: Bool { isInterrupted || isHushed || calls.isOnCall }

    private func lose(_ request: SpeechRequest) {
        if let key = request.key { onPromptLost?(key) }
    }

    private func start(_ request: SpeechRequest) {
        releaseGeneration += 1
        let lead = Self.leadIn(
            outputs: ducking.outputPorts,
            otherAudioPlaying: ducking.isOtherAudioPlaying,
            sessionAlreadyOpen: holdsSession
        )
        guard ducking.activateForVoiceGuidance() else {
            lose(request)
            advance()
            return
        }
        holdsSession = true
        nextID += 1
        currentID = nextID
        output.speak(request.text(at: currentAlong), id: nextID, leadIn: lead)
    }

    private func utteranceEnded(id: Int, finished: Bool) {
        guard id == currentID else { return }
        currentID = nil
        if !finished, let current = arbiter.current { lose(current) }
        advance()
    }

    private func advance() {
        if let next = arbiter.finishCurrent(now: clock(), along: currentAlong) {
            start(next)
            return
        }
        releaseGeneration += 1
        let generation = releaseGeneration
        schedule(Self.lingerSeconds) { [weak self] in
            guard let self, generation == self.releaseGeneration, self.arbiter.current == nil else { return }
            self.releaseSession()
        }
    }

    private func releaseSession() {
        releaseGeneration += 1
        holdsSession = false
        ducking.deactivateVoiceGuidance()
    }

    private func interruptionBegan() {
        isInterrupted = true
        cutOff()
    }

    private func cutOff() {
        if let current = arbiter.current { lose(current) }
        arbiter.reset()
        currentID = nil
        output.stopSpeaking()
        releaseSession()
    }

    private func interruptionEnded() {
        isInterrupted = false
        onSpeechResumed?()
    }

    /// The output device changed under a prompt, so the rest of it may not have been heard.
    private func routeChanged() {
        guard let current = arbiter.current, current.key != nil else { return }
        lose(current)
        arbiter.reset()
        currentID = nil
        output.stopSpeaking()
        onSpeechResumed?()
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

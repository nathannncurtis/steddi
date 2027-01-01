import AVFoundation
import os

/// The thing that actually makes sound. The synthesizer in the app, a recorder in tests.
@MainActor
protocol SpeechOutput: AnyObject {
    /// Called when an utterance ends; `finished` is false when it was cut off.
    var onEnd: ((_ id: Int, _ finished: Bool) -> Void)? { get set }
    /// Lines go on in the voice there is until this one is found; `then` runs when it is.
    func choose(_ option: VoiceOption, then: (@MainActor () -> Void)?)
    func speak(_ text: String, id: Int, leadIn: TimeInterval)
    func stopSpeaking()
}

#if DEBUG
/// For the one shared service while tests run, so none of them waits for the system's voices.
@MainActor
final class SilentSpeechOutput: SpeechOutput {
    var onEnd: ((Int, Bool) -> Void)?
    private var active: Int?

    func choose(_ option: VoiceOption, then: (@MainActor () -> Void)?) {}
    func speak(_ text: String, id: Int, leadIn: TimeInterval) { active = id }

    func stopSpeaking() {
        guard let id = active else { return }
        active = nil
        onEnd?(id, false)
    }
}
#endif

/// What the navigation engine needs from voice guidance.
@MainActor
protocol GuidanceSpeaking: AnyObject {
    /// A maneuver prompt was cut off, dropped or could not be spoken.
    var onPromptLost: ((String) -> Void)? { get set }
    /// Speech is possible again after a call, an interruption or an audio route change.
    var onSpeechResumed: (() -> Void)? { get set }
    /// A maneuver prompt was read to its end.
    var onPromptFinished: ((String) -> Void)? { get set }
    /// The driver should hear where the next turn is, unless a prompt is due anyway within this many seconds.
    var onNextTurnWanted: ((TimeInterval) -> Void)? { get set }
    /// Seconds until the next prompt for the same turn. Nil when none is coming or the car is stopped.
    var nextPromptDue: (() -> TimeInterval?)? { get set }
    /// A drive is starting: whatever silenced the last one no longer counts.
    func guidanceBegan()
    /// The drive is over. A sentence in progress is read to its end when the driver arrived.
    func guidanceEnded(finishingSentence: Bool)
    func announce(_ request: SpeechRequest)
    func noteProgress(along: Double, speed: Double)
    func stop()
}

extension GuidanceSpeaking {
    func noteProgress(along: Double) { noteProgress(along: along, speed: 0) }
}

/// The voice last asked for, once the system has found it. Until then `voice` stays as it was; nil is the
/// system's own default.
@MainActor
final class ChosenVoice<Voice> {
    typealias Find = (VoiceOption, @escaping @MainActor (Voice?) -> Void) -> Void

    private(set) var voice: Voice?
    private let find: Find
    private var lastAsked = 0

    init(find: @escaping Find) { self.find = find }

    /// `then` runs when the voice is there, unless another one was asked for meanwhile.
    func choose(_ option: VoiceOption, then: (@MainActor () -> Void)?) {
        lastAsked += 1
        let asked = lastAsked
        find(option) { [weak self] found in
            guard let self, asked == self.lastAsked else { return }
            self.voice = found
            then?()
        }
    }
}

/// Questions to the system's voice list. Another process answers, which can take minutes when that list is
/// broken, so they stay off the main thread. One at a time, because the system can crash on two at once.
enum SystemVoices {
    private static let queue = DispatchQueue(label: "to.nathancurtis.steddi.voices", qos: .userInitiated)

    static func find(_ option: VoiceOption, answer: @escaping @MainActor (AVSpeechSynthesisVoice?) -> Void) {
        queue.async {
            let voice = resolve(option)
            Task { @MainActor in answer(voice) }
        }
    }

    /// The voices this phone has, and the name of the one that stands in when `saved` is not among them.
    static func installed(saved: VoiceOption) async -> (options: [VoiceOption], fallbackName: String?) {
        await withCheckedContinuation { continuation in
            queue.async {
                let options = VoiceOption.installed(among: Set(AVSpeechSynthesisVoice.speechVoices().map(\.identifier)))
                let fallback = options.isEmpty || options.contains(saved) ? nil : resolve(saved)?.name
                continuation.resume(returning: (options, fallback))
            }
        }
    }

    private static func resolve(_ option: VoiceOption) -> AVSpeechSynthesisVoice? {
        option.resolve(
            identifier: { AVSpeechSynthesisVoice(identifier: $0) },
            language: { AVSpeechSynthesisVoice(language: $0) },
            any: { AVSpeechSynthesisVoice.speechVoices().first }
        )
    }
}

/// The synthesizer on a queue of its own: it looks up its default voice by itself and would hold up the screen.
private final class Speaker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "to.nathancurtis.steddi.speech", qos: .userInteractive)
    /// Touched only on `queue`.
    private var synthesizer: AVSpeechSynthesizer?
    private let stops = OSAllocatedUnfairLock(initialState: 0)

    func open(delegate: AVSpeechSynthesizerDelegate) {
        queue.async { [weak delegate] in
            let synthesizer = AVSpeechSynthesizer()
            synthesizer.delegate = delegate
            self.synthesizer = synthesizer
        }
    }

    func speak(_ utterance: AVSpeechUtterance) {
        let asked = stops.withLock { $0 }
        queue.async {
            // Stopped while it waited its turn: the car is past it by now.
            guard asked == self.stops.withLock({ $0 }) else { return }
            self.synthesizer?.speak(utterance)
        }
    }

    /// `then` runs once nothing asked for before this can make a sound any more.
    func stop(then: @escaping @MainActor @Sendable () -> Void) {
        stops.withLock { $0 += 1 }
        queue.async {
            if let synthesizer = self.synthesizer, synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
            Task { @MainActor in then() }
        }
    }
}

@MainActor
final class SynthesizerSpeechOutput: NSObject, SpeechOutput, AVSpeechSynthesizerDelegate {
    var onEnd: ((Int, Bool) -> Void)?

    private let speaker = Speaker()
    private let chosen = ChosenVoice<AVSpeechSynthesisVoice>(find: { SystemVoices.find($0, answer: $1) })
    private var ids: [ObjectIdentifier: Int] = [:]

    override init() {
        super.init()
        speaker.open(delegate: self)
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.speaker.open(delegate: self)
            }
        }
    }

    func choose(_ option: VoiceOption, then: (@MainActor () -> Void)?) {
        chosen.choose(option, then: then)
    }

    func speak(_ text: String, id: Int, leadIn: TimeInterval) {
        let utterance = AVSpeechUtterance(string: text)
        if let voice = chosen.voice { utterance.voice = voice }
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.05
        utterance.pitchMultiplier = 1.0
        utterance.volume = 1.0
        utterance.preUtteranceDelay = leadIn
        ids[ObjectIdentifier(utterance)] = id
        speaker.speak(utterance)
    }

    func stopSpeaking() {
        let stopped = Array(ids.values)
        ids.removeAll()
        speaker.stop { [weak self] in
            for id in stopped { self?.onEnd?(id, false) }
        }
    }

    private func ended(_ utterance: AVSpeechUtterance, finished: Bool) {
        guard let id = ids.removeValue(forKey: ObjectIdentifier(utterance)) else { return }
        onEnd?(id, finished)
    }

    // Delegate callbacks can arrive off the main thread.
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.ended(utterance, finished: true) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.ended(utterance, finished: false) }
    }
}

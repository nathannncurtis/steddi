import AVFoundation

/// The thing that actually makes sound. The synthesizer in the app, a recorder in tests.
@MainActor
protocol SpeechOutput: AnyObject {
    /// Called when an utterance ends; `finished` is false when it was cut off.
    var onEnd: ((_ id: Int, _ finished: Bool) -> Void)? { get set }
    func speak(_ text: String, id: Int, leadIn: TimeInterval)
    func stopSpeaking()
}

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

@MainActor
final class SynthesizerSpeechOutput: NSObject, SpeechOutput, AVSpeechSynthesizerDelegate {
    var onEnd: ((Int, Bool) -> Void)?

    private let synthesizer = AVSpeechSynthesizer()
    private var ids: [ObjectIdentifier: Int] = [:]
    var voice: AVSpeechSynthesisVoice?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String, id: Int, leadIn: TimeInterval) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.05
        utterance.pitchMultiplier = 1.0
        utterance.volume = 1.0
        utterance.preUtteranceDelay = leadIn
        ids[ObjectIdentifier(utterance)] = id
        synthesizer.speak(utterance)
    }

    func stopSpeaking() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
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

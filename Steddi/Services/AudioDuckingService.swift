import AVFoundation
import os

/// The two independent classes of Steddi sound that can duck media.
/// Voice = turn-by-turn guidance; Alert = the camera chime; Spoken alert = camera and road lines.
enum DuckingSoundClass: String, CaseIterable, Sendable {
    case voice
    case alert
    case spokenAlert
}

/// Pure, side-effect-free ducking policy. Decides the AVAudioSession category
/// options and deactivation behaviour for a given set of toggles and live
/// session state. Kept separate from `AudioDuckingService` so the decision
/// matrix is unit-testable without touching the shared `AVAudioSession`.
enum DuckingPolicy {

    /// Whether a given sound class should duck media when it plays, given the
    /// user's toggle for that class. Ducking is opt-out: when the toggle is on,
    /// media ducks; when off, Steddi's sound plays over media at full volume and
    /// media is left untouched.
    static func shouldDuck(for soundClass: DuckingSoundClass, voiceEnabled: Bool, alertEnabled: Bool) -> Bool {
        switch soundClass {
        case .voice: return voiceEnabled
        case .alert, .spokenAlert: return alertEnabled
        }
    }

    /// Session category options for an active Steddi sound.
    ///
    /// Steddi NEVER pauses media — it mixes with and ducks it. When the relevant
    /// toggle is on we add `.duckOthers` so the OS lowers media volume for the
    /// duration; when off we still `.mixWithOthers` so our sound is audible but
    /// media stays at full volume. `.interruptSpokenAudioAndMixWithOthers` lets
    /// voice guidance pause-and-resume *spoken* media (podcasts/audiobooks)
    /// rather than just ducking it, which is the iOS-native behaviour for
    /// navigation prompts.
    static func sessionOptions(for soundClass: DuckingSoundClass, shouldDuck: Bool) -> AVAudioSession.CategoryOptions {
        guard shouldDuck else {
            // Not ducking: just mix in over media without lowering its volume.
            return [.mixWithOthers]
        }
        switch soundClass {
        case .voice, .spokenAlert:
            return [.duckOthers, .interruptSpokenAudioAndMixWithOthers]
        case .alert:
            return [.duckOthers]
        }
    }

    /// Combined session options for every currently-active sound class: the UNION
    /// of each class's `sessionOptions`. Because `setCategory` replaces the whole
    /// option set, concurrent duckers must merge their options or the later
    /// activation clobbers the earlier one — e.g. a non-ducking alert firing mid
    /// voice-prompt would otherwise un-duck media the user asked to duck. An empty
    /// set yields no options (the caller deactivates instead of re-setting).
    static func combinedSessionOptions(
        for soundClasses: Set<DuckingSoundClass>,
        voiceEnabled: Bool,
        alertEnabled: Bool
    ) -> AVAudioSession.CategoryOptions {
        soundClasses.reduce(into: AVAudioSession.CategoryOptions()) { options, soundClass in
            let duck = shouldDuck(for: soundClass, voiceEnabled: voiceEnabled, alertEnabled: alertEnabled)
            options.formUnion(sessionOptions(for: soundClass, shouldDuck: duck))
        }
    }

    /// Whether the shared session can be deactivated once `ending` finishes,
    /// given whether the *other* sound class is still active. We only tear the
    /// session down (and thus restore media volume) when nothing else Steddi is
    /// playing — otherwise the surviving sound keeps the duck in place.
    static func canDeactivate(ending: DuckingSoundClass, otherClassActive: Bool) -> Bool {
        !otherClassActive
    }
}

/// The parts of `AVAudioSession` the duck service drives, so tests can stand in a session that fails.
protocol AudioSessionControlling: AnyObject {
    var isOtherAudioPlaying: Bool { get }
    var outputPortTypes: [AVAudioSession.Port] { get }
    /// What the system asks of prompts right now, for example during a phone call.
    var promptStyle: AVAudioSession.PromptStyle { get }
    func setPrefersNoInterruptionsFromSystemAlerts(_ inValue: Bool) throws
    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws
    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws
}

extension AVAudioSession: AudioSessionControlling {
    var outputPortTypes: [AVAudioSession.Port] { currentRoute.outputs.map(\.portType) }
}

/// Manages the shared audio session so every Steddi sound ducks media instead of pausing it,
/// and gives media its volume back when the last sound ends.
@MainActor
final class AudioDuckingService {
    static let shared = AudioDuckingService()

    typealias Scheduler = (TimeInterval, @escaping @MainActor () -> Void) -> Void

    /// Waits before each retry of a release the system refused.
    static let releaseRetryDelays: [TimeInterval] = [0.15, 0.5, 1.5]

    private var voiceEnabled: Bool {
        UserDefaults.standard.object(forKey: "steddi.voiceNavDuckingEnabled") as? Bool ?? true
    }
    private var alertEnabled: Bool {
        UserDefaults.standard.object(forKey: "steddi.alertDuckingEnabled") as? Bool ?? true
    }

    /// Sound classes with a live session activation.
    private(set) var activeClasses: Set<DuckingSoundClass> = []
    /// True from a successful activation until the session is confirmed released.
    private(set) var isSessionHeld = false

    private let session: AudioSessionControlling
    private let schedule: Scheduler
    private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "steddi", category: "audio")
    private var releaseAttempt = 0

    convenience init(session: AVAudioSession = .sharedInstance()) {
        self.init(controller: session)
    }

    init(controller: AudioSessionControlling, schedule: Scheduler? = nil) {
        self.session = controller
        self.schedule = schedule ?? { delay, work in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(delay))
                work()
            }
        }
    }

    var isOtherAudioPlaying: Bool { session.isOtherAudioPlaying }
    var outputPorts: [AVAudioSession.Port] { session.outputPortTypes }
    var promptStyle: AVAudioSession.PromptStyle { session.promptStyle }

    /// While set, a ringing call in a banner does not cut the sound off.
    func setRingingKeepsSound(_ on: Bool) {
        do {
            try session.setPrefersNoInterruptionsFromSystemAlerts(on)
        } catch {
            log.error("no-interruption preference failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Voice guidance

    /// Configure and activate the session for voice guidance. False when the system refused,
    /// in which case nothing should be spoken.
    @discardableResult
    func activateForVoiceGuidance(isAlert: Bool = false) -> Bool {
        let soundClass: DuckingSoundClass = isAlert ? .spokenAlert : .voice
        activeClasses.remove(isAlert ? .voice : .spokenAlert)
        return activate(soundClass)
    }

    func deactivateVoiceGuidance() {
        activeClasses.remove(.spokenAlert)
        deactivate(.voice)
    }

    // MARK: - Alerts

    @discardableResult
    func activateForAlert() -> Bool {
        activate(.alert)
    }

    func deactivateAlert() {
        deactivate(.alert)
    }

    // MARK: - Core

    private func activate(_ soundClass: DuckingSoundClass) -> Bool {
        // setCategory replaces the whole option set, so the options are the union over every active class.
        activeClasses.insert(soundClass)
        releaseAttempt += 1
        applyCombinedOptions()
        do {
            try session.setActive(true, options: [])
            isSessionHeld = true
            return true
        } catch {
            log.error("setActive(true) failed: \(error.localizedDescription, privacy: .public) code \((error as NSError).code)")
            return false
        }
    }

    private func deactivate(_ soundClass: DuckingSoundClass) {
        activeClasses.remove(soundClass)
        let otherActive = !activeClasses.isEmpty
        guard DuckingPolicy.canDeactivate(ending: soundClass, otherClassActive: otherActive) else {
            applyCombinedOptions()
            return
        }
        release()
    }

    /// Give the session back so the system restores media volume. The system refuses while audio
    /// I/O is still winding down, so a refused release is tried again.
    private func release() {
        releaseAttempt += 1
        tryRelease(attempt: releaseAttempt, retry: 0)
    }

    private func tryRelease(attempt: Int, retry: Int) {
        guard attempt == releaseAttempt, activeClasses.isEmpty else { return }
        do {
            try session.setActive(false, options: [.notifyOthersOnDeactivation])
            isSessionHeld = false
        } catch {
            log.error("setActive(false) failed: \(error.localizedDescription, privacy: .public) code \((error as NSError).code)")
            guard retry < Self.releaseRetryDelays.count else { return }
            schedule(Self.releaseRetryDelays[retry]) { [weak self] in
                self?.tryRelease(attempt: attempt, retry: retry + 1)
            }
        }
    }

    private func applyCombinedOptions() {
        guard !activeClasses.isEmpty else { return }
        let options = DuckingPolicy.combinedSessionOptions(
            for: activeClasses, voiceEnabled: voiceEnabled, alertEnabled: alertEnabled
        )
        do {
            // playback + voicePrompt stays audible with the ringer switch off.
            try session.setCategory(.playback, mode: .voicePrompt, options: options)
        } catch {
            log.error("setCategory failed: \(error.localizedDescription, privacy: .public) code \((error as NSError).code)")
        }
    }
}

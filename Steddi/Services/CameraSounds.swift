import Foundation

/// When the chime and the words for a camera may sound. They come together, after any turn
/// instruction in progress, and not at all once it is too late for them.
struct CameraSounds {
    /// The chime's length, so it never lies over the first word.
    static let chimeSeconds = 0.35

    struct Warning {
        let alert: SpeedCameraAlert
        let car: CameraAlarm.Car
        let since: Date
        fileprivate var chimedAt: Date?

        init(alert: SpeedCameraAlert, car: CameraAlarm.Car, since: Date) {
            self.alert = alert
            self.car = car
            self.since = since
        }

        fileprivate func metersLeft(at now: Date) -> Double {
            alert.distanceMeters - car.speedMPS * now.timeIntervalSince(since)
        }
    }

    enum Action: Equatable {
        case chime
        case words(alertID: String)
    }

    private var waiting: [Warning] = []

    var isIdle: Bool { waiting.isEmpty }

    mutating func add(_ warning: Warning) { waiting.append(warning) }

    mutating func clear() { waiting.removeAll() }

    /// What to play now. One camera at a time, in the order they came.
    mutating func tick(now: Date, isVoiceBusy: Bool) -> [Action] {
        while let first = waiting.first {
            let left = first.metersLeft(at: now)
            let hasTime = left >= first.car.speedMPS * CameraAlarm.secondsForWords
            guard left > 0 else {
                waiting.removeFirst()
                continue
            }
            guard let chimedAt = first.chimedAt else {
                guard !isVoiceBusy || first.car.isWellOver else { return [] }
                guard hasTime || first.car.isOver else {
                    waiting.removeFirst()
                    continue
                }
                if hasTime, first.alert.alertClass == .speak {
                    waiting[0].chimedAt = now
                } else {
                    waiting.removeFirst()
                }
                return [.chime]
            }
            guard hasTime else {
                waiting.removeFirst()
                continue
            }
            guard !isVoiceBusy, now.timeIntervalSince(chimedAt) >= Self.chimeSeconds else { return [] }
            waiting.removeFirst()
            return [.words(alertID: first.alert.alertID)]
        }
        return []
    }
}

/// Plays what `CameraSounds` decides.
@MainActor
final class CameraSoundPlayer {
    private static let lookSeconds = 0.1

    private var sounds = CameraSounds()
    private var words: [String: SpeechRequest] = [:]
    private var task: Task<Void, Never>?

    /// - Parameter along: where the car is on its route, in meters, nil without one.
    func play(_ alert: SpeedCameraAlert, car: CameraAlarm.Car, along: Double?) {
        words[alert.alertID] = Self.request(alert, car: car, along: along)
        sounds.add(CameraSounds.Warning(alert: alert, car: car, since: Date()))
        look()
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.lookSeconds))
                guard let self, !Task.isCancelled else { return }
                self.look()
                if self.sounds.isIdle {
                    self.task = nil
                    return
                }
            }
        }
    }

    /// Distances along the last route mean nothing on a new one.
    func startNewRoad() {
        for id in Array(words.keys) {
            words[id]?.distanceToAlong = nil
            words[id]?.validUntilAlong = nil
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        sounds.clear()
        words.removeAll()
    }

    static func request(_ alert: SpeedCameraAlert, car: CameraAlarm.Car, along: Double?) -> SpeechRequest {
        let camera = along.map { $0 + alert.distanceMeters }
        return SpeechRequest(
            priority: .cameraAlert,
            body: "\(alert.name) ahead",
            distanceToAlong: camera,
            validUntilAlong: camera.map { $0 - car.speedMPS * CameraAlarm.secondsForWords }
        )
    }

    private func look() {
        for action in sounds.tick(now: Date(), isVoiceBusy: VoiceGuidanceService.shared.isSpeaking) {
            switch action {
            case .chime:
                SpeedCameraAlertTone.shared.play()
                HapticService.shared.fire(.speedCameraAlert)
            case .words(let alertID):
                if let request = words.removeValue(forKey: alertID) { VoiceGuidanceService.shared.announce(request) }
            }
        }
    }
}

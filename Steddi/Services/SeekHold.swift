import Observation

/// The play button under a finger: a short press is play or pause, a long one runs the song forward.
@Observable
@MainActor
final class SeekHold {
    /// A bump in the road can hold a finger down for half a second.
    static let holdSeconds = 1.0
    static let longestSeconds = 10.0

    private(set) var isSeeking = false
    /// True until the next press, so the release after a hold is not taken for a tap.
    @ObservationIgnored private(set) var didSeek = false
    @ObservationIgnored private(set) var running: Task<Void, Never>?
    @ObservationIgnored private let sleep: (Duration) async -> Void

    init(sleep: @escaping (Duration) async -> Void = { duration in _ = try? await Task.sleep(for: duration) }) {
        self.sleep = sleep
    }

    func press(start: @escaping @MainActor () -> Void, stop: @escaping @MainActor () -> Void) {
        release(stop: stop)
        didSeek = false
        running = Task { [weak self] in
            await self?.sleep(.seconds(Self.holdSeconds))
            guard let self, !Task.isCancelled else { return }
            self.didSeek = true
            self.isSeeking = true
            start()
            await self.sleep(.seconds(Self.longestSeconds))
            guard !Task.isCancelled else { return }
            self.release(stop: stop)
        }
    }

    func release(stop: @MainActor () -> Void) {
        running?.cancel()
        running = nil
        guard isSeeking else { return }
        isSeeking = false
        stop()
    }
}

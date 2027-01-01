import Foundation

/// The one start a car screen is waiting for. A new press takes its place, and one that was called off never begins.
@MainActor
final class CarPlayStart {

    private let session: DriveSession
    private var current: (id: UUID, stopped: () -> Void)?

    init(session: DriveSession) {
        self.session = session
    }

    var isRunning: Bool { current != nil }

    /// `stopped` comes once, whatever becomes of the start. `finished` comes only when it was not called off.
    @discardableResult
    func begin(
        _ request: DriveStartRequest,
        preview: DrivePreviewPolicy,
        waits: Bool = false,
        stopped: @escaping () -> Void = {},
        finished: @escaping (DriveStartOutcome) -> Void
    ) -> Task<Void, Never> {
        cancel()
        // Siri, the phone or the other car screen may be looking for a route too.
        session.cancelStart()
        let id = UUID()
        current = (id, stopped)
        return Task { @MainActor [weak self] in
            guard let self, self.current?.id == id else { return }
            let outcome = await self.session.start(request, preview: preview, waits: waits, saysStart: true)
            guard self.current?.id == id else { return }
            self.current = nil
            stopped()
            finished(outcome)
        }
    }

    func cancel() {
        guard let stopped = current?.stopped else { return }
        current = nil
        session.cancelStart()
        stopped()
    }
}

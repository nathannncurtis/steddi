import Foundation

/// How long a camera warning covers the car's map. CarPlay keeps a panel up until someone takes it down.
struct CarPlayCameraPanel {
    static let seconds: TimeInterval = 20
    /// Farther than this, a camera that is suddenly gone is at the edge of the warning range, not passed.
    static let edgeMeters = SpeedCameraTuning.alertRadiusMeters - 50

    private var shown: (id: String, since: Date)?
    private var last: (camera: SpeedCameraAlert, seenAt: Date)?
    private var timedOut: Set<String> = []
    private var cameBack: Set<String> = []

    /// The camera to warn of now. `isOver` is true above a limit that is known.
    mutating func camera(_ seen: SpeedCameraAlert?, isOver: Bool, answered: Set<String>, now: Date) -> SpeedCameraAlert? {
        if let seen { last = (seen, now) }
        guard let camera = seen ?? heldAtEdge(now), !answered.contains(camera.alertID) else {
            shown = nil
            return nil
        }
        let isOver = isOver && (camera.kind != .redLightCamera || camera.checksSpeedAndRed)
        if timedOut.contains(camera.alertID) {
            guard isOver, cameBack.insert(camera.alertID).inserted else { return nil }
            timedOut.remove(camera.alertID)
        }
        if shown?.id != camera.alertID { shown = (camera.alertID, now) }
        guard let shown, isOver || now.timeIntervalSince(shown.since) < Self.seconds else {
            timedOut.insert(camera.alertID)
            self.shown = nil
            return nil
        }
        return camera
    }

    private func heldAtEdge(_ now: Date) -> SpeedCameraAlert? {
        guard let last, last.camera.distanceMeters >= Self.edgeMeters, shown?.id == last.camera.alertID,
              now.timeIntervalSince(last.seenAt) < Self.seconds else { return nil }
        return last.camera
    }
}

/// Camera warnings the driver closed. They outlive a dropped connection to the car, but not the drive.
struct AnsweredCameras {
    private var drive: UUID?
    private var closed: Set<String> = []

    func ids(on drive: UUID) -> Set<String> { self.drive == drive ? closed : [] }

    mutating func insert(_ id: String, on drive: UUID) {
        if self.drive != drive { self = AnsweredCameras(drive: drive) }
        closed.insert(id)
    }

    init(drive: UUID? = nil) { self.drive = drive }
}

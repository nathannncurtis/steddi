import Foundation

/// Which covered stretches are worth a dark screen. An underpass is over before the eyes would need one.
struct TunnelDimming {
    static let worthItSeconds: TimeInterval = 8
    static let slowedSeconds: TimeInterval = 4
    /// Stretches closer together than this count as one, so the screen does not flash between them.
    static let sameStretchSeconds: TimeInterval = 8
    static let brightensBeforeExit: TimeInterval = 2
    /// Below this a car is standing, and every stretch takes forever.
    private static let crawlMPS = 0.5

    private(set) var isDark = false
    private var insideSince: Date?
    /// Speed when it went dark. Braking must not split the stretches that were joined then.
    private var darkSpeed = 0.0
    /// Brightening for this exit has begun, and slowing down in front of it does not undo that.
    private var leaving: Double?

    /// `tunnels` in order along the route, in meters, as is `along`.
    mutating func update(along: Double, speedMPS: Double, tunnels: [ClosedRange<Double>], at now: Date) -> Bool {
        let speed = max(Self.crawlMPS, speedMPS)
        let reach = (isDark ? max(speed, darkSpeed) : speed) * Self.sameStretchSeconds
        guard let stretch = Self.stretch(around: along, tunnels: tunnels, joiningWithin: reach) else {
            self = TunnelDimming()
            return false
        }
        if let leaving, along <= leaving { return false }
        leaving = nil

        if tunnels.contains(where: { $0.contains(along) }) {
            let since = insideSince ?? now
            insideSince = since
            let inside = now.timeIntervalSince(since)
            if !isDark, stretch.covered / speed >= Self.worthItSeconds,
               inside == 0 || inside > Self.slowedSeconds {
                isDark = true
                darkSpeed = speed
            }
        } else {
            insideSince = nil
        }
        if along >= stretch.end - speed * Self.brightensBeforeExit {
            isDark = false
            leaving = stretch.end
        }
        return isDark
    }

    private static func stretch(
        around along: Double, tunnels: [ClosedRange<Double>], joiningWithin reach: Double
    ) -> (end: Double, covered: Double)? {
        var start = 0.0, end = -Double.infinity, covered = 0.0
        for tunnel in tunnels {
            if tunnel.lowerBound - end > reach {
                if start <= along, along <= end { break }
                start = tunnel.lowerBound
                covered = 0
            }
            end = max(end, tunnel.upperBound)
            covered += tunnel.upperBound - tunnel.lowerBound
        }
        return start <= along && along <= end ? (end, covered) : nil
    }
}

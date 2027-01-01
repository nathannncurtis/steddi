import Foundation
import CoreGraphics

/// How the car's map moves by itself: steadily while an arrow is held, slower and slower after a flick.
struct CarPlayMapSlide {
    static let flickSeconds: TimeInterval = 0.325
    static let slowest: CGFloat = 10

    /// Points a second.
    private(set) var velocity: CGPoint
    private let slows: Bool

    static func held(_ velocity: CGPoint) -> CarPlayMapSlide {
        CarPlayMapSlide(velocity: velocity, slows: false)
    }

    /// No faster than one screen a second, so the slide covers a third of the screen at most.
    static func flick(_ velocity: CGPoint, in size: CGSize) -> CarPlayMapSlide {
        let speed = hypot(velocity.x, velocity.y)
        let share = speed > 0 ? min(1, max(size.width, size.height) / speed) : 0
        return CarPlayMapSlide(velocity: CGPoint(x: velocity.x * share, y: velocity.y * share), slows: true)
    }

    /// How far to move for the time passed. Nil once it has come to a stop.
    mutating func move(after seconds: TimeInterval) -> CGPoint? {
        guard slows else { return CGPoint(x: velocity.x * seconds, y: velocity.y * seconds) }
        guard hypot(velocity.x, velocity.y) > Self.slowest else { return nil }
        let left = exp(-seconds / Self.flickSeconds)
        let reach = Self.flickSeconds * (1 - left)
        defer { velocity = CGPoint(x: velocity.x * left, y: velocity.y * left) }
        return CGPoint(x: velocity.x * reach, y: velocity.y * reach)
    }
}
